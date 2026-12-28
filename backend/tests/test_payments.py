"""Online invoice payments and autopay (app/services/payment_service.py)
against the in-memory mock Firestore and a stand-in for Stripe. No network.

Run: backend/.venv/bin/python backend/tests/test_payments.py
"""

import hashlib
import hmac
import json
import os
import sys
import time
from datetime import datetime, timedelta
from pathlib import Path
from types import SimpleNamespace as NS

os.environ.update(USE_MOCK_FIRESTORE="true", STRIPE_SECRET_KEY="sk_test_x", STRIPE_WEBHOOK_SECRET="whsec_test",
                  STRIPE_PMC_CARD="pmc_card", STRIPE_PMC_BANK="pmc_bank", RESEND_API_KEY="x", QUO_API_KEY="",
                  CLIENT_FROM_EMAIL="RP <info@example.com>", LEAD_BCC_EMAIL="", ALLOW_LOCALHOST_CORS="true")
os.environ.pop("GOOGLE_SERVICE_ACCOUNT_JSON_BASE64", None)
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import stripe  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402

from app.core.config import settings  # noqa: E402
from app.main import app  # noqa: E402
from app.repositories.firestore_repository import FirestoreRepository  # noqa: E402
from app.services import mowing_service, payment_service as pay, quote_link_service as quotes  # noqa: E402
from app.services.anchor_data_service import BUSINESS_TZ, _now  # noqa: E402

store = FirestoreRepository._memory_store
failures = 0


def check(name, ok, detail=""):
    global failures
    failures += 0 if ok else 1
    print(("PASS " if ok else "FAIL ") + name, "" if ok else detail)


def refused(fn, *a, status=None, **k):
    try:
        fn(*a, **k)
    except pay.PaymentError as exc:
        return status is None or exc.status == status
    return False


# ---------- stand-in Stripe ----------
class Fake:
    def __init__(self):
        self.sessions, self.intents, self.pms, self.by_key = {}, {}, {}, {}
        self.detached, self.created_intents, self.next = [], [], "succeeded"
        self.n = 0
        self.v1 = NS(checkout=NS(sessions=NS(create=self.s_create, expire=self.s_expire, retrieve=self.s_get)),
                     customers=NS(create=lambda p: NS(id="cus_1")),
                     payment_methods=NS(retrieve=lambda i: self.pms[i], detach=self.detached.append),
                     payment_intents=NS(create=self.pi_create, retrieve=lambda i, p=None: self.intents[i]))

    construct_event = staticmethod(stripe.StripeClient("sk_test_x").construct_event)

    def nid(self, p):
        self.n += 1
        return f"{p}_{self.n:012d}"

    def s_create(self, p):
        s = NS(id=self.nid("cs_test"), url="https://checkout.stripe.com/x", status="open", payment_status="unpaid",
               metadata=p["metadata"], amount_total=p["line_items"][0]["price_data"]["unit_amount"],
               payment_intent=None, customer=p.get("customer"), params=p)
        self.sessions[s.id] = s
        return s

    def s_expire(self, i):
        if self.sessions[i].status != "open":
            raise stripe.InvalidRequestError("not open", None)
        self.sessions[i].status = "expired"

    def s_get(self, i, p=None):
        return self.sessions[i]

    def finish(self, sid, kind="card", outcome="paid", pm="pm_1"):
        s = self.sessions[sid]
        s.status = "complete"
        status = {"paid": "succeeded", "processing": "processing", "failed": "requires_payment_method"}[outcome]
        s.payment_status = "paid" if outcome == "paid" else "unpaid"
        if s.payment_intent is None:
            s.payment_intent = NS(id=self.nid("pi"), latest_charge=NS(payment_method_details=NS(type=kind)),
                                  payment_method=pm, last_payment_error=None)
        s.payment_intent.status = status
        if outcome == "failed":
            s.payment_intent.last_payment_error = NS(message="Account closed.")
        self.pms[pm] = NS(id=pm, type=kind, card=NS(brand="visa", last4="4242"),
                          us_bank_account=NS(bank_name="Chase", last4="6789"))
        return s.payment_intent.id

    def pi_create(self, p, o):
        key = o["idempotency_key"]
        self.created_intents.append((p, key))
        if self.next == "network":
            raise stripe.APIConnectionError("down")
        if key in self.by_key:
            return self.intents[self.by_key[key]]
        kind = "us_bank_account" if p["metadata"]["method"] == "bank" else "card"
        pi = NS(id=self.nid("pi"), status=self.next, amount=p["amount"], metadata=p["metadata"],
                latest_charge=NS(payment_method_details=NS(type=kind)), last_payment_error=None)
        self.intents[pi.id] = pi
        self.by_key[key] = pi.id
        if self.next == "requires_payment_method":
            err = stripe.CardError("declined", None, "card_declined",
                                   json_body={"error": {"message": "Your card was declined.",
                                                        "payment_intent": {"id": pi.id, "object": "payment_intent"}}})
            raise err
        return pi


fake = Fake()
pay._stripe = lambda: fake
emails = []
quotes._send_email = lambda contact, est, subject, text, html, **k: emails.append((contact["email"], subject, text, html))
web = TestClient(app)


def reset(**inv):
    for c in ("invoices", "invoice_links", "invoice_payments", "client_autopay", "autopay_consents", "notifications", "scheduled_work",
              "estimates", "comms_log", "requests"):
        store[c] = {}
    emails.clear()
    fake.__init__()
    store["owner_settings"] = {"default": {"company_name": "RP Landscaping", "phone": "555",
                                         "auto_send_invoices_since": _now() - timedelta(days=400)}}
    store["client_signups"] = {"c1": {"id": "c1", "first_name": "Pat", "last_name": "Lee", "email": "pat@example.com"}}
    make("i1", **inv)


def make(i, **extra):
    store["invoices"][i] = {"id": i, "invoiceNumber": f"INV-{i}", "clientId": "c1", "total": 100.0, "status": "sent",
                            "services": [{"name": "Weekly mow", "price": 100.0}], "createdAt": _now(),
                            "cashDiscountPercent": 3.5, "archived": False} | extra


def inv(i="i1"):
    return store["invoices"][i]


def notes(kind=None):
    return [n for n in store["notifications"].values() if kind is None or n["type"] == kind]


def token(i="i1"):
    return pay.pay_link(i).rsplit("/", 1)[1]


def session():
    return list(fake.sessions)[-1]


def hook(kind, obj, secret="whsec_test"):
    body = json.dumps({"id": "evt_1", "object": "event", "type": kind, "data": {"object": obj}}).encode()
    t = int(time.time())
    sig = hmac.new(secret.encode(), f"{t}.".encode() + body, hashlib.sha256).hexdigest()
    return web.post("/api/v1/integrations/stripe/webhook", content=body,
                    headers={"stripe-signature": f"t={t},v1={sig}"})


def session_event(kind, sid):
    return hook(kind, {"id": sid, "object": "checkout.session", "metadata": dict(fake.sessions[sid].metadata)})


# ---------- link + page ----------
reset()
t = token()
check("same link every time, stored as a hash", token() == t and t not in store["invoice_links"]["i1"]["tokenHash"])
v = web.get(f"/api/v1/pay/{t}").json()
check("page shows both prices", v["state"] == "open" and v["bankAmount"] == 100.0 and v["cardAmount"] == 103.63, v)
check("autopay isn't offered outside mowing", v["autopay"]["offered"] is False)
check("wrong token is a 404", web.get("/api/v1/pay/nope").status_code == 404)
check("link and send need a login", web.post("/api/v1/invoice-links/i1").status_code == 401
      and web.post("/api/v1/invoice-links/i1/send", json={}).status_code == 401
      and web.post("/api/v1/autopay/c1/off").status_code == 401)
check("a client can't get someone else's link", refused(pay.link_for, "i1", "c2", status=404))
check("a client gets their own", pay.link_for("i1", "c1")["url"].endswith(t))

# ---------- card ----------
r = web.post(f"/api/v1/pay/{t}/checkout", json={"method": "card", "autopay": True})
p = fake.sessions[session()].params
check("card checkout charges the regular price, cards only", r.status_code == 200 and p["payment_method_configuration"]
      == "pmc_card" and p["line_items"][0]["price_data"]["unit_amount"] == 10363 and "payment_method_types" not in p)
check("autopay ignored for a non-mowing invoice", p["metadata"]["autopay"] == "0" and "customer" not in p)
first = session()
web.post(f"/api/v1/pay/{t}/checkout", json={"method": "bank"})
check("switching method closes the first checkout", fake.sessions[first].status == "expired")
check("bank checkout charges the cash price", fake.sessions[session()].params["line_items"][0]["price_data"]
      ["unit_amount"] == 10000 and fake.sessions[session()].params["payment_method_configuration"] == "pmc_bank")
check("bad method refused", web.post(f"/api/v1/pay/{t}/checkout", json={"method": "cash"}).status_code == 422)

reset()
t = token()
pay.start_checkout(t, "card")
sid = session()
check("an unfinished checkout changes nothing", pay.client_returned(t, sid)["state"] == "open")
fake.finish(sid)
check("bad signature refused", hook("checkout.session.completed", {"id": sid}, secret="wrong").status_code == 400
      and inv()["status"] == "sent")
check("webhook marks it paid", session_event("checkout.session.completed", sid).status_code == 200
      and inv()["status"] == "paid" and inv()["amountPaid"] == 103.63 and inv()["paymentMethod"] == "card", inv())
session_event("checkout.session.completed", sid)
pay.client_returned(t, sid)
check("repeats notify once", len(notes("paymentReceived")) == 1 and len(notes()) == 1)
check("can't pay twice", refused(pay.start_checkout, t, "card", status=409))
make("i2")
check("a session from another invoice is ignored", pay.client_returned(token("i2"), sid)["state"] == "open")

# paid by check while a checkout was open, then the checkout completes anyway
reset()
pay.start_checkout(token(), "card")
inv().update(status="paid", paymentMethod="check", amountPaid=100.0)
fake.finish(session())
session_event("checkout.session.completed", session())
session_event("checkout.session.completed", session())
check("double payment is flagged once, record kept", inv()["paymentMethod"] == "check"
      and [n["title"] for n in notes()] == ["INV-i1 was paid twice"], notes())

# finished in another tab, then tries again
reset()
pay.start_checkout(token(), "card")
fake.finish(session())
check("a finished checkout blocks a new one", refused(pay.start_checkout, token(), "bank", status=409)
      and inv()["status"] == "paid")

# ---------- bank ----------
reset()
t = token()
pay.start_checkout(t, "bank")
sid = session()
pi = fake.finish(sid, "us_bank_account", "processing")
session_event("checkout.session.completed", sid)
check("bank payment shows processing, not paid", pay.public_view(t)["state"] == "processing"
      and inv()["status"] == "sent" and not notes())
check("processing blocks another payment", refused(pay.start_checkout, t, "card", status=409))
check("no reminder while it clears", pay.send_invoice("i1", "reminder")["sent"] is False if pay.state(inv()) == "open"
      else refused(pay.send_invoice, "i1", "reminder", status=409))
fake.finish(sid, "us_bank_account", "paid")
session_event("checkout.session.async_payment_succeeded", sid)
check("paid at the cash price once it clears", inv()["status"] == "paid" and inv()["amountPaid"] == 100.0
      and inv()["paymentMethod"] == "bank")
hook("charge.refunded", {"id": "ch_1", "object": "charge", "payment_intent": pi, "amount_refunded": 2500})
check("refund recorded", inv()["onlinePayment"]["refunded"] == 25.0 and inv()["status"] == "paid")
for _ in range(2):
    hook("charge.dispute.created", {"id": "dp_1", "object": "dispute", "payment_intent": pi, "amount": 10000})
check("a bank dispute reopens it, once", inv()["status"] == "sent" and inv()["amountPaid"] is None
      and pay.state(inv()) == "open" and len(notes("paymentProblem")) == 1)
session_event("checkout.session.async_payment_succeeded", sid)
check("a late success event can't re-mark it paid", inv()["status"] == "sent")
pay.start_checkout(t, "card")
fake.finish(session())
pay.client_returned(t, session())
check("they can pay it again", inv()["status"] == "paid")

reset()
t = token()
pay.start_checkout(t, "bank")
sid = session()
fake.finish(sid, "us_bank_account", "processing")
session_event("checkout.session.completed", sid)
fake.finish(sid, "us_bank_account", "failed")
for _ in range(2):
    session_event("checkout.session.async_payment_failed", sid)
view = pay.public_view(t)
check("a failed bank payment reopens it, tells both once", view["state"] == "open" and view["failed"]
      == "Account closed." and len(emails) == 1 and len(notes("paymentProblem")) == 1, (view, emails, notes()))

# ---------- autopay ----------
reset(origin="mowing")
t = token()
check("autopay offered on mowing", pay.public_view(t)["autopay"]["offered"])
pay.start_checkout(t, "card", True, ip="1.2.3.4", user_agent="ua")
sid = session()
p = fake.sessions[sid].params
check("saves the card for later", p["customer"] == "cus_1" and "customer_email" not in p
      and p["payment_intent_data"]["setup_future_usage"] == "off_session")
check("not on until it's paid", pay.autopay_active("c1") is None)
fake.finish(sid)
session_event("checkout.session.completed", sid)
session_event("checkout.session.completed", sid)
saved = store["client_autopay"]["c1"]
check("on once paid, consent kept", saved["status"] == "on" and saved["label"] == "Visa ending 4242"
      and len(notes()) == 2)
consent = store["autopay_consents"][saved["consentId"]]
check("the agreement is on record", consent["ip"] == "1.2.3.4" and "$200 or less is made 3 days later" in consent["text"]
      and consent["limit"] == saved["limit"] == 200
      and consent["endedAt"] is None and consent["copyVia"] == "email", consent)
copies = [e for e in emails if "copy of what you agreed to" in e[2]]
check("the client got one copy with the exact words", len(copies) == 1 and consent["text"] in copies[0][2]
      and "Visa ending 4242" in copies[0][2] and "autopay" in copies[0][1], emails)
check("and can see it on the pay page", pay.public_view(token())["autopay"]["agreed"]["text"] == consent["text"])

make("i2", origin="mowing")
r = pay.send_invoice("i2")
check("autopay invoice is sent first, charge scheduled", r["sent"] and inv("i2")["autopayStatus"] == "scheduled"
      and "nothing to do" in emails[-1][2] and "Visa ending 4242" in emails[-1][2] and "$103.63" in emails[-1][2], r)
noon = datetime.now(BUSINESS_TZ).replace(hour=12)
check("not charged early", pay.charge_due(noon) == {} and not fake.created_intents)
later = noon + timedelta(days=4)
check("not charged at night", pay.charge_due(later.replace(hour=2)) == {})
make("i3", origin="mowing")
pay.send_invoice("i3")
store["scheduled_work"]["j1"] = {"id": "j1", "clientId": "c1", "jobType": "mowing", "status": "scheduled",
                                 "scheduledDate": _now() + timedelta(days=1), "estimateId": None}
check("scheduled charges don't hold their mows", mowing_service.payment_holds()["held"] == 0)
pay.charge_due(later)
check("both charged at the card price, off session", inv("i2")["status"] == "paid" == inv("i3")["status"]
      and [c[0]["amount"] for c in fake.created_intents] == [10363, 10363] and fake.created_intents[0][0]["off_session"])
pay.charge_due(later)
check("never charged again", len(fake.created_intents) == 2)

# network trouble: retried with the same key
make("i4", origin="mowing")
pay.send_invoice("i4")
fake.next = "network"
check("network error waits", pay.charge_due(later) == {"retry": 1} and inv("i4")["autopayStatus"] == "charging"
      and pay.state(inv("i4")) == "processing")
fake.next = "succeeded"
check("not retried right away", pay.charge_due(_now().astimezone(BUSINESS_TZ).replace(hour=12)) == {}
      or inv("i4")["status"] == "paid")
inv("i4")["autopayClaimedAt"] = _now() - timedelta(hours=1)
pay.charge_due(later)
keys = [k for p_, k in fake.created_intents if p_["metadata"]["invoiceId"] == "i4"]
check("retry reuses the idempotency key", inv("i4")["status"] == "paid" and len(set(keys)) == 1, keys)
make("i5", origin="mowing", autopayStatus="charging", autopayClaimedAt=_now() - timedelta(hours=30))
before = len(fake.created_intents)
pay.charge_due(later)
check("too old to retry safely: ask the owner", len(fake.created_intents) == before
      and inv("i5")["autopayStatus"] == "failed" and any("Check the autopay" in n["title"] for n in notes()))

# declines: told each time, off after two in a row
fake.next = "requires_payment_method"
for i in ("d1", "d2"):
    make(i, origin="mowing")
    pay.send_invoice(i)
    emails.clear()
    pay.charge_due(later)
    check(f"decline on {i}: invoice open again, client told", pay.state(inv(i)) == "open"
          and inv(i)["autopayStatus"] == "failed" and len(emails) == 1 and "/pay/" in emails[0][2], inv(i))
    pid = inv(i)["onlinePayment"]["paymentIntentId"]
    hook("payment_intent.payment_failed", {"id": pid, "object": "payment_intent", "metadata": {"kind": "autopay"}})
    check("the webhook doesn't tell them again", len(emails) == 1)
check("off after two failures, card forgotten", pay.autopay_active("c1") is None and fake.detached == ["pm_1"])
make("i6", origin="mowing")
pay.send_invoice("i6")
check("next invoice goes back to a pay link", "autopayStatus" not in inv("i6") and "Pay online" in emails[-1][2])


def autopay_on(method="card"):
    store["client_autopay"]["c1"] = {"id": "c1", "status": "on", "customerId": "cus_1", "paymentMethodId": "pm_9",
                                     "method": method, "label": "Chase account ending 6789", "failures": 0, "limit": 200}


# bank autopay
reset(origin="mowing")
autopay_on("bank")
pay.send_invoice("i1")
fake.next = "processing"
pay.charge_due(later)
check("bank autopay waits to clear, at the cash price", pay.state(inv()) == "processing"
      and fake.created_intents[0][0]["amount"] == 10000)
pay.charge_due(later + timedelta(days=1))
check("a clearing charge isn't repeated", len(fake.created_intents) == 1)
pid = inv()["onlinePayment"]["paymentIntentId"]
fake.intents[pid].status = "succeeded"
hook("payment_intent.succeeded", {"id": pid, "object": "payment_intent", "metadata": {"kind": "autopay"}})
check("paid once it clears", inv()["status"] == "paid" and inv()["paymentMethod"] == "bank")

# turned off, or paid another way, before the charge
for how in ("off", "check", "self"):
    reset(origin="mowing")
    autopay_on()
    pay.send_invoice("i1")
    if how == "off":
        check("page turns it off", web.post(f"/api/v1/pay/{token()}/autopay-off").json()["autopay"]["on"] is False)
    elif how == "check":
        inv().update(status="paid", paymentMethod="check")
    else:
        pay.start_checkout(token(), "bank")
        fake.finish(session(), "us_bank_account", "processing")
    pay.charge_due(later)
    check(f"no charge after '{how}'", not fake.created_intents and inv()["autopayStatus"] == "cancelled", inv())

# ---------- sending ----------
reset()
store["client_signups"]["c1"]["auto_send_invoices"] = False
check("auto-send off is respected", pay.send_invoice("i1")["sent"] is False and not emails)
check("but the owner can still send", pay.send_invoice("i1", automatic=False)["sent"])
html = emails[-1][3]
check("the email has a pay button and both prices", 'href="' + pay.pay_link("i1") in html and "View and pay invoice" in html
      and "$103.63 by card" in html and "Pay online by" not in html, html)
store["client_signups"]["c1"] = {"id": "c1", "first_name": "Pat", "email": "x@no-login.internal"}
r = pay.send_invoice("i1")
check("nobody to send to: held, owner told", r["sent"] is False and len(notes("paymentProblem")) == 1)
inv()["archived"] = True
check("an archived invoice can't be paid or sent", pay.public_view(token())["state"] == "closed"
      and refused(pay.start_checkout, token(), "card") and refused(pay.send_invoice, "i1"))

# ---------- the owner's "Send invoices automatically" setting ----------
for label, value in (("never set", None), ("turned on after this invoice was made", _now() + timedelta(hours=1))):
    reset(origin="mowing")
    autopay_on()
    store["owner_settings"]["default"]["auto_send_invoices_since"] = value
    r = [pay.send_invoice("i1"), pay.send_invoice("i1", "reminder")]
    check(f"{label}: no automatic invoice or reminder, no charge", not any(x["sent"] for x in r) and not emails
          and all(x["configured"] for x in r) and not inv().get("autopayStatus"), r)
    check(f"{label}: the owner can still send it", pay.send_invoice("i1", automatic=False)["sent"] and len(emails) == 1)

# ---------- notice: 3 days up to the limit, 10 full days above it ----------
for total, method, limit, days in ((200.0, "bank", 200, 3), (200.01, "bank", 200, 11), (195.0, "card", 200, 11),
                                   (45.0, "card", 200, 3), (45.0, "bank", None, 11)):
    reset(origin="mowing", total=total)
    autopay_on(method)
    store["client_autopay"]["c1"]["limit"] = limit
    pay.send_invoice("i1")
    on = inv()["autopayChargeOn"].astimezone(BUSINESS_TZ)
    check(f"${total} by {method}, limit {limit}: charged {days} days later",
          (on.date() - datetime.now(BUSINESS_TZ).date()).days == days and f"{on:%B} {on.day}" in emails[-1][2],
          (on, emails[-1][2]))

# ---------- agreement records survive turning off and signing up again ----------
reset(origin="mowing")
for i in ("i1", "i2"):
    if i == "i2":
        make("i2", origin="mowing")
    web.post(f"/api/v1/pay/{token(i)}/checkout", json={"method": "card", "autopay": True})
    fake.finish(session(), "card", "paid")
    for _ in range(2):  # the webhook and the client's return
        pay.apply_session(session())
    if i == "i1":
        pay.turn_off_autopay("c1", "client")
records = sorted(store["autopay_consents"].values(), key=lambda c: c["startedAt"])
check("both agreements kept; the first ended, kept 2 years", len(records) == 2 and records[0]["endedBy"] == "client"
      and (records[0]["keepUntil"] - records[0]["endedAt"]).days >= 730 and records[1]["endedAt"] is None
      and store["client_autopay"]["c1"]["consentId"] == records[1]["id"], records)
check("one copy each", len([e for e in emails if "copy of what you agreed to" in e[2]]) == 2)

# mowing billing end to end
reset()
store["invoices"] = {}
autopay_on()
store["estimates"]["e1"] = {"id": "e1", "type": "mowing", "estimateNumber": "EST-0007", "clientId": "c1",
                            "services": [], "mowing": {"prices": {}, "seasonEnd": "2099-10-31"}}
mowing_service.visit_items = lambda *a, **k: [{"name": "Weekly mow", "price": 45.0}]
store["scheduled_work"]["j1"] = {"id": "j1", "clientId": "c1", "estimateId": "e1", "jobType": "mowing",
                                 "status": "completed", "scheduledDate": _now(), "invoiceId": None}
mowing_service.bill_due()
bill = next(iter(store["invoices"].values()))
check("a finished mow bills, tells them, schedules the charge", bill["autopayStatus"] == "scheduled"
      and "You're on autopay" in emails[-1][2] and "Payment is due" not in emails[-1][2], (bill, emails))

# same, with automatic sending off: billed, but only the owner is told
store["invoices"].clear()
emails.clear()
store["owner_settings"]["default"]["auto_send_invoices_since"] = None
store["scheduled_work"]["j1"].update(status="completed", invoiceId=None, billingClaimedAt=None)
mowing_service.bill_due()
bill = next(iter(store["invoices"].values()))
check("auto-send off: a finished mow bills but nothing goes out or gets charged", not emails
      and not bill.get("autopayStatus") and "Automatic sending is off, so" in notes("mowingInvoice")[-1]["body"], bill)

# ---------- the safety switch ----------
settings.use_mock_firestore = False
check("a sandbox key is refused against the real database", pay.configured() is False)
settings.stripe_secret_key = "rk_live_x"
check("a live key is accepted", pay.configured() is True)
settings.use_mock_firestore, settings.stripe_secret_key = True, ""
check("no key: everything's off", pay.send_invoice("i1") == {"configured": False, "sent": False}
      and web.get("/api/v1/pay/x").status_code == 503 and hook("x", {}).status_code == 503 and pay.charge_due() == {})

print("\nall passed" if not failures else f"\n{failures} FAILED")
sys.exit(1 if failures else 0)
