"""Paying invoices online with Stripe: a no-login pay link per invoice, and
autopay for mowing clients.

Prices: an invoice's `total` is the CASH price. "Pay by bank" (ACH) charges
that; "Pay by card" charges the regular price (estimate_templates.
regular_price with the percent stamped on the invoice). The client picks on
our page first, and each choice opens a Stripe Checkout that can only take
that kind of payment (one payment method configuration each), so the amount
always matches how they pay. Card and bank details never touch Anchor.

Documents:
  invoice_links/{invoiceId}    the pay link (token hash, url), the Checkout
                               that's open right now, a pending autopay consent
  invoice_payments/{piId}      one record per Stripe payment (owner-read)
  client_autopay/{clientId}    the saved payment method, and which consent it's on
  autopay_consents/{sessionId} one record per opt-in, never overwritten or
                               deleted: the exact words, when, from where, how
                               they pay, the copy they were sent, when it ended
  invoices/{id}.onlinePayment  {status: processing|paid|failed, method, amount,
                               paymentIntentId, reason, auto, refunded, disputed}
  invoices/{id}.autopayStatus  scheduled|charging|done|failed|cancelled
                               (+ autopayChargeOn, autopayLabel)

An invoice is marked paid only here, from what Stripe itself reports: the
signed webhook, or the client coming back from Checkout (the same code,
fetching the payment from Stripe again), so a missed webhook heals itself.
Every step is safe to repeat; Stripe retries webhooks and can send them out
of order.

Autopay (mowing invoices only): the client opts in on the pay page, and it
starts once that payment clears. After that each mowing invoice is sent first,
then charged AUTOPAY_NOTICE_DAYS later (AUTOPAY_LONG_NOTICE_DAYS when it's over
the limit the client agreed to) by `charge_due` (hourly, from the
lead-outbox timer), with an idempotency key per invoice so it can't be
charged twice. Two failures in a row turn it off.

Off until every STRIPE_* setting exists. A sandbox key is refused against the
real database, so a test link can never end up on a real client's invoice.
"""

from __future__ import annotations

import hashlib
import logging
import secrets
import string
import time
from datetime import datetime, timedelta
from typing import Any, Callable, Optional

import stripe

from app.core.config import settings
from app.repositories.firestore_repository import FirestoreRepository
from app.services import estimate_templates as templates
from app.services import quote_link_service as quotes
from app.services.anchor_data_service import BUSINESS_TZ, _as_datetime, _now, _str

logger = logging.getLogger(__name__)

LINKS = "invoice_links"
PAYMENTS = "invoice_payments"
AUTOPAY = "client_autopay"
CONSENTS = "autopay_consents"
CONSENT_KEEP = timedelta(days=731)  # Nacha: keep each authorization 2 years after it ends
AUTOPAY_NOTICE_DAYS = 3       # days between sending the invoice and charging it
# Reg E (12 CFR 1005.10(d)): 10 days' notice when the amount varies, unless the
# client chose to get that only outside a range. The limit is saved with each
# agreement, so changing it here only affects new ones.
AUTOPAY_LONG_NOTICE_DAYS = 10
AUTOPAY_LIMIT = 200.0
AUTOPAY_MAX_FAILURES = 2
CHARGE_HOURS = (9, 18)        # only charge during the business day
STUCK_AFTER = timedelta(minutes=30)
# Stripe keeps an idempotency key at least 24h; past this a retry could charge again
RETRY_WINDOW = timedelta(hours=20)
MIN_CENTS = 50                # Stripe's minimum for USD

NOTIFY_PAID = "paymentReceived"      # relatedId = invoice id
NOTIFY_PROBLEM = "paymentProblem"    # relatedId = invoice id

WEBHOOK_EVENTS = [
    "checkout.session.completed", "checkout.session.async_payment_succeeded",
    "checkout.session.async_payment_failed",
    "payment_intent.succeeded", "payment_intent.processing", "payment_intent.payment_failed",
    "payment_intent.canceled", "charge.refunded", "charge.dispute.created",
]
METHOD_LABELS = {"card": "card", "bank": "bank transfer"}


class PaymentError(ValueError):
    """caller-facing; `status` is the HTTP status the route should use"""

    def __init__(self, message: str, status: int = 400):
        super().__init__(message)
        self.status = status


# ---------- setup ----------

def configured() -> bool:
    key = settings.stripe_secret_key.strip()
    if not (key and settings.stripe_webhook_secret and settings.stripe_pmc_card and settings.stripe_pmc_bank):
        return False
    return settings.use_mock_firestore or "_live_" in key


_clients: dict[str, stripe.StripeClient] = {}


def _stripe() -> stripe.StripeClient:
    key = settings.stripe_secret_key.strip()
    if key not in _clients:
        _clients[key] = stripe.StripeClient(key, max_network_retries=2)
    return _clients[key]


def _repo(name: str) -> FirestoreRepository:
    return FirestoreRepository(name)


def _where(collection: str, **equals: Any) -> list[dict]:
    from app.services import mowing_service

    return mowing_service._where(collection, **equals)


def _money(value: Any) -> str:
    return f"${float(value or 0):,.2f}"


def _day(value: datetime) -> str:
    local = value.astimezone(BUSINESS_TZ)
    return f"{local:%A, %B} {local.day}"


def _transact(collection: str, doc_id: str, decide: Callable[[dict], Optional[dict]]) -> tuple[dict, bool]:
    """re-read a document and apply `decide(current)`'s changes atomically.
    Returns (the document afterwards, whether anything was written)."""
    repo = _repo(collection)
    if repo.db is None:
        current = repo.get_by_id(doc_id) or {}
        changes = decide(current)
        if changes is None:
            return current, False
        return repo.update(doc_id, changes), True

    from google.cloud import firestore

    ref = repo.db.collection(collection).document(doc_id)

    @firestore.transactional
    def run(tx) -> tuple[dict, bool]:
        snap = ref.get(transaction=tx)
        current = (snap.to_dict() or {}) | {"id": doc_id}
        changes = decide(current)
        if changes is None:
            return current, False
        # update() replaces whole map fields (onlinePayment); set(merge) wouldn't
        tx.update(ref, changes)
        return current | changes, True

    return run(repo.db.transaction())


# ---------- the invoice ----------

def _invoice(invoice_id: str) -> dict:
    invoice = _repo("invoices").get_by_id(invoice_id) if invoice_id else None
    if invoice is None:
        raise PaymentError("Invoice not found.", 404)
    return invoice | {"id": invoice_id}


def amount_due(invoice: dict, method: str) -> float:
    """what this method pays: the regular price by card, the cash price by bank"""
    total = float(invoice.get("total") or 0)
    pct = invoice.get("cashDiscountPercent")
    if method == "card" and templates.cash_discount_on(pct):
        return templates.regular_price(total, pct)
    return total


def _cents(amount: float) -> int:
    return int(round(amount * 100))


def _online(invoice: dict) -> dict:
    value = invoice.get("onlinePayment")
    return dict(value) if isinstance(value, dict) else {}


def state(invoice: Optional[dict]) -> str:
    """open | processing | paid | closed"""
    if not invoice or invoice.get("archived"):
        return "closed"
    status = _str(invoice.get("status")).lower()
    if status == "paid":
        return "paid"
    if status not in {"sent", "approved"}:
        return "closed"
    if _online(invoice).get("status") == "processing" or invoice.get("autopayStatus") == "charging":
        return "processing"
    return "open" if _cents(float(invoice.get("total") or 0)) >= MIN_CENTS else "closed"


def is_settling(invoice: dict) -> bool:
    """money is already on its way (a bank payment clearing, or an autopay
    charge coming up), so don't chase the client or hold their mows"""
    return state(invoice) == "processing" or invoice.get("autopayStatus") == "scheduled"


def _estimate_of(invoice: dict) -> dict:
    """what quote_link_service needs to find and reach the client"""
    source = _str(invoice.get("sourceEstimateId"))
    estimate = _repo("estimates").get_by_id(source) if source else None
    return estimate or {"clientId": _str(invoice.get("clientId"))}


def _notify(kind: str, title: str, body: str, invoice_id: str) -> None:
    quotes._notify(kind, title, body, invoice_id)


# ---------- the pay link ----------

def pay_link(invoice_id: str) -> str:
    """the invoice's pay link, made the first time it's asked for. It never
    changes, so a PDF saved months ago still works."""
    link = _repo(LINKS).get_by_id(invoice_id)
    if link and _str(link.get("url")):
        return _str(link.get("url"))
    invoice = _invoice(invoice_id)
    token = secrets.token_urlsafe(16)
    url = f"{settings.frontend_base_url.rstrip('/')}/pay/{token}"
    record = {"id": invoice_id, "invoiceId": invoice_id, "clientId": _str(invoice.get("clientId")),
              "tokenHash": quotes._hash(token), "url": url, "createdAt": _now(),
              "openSessionId": None, "pendingAutopay": None}
    repo = _repo(LINKS)
    if repo.db is None:
        repo.create_with_id(invoice_id, record)
        return url
    from google.api_core.exceptions import AlreadyExists

    try:
        repo.db.collection(LINKS).document(invoice_id).create(record)
        return url
    except AlreadyExists:  # two requests at once: use the first one's
        return _str((repo.get_by_id(invoice_id) or {}).get("url"))


def link_for(invoice_id: str, client_id: Optional[str] = None) -> dict:
    """for the app: `client_id` limits a signed-in client to their own"""
    if not configured():
        return {"configured": False, "url": None}
    invoice = _invoice(invoice_id)
    if client_id is not None and _str(invoice.get("clientId")) != client_id:
        raise PaymentError("Invoice not found.", 404)
    current = state(invoice)
    return {"configured": True, "state": current,
            "url": pay_link(invoice_id) if current in {"open", "processing"} else None}


def _find(token: str) -> tuple[dict, dict]:
    if not configured():
        raise PaymentError("Online payment isn't available right now.", 503)
    link = _repo(LINKS).get_one_by_field("tokenHash", quotes._hash(_str(token))) if token else None
    if not link:
        raise PaymentError("This link isn't valid.", 404)
    return link, _invoice(_str(link.get("invoiceId")))


# ---------- autopay settings ----------

def _autopay(client_id: str) -> dict:
    return (_repo(AUTOPAY).get_by_id(client_id) or {}) if client_id else {}


def autopay_active(client_id: str) -> Optional[dict]:
    saved = _autopay(client_id)
    return saved if saved.get("status") == "on" and saved.get("paymentMethodId") else None


def consent_text(business: str) -> str:
    return (f"Turn on autopay. I authorize {business} to charge the payment method I use today for each of my future "
            f"mowing invoices, for the full amount of that invoice, which can change from one invoice to the next. "
            f"{business} sends me each invoice first. A charge of ${AUTOPAY_LIMIT:,.0f} or less is made "
            f"{AUTOPAY_NOTICE_DAYS} days later. I have the right to at least {AUTOPAY_LONG_NOTICE_DAYS} days' notice "
            f"when the amount changes, and I choose to get that longer notice only for a charge over "
            f"${AUTOPAY_LIMIT:,.0f}. Bank payments are charged the cash price and cards the regular "
            f"price. I can turn autopay off any time from any invoice's pay page or by contacting {business}. "
            f"{business} sends me a copy of this agreement.")


def _end_consent(consent_id: str, by: str) -> None:
    if consent_id:
        now = _now()
        _repo(CONSENTS).update(consent_id, {"endedAt": now, "endedBy": by, "keepUntil": now + CONSENT_KEEP})


def _send_consent_copy(invoice: dict, record: dict) -> None:
    """the client's own copy of what they agreed to (required for bank and
    debit card autopay), on the channel they use"""
    business = quotes._business()
    contact = quotes._contact(_estimate_of(invoice))
    at = (_as_datetime(record.get("at")) or _now()).astimezone(BUSINESS_TZ)
    reach = " or ".join(v for v in (business["phone"], business["email"]) if v)
    text = (f"Hi {quotes._first_name(contact['name'])}, autopay is on for your mowing invoices. Here's a copy of what "
            f"you agreed to, for your records.\n\n"
            f"\"{_str(record.get('text'))}\"\n\n"
            f"Agreed: {at:%B} {at.day}, {at.year} at {at:%I:%M %p}\nPaying with: {_str(record.get('label'))}\n\n"
            + (f"{business['name']}: {reach}\n\n" if reach else "")
            + f"See this copy or turn off autopay any time: {pay_link(invoice['id'])}")
    via = _send(invoice, text, f"Your autopay agreement with {business['name']}", "See or turn off autopay")
    sent = via in {"text", "email"}
    _repo(CONSENTS).update(record["id"], {"copyVia": via, "copySentAt": _now() if sent else None})
    if not sent:
        _notify(NOTIFY_PROBLEM, f"Send {contact['name']} their autopay agreement",
                "Anchor couldn't send their copy. Open the client, tap Autopay agreements, and send it to them.",
                invoice["id"])


def turn_off_autopay(client_id: str, by: str) -> bool:
    """stop future charges and forget the saved card or bank account. A
    scheduled charge is dropped by charge_due when it finds autopay off."""
    saved = _autopay(client_id)
    if saved.get("status") != "on":
        return False
    _repo(AUTOPAY).update(client_id, {"status": "off", "offAt": _now(), "offBy": by, "paymentMethodId": None})
    _end_consent(_str(saved.get("consentId")), by)
    for invoice in _where("invoices", clientId=client_id, autopayStatus="scheduled"):
        _transact("invoices", _str(invoice.get("id")), lambda cur: (
            {"autopayStatus": "cancelled", "updatedAt": _now()} if cur.get("autopayStatus") == "scheduled" else None))
    if saved.get("paymentMethodId"):
        try:
            _stripe().v1.payment_methods.detach(_str(saved.get("paymentMethodId")))
        except stripe.StripeError:
            logger.warning("couldn't detach a saved payment method for %s", client_id)
    return True


def _label(payment_method: Any) -> str:
    """'Visa ending 4242' / 'Chase account ending 6789'"""
    if payment_method is None:
        return "saved payment method"
    if payment_method.type == "us_bank_account":
        bank = payment_method.us_bank_account
        return f"{_str(bank.bank_name) or 'Bank'} account ending {bank.last4}"
    if payment_method.type == "card":
        return f"{_str(payment_method.card.brand).replace('_', ' ').title() or 'Card'} ending {payment_method.card.last4}"
    return "saved payment method"


def _activate_autopay(invoice: dict, session: Any, method: str) -> None:
    """the opt-in payment cleared: remember how they paid"""
    intent = session.payment_intent
    client_id = _str(invoice.get("clientId"))
    link = _repo(LINKS).get_by_id(invoice["id"]) or {}
    consent = link.get("pendingAutopay") or {}
    if consent.get("sessionId") != session.id or not intent.payment_method or not session.customer:
        return  # already handled, or not the payment they agreed on
    saved = _stripe().v1.payment_methods.retrieve(_id(intent.payment_method))
    # the consent record first, so autopay is never on without one
    record = {"id": session.id, "clientId": client_id, "invoiceId": invoice["id"],
              "invoiceNumber": _str(invoice.get("invoiceNumber")), "method": method, "label": _label(saved),
              "startedAt": _now(), "endedAt": None, "endedBy": None, "keepUntil": None} \
        | {k: consent.get(k) for k in ("text", "limit", "at", "ip", "userAgent")}
    if _repo(CONSENTS).get_by_id(session.id) is None:
        _repo(CONSENTS).create_with_id(session.id, record)
    before = _autopay(client_id)
    if before.get("status") == "on" and before.get("consentId") != session.id:
        _end_consent(_str(before.get("consentId")), "replaced")
    _repo(AUTOPAY).create_with_id(client_id, {
        "clientId": client_id, "status": "on", "customerId": _id(session.customer), "paymentMethodId": saved.id,
        "method": method, "label": _label(saved), "failures": 0, "onAt": _now(), "offAt": None, "offBy": None,
        "consentId": session.id, "limit": record["limit"],
    })
    _repo(LINKS).update(invoice["id"], {"pendingAutopay": None})
    # the webhook and the client's return can both get here: tell people once
    _, first = _transact(CONSENTS, session.id, lambda cur: None if cur.get("copyClaimedAt")
                         else {"copyClaimedAt": _now()})
    if not first:
        return
    try:
        _send_consent_copy(invoice, record)
    except Exception:  # the payment itself is already recorded; don't undo it
        logger.exception("couldn't send the autopay agreement for %s", client_id)
        _notify(NOTIFY_PROBLEM, "An autopay agreement copy didn't go out",
                "Open the client, tap Autopay agreements, and send it to them.", invoice["id"])
    _notify(NOTIFY_PAID, f"{quotes._contact(_estimate_of(invoice))['name']} turned on autopay",
            f"Future mowing invoices are charged to their {_label(saved)}, {AUTOPAY_NOTICE_DAYS} days after each "
            f"one is sent ({AUTOPAY_LONG_NOTICE_DAYS} days if it's over ${AUTOPAY_LIMIT:,.0f}).", invoice["id"])


# ---------- the client's page ----------

def public_view(token: str) -> dict:
    link, invoice = _find(token)
    owner = quotes._owner()
    business = quotes._business() | {"logo": quotes._logo(owner)}
    current = state(invoice)
    contact = quotes._contact(_estimate_of(invoice))
    online = _online(invoice)
    pct = invoice.get("cashDiscountPercent")
    total = float(invoice.get("total") or 0)
    saved = autopay_active(_str(invoice.get("clientId")))
    agreed = (_repo(CONSENTS).get_by_id(_str(saved.get("consentId"))) or {}) if saved and saved.get("consentId") else {}
    agreed_at = _as_datetime(agreed.get("at"))
    charge_on = _as_datetime(invoice.get("autopayChargeOn"))
    created = _as_datetime(invoice.get("createdAt"))
    return {
        "state": current, "business": business, "number": _str(invoice.get("invoiceNumber")),
        "firstName": quotes._first_name(contact["name"]), "date": created.isoformat() if created else None,
        "address": _str(invoice.get("propertyAddress")),
        "lines": quotes.grouped_lines(invoice.get("services") or [], lambda i: {
            "name": _str(i.get("name")), "description": _str(i.get("description")),
            "price": float(i.get("price") or 0)}),
        "notes": _str(invoice.get("notes")), "terms": _str(invoice.get("terms")),
        "total": total, "bankAmount": amount_due(invoice, "bank"), "cardAmount": amount_due(invoice, "card"),
        "cashDiscountLabel": templates.cash_discount_label(pct) if templates.cash_discount_on(pct) else None,
        "paid": {"amount": float(invoice.get("amountPaid") or total)} if current == "paid" else None,
        "failed": online.get("reason") if current == "open" and online.get("status") == "failed" else None,
        "autopay": {
            "offered": current == "open" and invoice.get("origin") == "mowing" and not saved,
            "consent": consent_text(business["name"]),
            "on": bool(saved), "label": _str((saved or {}).get("label")),
            "agreed": {"text": _str(agreed.get("text")), "at": agreed_at.isoformat() if agreed_at else None}
            if agreed else None,
            "chargeOn": charge_on.isoformat()
            if current == "open" and charge_on and invoice.get("autopayStatus") == "scheduled" else None,
        },
    }


def _customer(client_id: str, contact: dict) -> str:
    """the client's Stripe customer (only needed to save a payment method)"""
    saved = _autopay(client_id)
    if saved.get("customerId"):
        return _str(saved.get("customerId"))
    params: dict = {"name": contact["name"], "metadata": {"clientId": client_id}}
    if contact["email"]:
        params["email"] = contact["email"]
    customer = _stripe().v1.customers.create(params)
    _repo(AUTOPAY).update(client_id, {"id": client_id, "clientId": client_id, "customerId": customer.id,
                                      "status": _str(saved.get("status")) or "off"})
    return customer.id


def _close_open_checkout(link: dict) -> None:
    """an invoice has at most one Checkout open, so it can't be paid twice.
    If the open one turns out to be finished, record it instead."""
    session_id = _str(link.get("openSessionId"))
    if not session_id:
        return
    try:
        _stripe().v1.checkout.sessions.expire(session_id)
    except stripe.InvalidRequestError:
        apply_session(session_id)  # already completed or expired
    _repo(LINKS).update(_str(link.get("invoiceId")), {"openSessionId": None})


def start_checkout(token: str, method: str, autopay: bool = False, *, ip: str = "", user_agent: str = "") -> dict:
    """open Stripe's payment page for this invoice; returns its URL"""
    if method not in METHOD_LABELS:
        raise PaymentError("Pay by bank or card.")
    link, invoice = _find(token)
    if state(invoice) == "open":
        _close_open_checkout(link)
        invoice = _invoice(invoice["id"])
    if state(invoice) != "open":
        raise PaymentError({"paid": "This invoice is already paid.",
                            "processing": "A payment for this invoice is already processing."}
                           .get(state(invoice), "This invoice can't be paid online."), 409)
    autopay = autopay and invoice.get("origin") == "mowing"
    amount = amount_due(invoice, method)
    number = _str(invoice.get("invoiceNumber"))
    client_id = _str(invoice.get("clientId"))
    contact = quotes._contact(_estimate_of(invoice))
    page = _str(link.get("url"))
    metadata = {"invoiceId": invoice["id"], "clientId": client_id, "invoiceNumber": number, "method": method,
                "kind": "checkout", "autopay": "1" if autopay else "0"}
    intent: dict = {"description": f"Invoice {number}", "metadata": metadata}
    if contact["email"]:
        intent["receipt_email"] = contact["email"]
    description = ", ".join(_str(i.get("name")) for i in invoice.get("services") or []
                            if isinstance(i, dict) and _str(i.get("name")))[:400]
    product: dict = {"name": f"Invoice {number}"}
    if description:
        product["description"] = description
    params: dict = {
        "mode": "payment",
        "line_items": [{"quantity": 1, "price_data": {"currency": "usd", "unit_amount": _cents(amount),
                                                      "product_data": product}}],
        "payment_method_configuration": settings.stripe_pmc_card if method == "card" else settings.stripe_pmc_bank,
        "payment_intent_data": intent, "metadata": metadata, "client_reference_id": invoice["id"],
        "success_url": f"{page}?session_id={{CHECKOUT_SESSION_ID}}", "cancel_url": page,
        "expires_at": int(time.time()) + 31 * 60,  # Stripe's minimum is 30 minutes
        "integration_identifier": "anchor_invoice_" + "".join(
            secrets.choice(string.ascii_lowercase) for _ in range(8)),
    }
    if method == "bank":
        # bank login only: a typed-in account waits up to 10 days on the client
        # confirming two test deposits, with the invoice stuck as processing
        params["payment_method_options"] = {"us_bank_account": {"verification_method": "instant"}}
    if autopay:
        intent["setup_future_usage"] = "off_session"
        params["customer"] = _customer(client_id, contact)
    elif contact["email"]:
        params["customer_email"] = contact["email"]
    try:
        session = _stripe().v1.checkout.sessions.create(params)
    except stripe.StripeError as exc:
        logger.exception("couldn't open checkout for %s", number)
        raise PaymentError("The payment page couldn't open. Please try again in a minute.", 502) from exc
    _repo(LINKS).update(invoice["id"], {
        "openSessionId": session.id,
        "pendingAutopay": {"sessionId": session.id, "text": consent_text(quotes._business()["name"]),
                           "limit": AUTOPAY_LIMIT, "at": _now(),
                           "ip": ip[:64], "userAgent": user_agent[:300]} if autopay else None,
    })
    return {"url": session.url}


def client_returned(token: str, session_id: str) -> dict:
    """back from Checkout: record the result right away instead of waiting
    for the webhook"""
    _, invoice = _find(token)
    try:
        apply_session(session_id, only_invoice=invoice["id"])
    except stripe.StripeError:
        logger.warning("couldn't look up a returning checkout; the webhook will handle it")
    return public_view(token)


def autopay_off_from_page(token: str) -> dict:
    _, invoice = _find(token)
    if turn_off_autopay(_str(invoice.get("clientId")), "client"):
        _notify(NOTIFY_PROBLEM, f"{quotes._contact(_estimate_of(invoice))['name']} turned off autopay",
                "Their mowing invoices go back to being paid by hand.", invoice["id"])
    return public_view(token)


# ---------- recording what Stripe says ----------

def _id(value: Any) -> str:
    return _str(value if isinstance(value, str) else getattr(value, "id", "") if value else "")


def _meta(obj: Any) -> dict:
    data = getattr(obj, "metadata", None)
    if not data:
        return {}
    return data.to_dict() if hasattr(data, "to_dict") else dict(data)


def _method_of(intent: Any, fallback: str) -> str:
    """how they really paid, from the charge itself"""
    charge = getattr(intent, "latest_charge", None)
    details = None if charge is None or isinstance(charge, str) else charge.payment_method_details
    kind = details.type if details else ""
    return {"card": "card", "us_bank_account": "bank"}.get(kind, fallback)


def _record(intent_id: str, invoice: dict, **fields: Any) -> None:
    repo = _repo(PAYMENTS)
    base = {"id": intent_id, "invoiceId": invoice["id"], "invoiceNumber": _str(invoice.get("invoiceNumber")),
            "clientId": _str(invoice.get("clientId")), "updatedAt": _now()}
    repo.update(intent_id, base | fields)


def _succeeded(invoice_id: str, intent_id: str, method: str, amount: float, auto: bool) -> None:
    outcome: dict = {}

    def decide(cur: dict) -> Optional[dict]:
        outcome.clear()
        online = _online(cur)
        if _str(cur.get("status")) == "paid":
            if online.get("paymentIntentId") != intent_id:
                outcome["duplicate"] = True
            return None
        if online.get("paymentIntentId") == intent_id and online.get("disputed"):
            return None  # an old "succeeded" arriving after the bank took it back
        outcome["paid"] = True
        now = _now()
        return {"status": "paid", "paymentMethod": method, "amountPaid": amount, "paidAt": now, "updatedAt": now,
                "autopayStatus": "done" if auto else ("cancelled" if cur.get("autopayStatus") == "scheduled"
                                                      else cur.get("autopayStatus")),
                "onlinePayment": {"status": "paid", "method": method, "amount": amount, "at": now,
                                  "paymentIntentId": intent_id, "auto": auto, "reason": None}}

    invoice, _ = _transact("invoices", invoice_id, decide)
    invoice["id"] = invoice_id
    already = (_repo(PAYMENTS).get_by_id(intent_id) or {}).get("status") == "succeeded"
    _record(intent_id, invoice, status="succeeded", method=method, amount=amount, auto=auto)
    if not (outcome.get("paid") or outcome.get("duplicate")) or already:
        return
    name = quotes._contact(_estimate_of(invoice))["name"]
    number = _str(invoice.get("invoiceNumber"))
    if outcome.get("duplicate"):
        _notify(NOTIFY_PROBLEM, f"{number} was paid twice",
                f"{name} paid {_money(amount)} online by {METHOD_LABELS[method]}, but {number} was already marked "
                "paid. If both payments are real, refund this one in Stripe.", invoice_id)
        return
    if auto:
        _repo(AUTOPAY).update(_str(invoice.get("clientId")), {"failures": 0})
    _notify(NOTIFY_PAID, f"{name} paid {number}",
            f"{_money(amount)} by {METHOD_LABELS[method]}{' (autopay)' if auto else ''}.", invoice_id)


def _processing(invoice_id: str, intent_id: str, method: str, amount: float, auto: bool) -> None:
    def decide(cur: dict) -> Optional[dict]:
        online = _online(cur)
        if _str(cur.get("status")) == "paid" or online.get("paymentIntentId") == intent_id:
            return None  # a late or repeated event for something already recorded
        now = _now()
        return {"updatedAt": now, "autopayStatus": "charging" if auto else (
                    "cancelled" if cur.get("autopayStatus") == "scheduled" else cur.get("autopayStatus")),
                "onlinePayment": {"status": "processing", "method": method, "amount": amount, "at": now,
                                  "paymentIntentId": intent_id, "auto": auto, "reason": None}}

    invoice, changed = _transact("invoices", invoice_id, decide)
    if changed:
        _record(intent_id, invoice | {"id": invoice_id}, status="processing", method=method, amount=amount, auto=auto)


def _failed(invoice_id: str, intent_id: str, method: str, amount: float, auto: bool, reason: str) -> None:
    def decide(cur: dict) -> Optional[dict]:
        online = _online(cur)
        same = online.get("paymentIntentId") == intent_id
        if _str(cur.get("status")) == "paid" or (same and online.get("status") == "failed"):
            return None
        if online.get("status") == "processing" and not same:
            return None  # a newer payment is under way
        now = _now()
        return {"updatedAt": now, "autopayStatus": "failed" if auto else cur.get("autopayStatus"),
                "onlinePayment": {"status": "failed", "method": method, "amount": amount, "at": now,
                                  "paymentIntentId": intent_id, "auto": auto, "reason": reason}}

    invoice, changed = _transact("invoices", invoice_id, decide)
    if not changed:
        return
    invoice["id"] = invoice_id
    _record(intent_id, invoice, status="failed", method=method, amount=amount, auto=auto, reason=reason)
    client_id = _str(invoice.get("clientId"))
    turned_off = False
    if auto:
        failures = int(_autopay(client_id).get("failures") or 0) + 1
        _repo(AUTOPAY).update(client_id, {"failures": failures})
        if failures >= AUTOPAY_MAX_FAILURES:
            turned_off = turn_off_autopay(client_id, "anchor")
    contact = quotes._contact(_estimate_of(invoice))
    number = _str(invoice.get("invoiceNumber"))
    text = (f"Hi {quotes._first_name(contact['name'])}, your {METHOD_LABELS[method]} payment of {_money(amount)} for "
            f"invoice {number} didn't go through. "
            + ("We've turned autopay off for now. " if turned_off else "")
            + f"You can pay it here: {pay_link(invoice_id)}")
    via = _send(invoice, text, f"Your payment for invoice {number} didn't go through", "Pay invoice")
    _notify(NOTIFY_PROBLEM, f"{contact['name']}'s payment for {number} didn't go through",
            f"{_money(amount)} by {METHOD_LABELS[method]}{' (autopay)' if auto else ''}: {reason} "
            + ("They've been told and sent the pay link." if via in {"text", "email"}
               else "They haven't been told; there's no way to reach them from here yet.")
            + (" Autopay is off for them after two failures in a row." if turned_off else ""), invoice_id)


def _reason(intent: Any) -> str:
    error = getattr(intent, "last_payment_error", None)
    message = _str(getattr(error, "message", "")) if error else ""
    return message or "The bank or card company didn't approve it."


def apply_session(session_id: str, only_invoice: Optional[str] = None) -> str:
    """record a Checkout's current result, fetched fresh from Stripe"""
    session = _stripe().v1.checkout.sessions.retrieve(
        session_id, {"expand": ["payment_intent.latest_charge"]})
    meta = _meta(session)
    invoice_id = _str(meta.get("invoiceId"))
    if not invoice_id or (only_invoice and invoice_id != only_invoice):
        return "ignored"
    if session.status != "complete" or not session.payment_intent:
        return "not finished"
    invoice = _repo("invoices").get_by_id(invoice_id)
    if invoice is None:
        logger.error("Stripe payment for a missing invoice %s", invoice_id)
        return "no invoice"
    intent = session.payment_intent
    amount = (session.amount_total or 0) / 100
    method = _method_of(intent, _str(meta.get("method")) or "card")
    if session.payment_status == "paid":
        _succeeded(invoice_id, intent.id, method, amount, False)
        if meta.get("autopay") == "1":
            _activate_autopay(invoice | {"id": invoice_id}, session, method)
        return "paid"
    if intent.status in {"requires_payment_method", "canceled"}:
        _failed(invoice_id, intent.id, method, amount, False, _reason(intent))
        return "failed"
    _processing(invoice_id, intent.id, method, amount, False)
    return "processing"


def apply_autopay(intent_id: str) -> str:
    """record an autopay charge's current result, fetched fresh from Stripe"""
    intent = _stripe().v1.payment_intents.retrieve(intent_id, {"expand": ["latest_charge"]})
    meta = _meta(intent)
    invoice_id = _str(meta.get("invoiceId"))
    if meta.get("kind") != "autopay" or not invoice_id or _repo("invoices").get_by_id(invoice_id) is None:
        return "ignored"
    amount = intent.amount / 100
    method = _method_of(intent, _str(meta.get("method")) or "card")
    if intent.status == "succeeded":
        _succeeded(invoice_id, intent.id, method, amount, True)
        return "paid"
    if intent.status == "processing":
        _processing(invoice_id, intent.id, method, amount, True)
        return "processing"
    reason = "Their bank wants them to confirm it themselves." if intent.status == "requires_action" \
        else _reason(intent)
    _failed(invoice_id, intent.id, method, amount, True, reason)
    return "failed"


def _refunded(charge: Any) -> str:
    record = _repo(PAYMENTS).get_by_id(_id(charge.payment_intent)) if charge.payment_intent else None
    if not record:
        return "ignored"
    amount = (charge.amount_refunded or 0) / 100

    def decide(cur: dict) -> Optional[dict]:
        online = _online(cur)
        if online.get("paymentIntentId") != record["id"] or online.get("refunded") == amount:
            return None
        return {"onlinePayment": online | {"refunded": amount}, "updatedAt": _now()}

    _transact("invoices", _str(record.get("invoiceId")), decide)
    _repo(PAYMENTS).update(record["id"], {"refunded": amount, "updatedAt": _now()})
    return "refund recorded"


def _disputed(dispute: Any) -> str:
    """a card dispute can be fought in Stripe, so only tell the owner. A bank
    (ACH) dispute is final and the money is already gone, so the invoice goes
    back to unpaid."""
    record = _repo(PAYMENTS).get_by_id(_id(dispute.payment_intent)) if dispute.payment_intent else None
    if not record or record.get("disputeId") == dispute.id:
        return "ignored"
    bank = record.get("method") == "bank"
    invoice_id = _str(record.get("invoiceId"))

    def decide(cur: dict) -> Optional[dict]:
        online = _online(cur)
        if online.get("paymentIntentId") != record["id"]:
            return None
        changes: dict = {"onlinePayment": online | {"disputed": True}, "updatedAt": _now()}
        if bank:
            changes |= {"status": "sent", "paymentMethod": None, "amountPaid": None, "paidAt": None}
            changes["onlinePayment"] |= {"status": "failed", "reason": "Their bank took the payment back."}
        return changes

    _transact("invoices", invoice_id, decide)
    _repo(PAYMENTS).update(record["id"], {"disputeId": dispute.id, "disputed": True, "updatedAt": _now()})
    client_id = _str(record.get("clientId"))
    was_on = bank and turn_off_autopay(client_id, "anchor")
    number = _str(record.get("invoiceNumber"))
    amount = _money((dispute.amount or 0) / 100)
    _notify(NOTIFY_PROBLEM, f"{number} payment disputed",
            (f"The client's bank took back {amount}. Bank disputes are final, so {number} is marked unpaid again."
             + (" Autopay is off for them." if was_on else "") + " Contact the client to sort it out."
             if bank else
             f"A client disputed {amount} with their card company. Answer it in Stripe before its deadline."),
            invoice_id)
    return "dispute recorded"


def handle_event(event: Any) -> str:
    """one verified webhook event. Raises on a problem so Stripe retries."""
    kind, obj = event.type, event.data.object
    if kind.startswith("checkout.session."):
        return apply_session(obj.id) if _meta(obj).get("invoiceId") else "ignored"
    if kind.startswith("payment_intent."):
        return apply_autopay(obj.id) if _meta(obj).get("kind") == "autopay" else "ignored"
    if kind == "charge.refunded":
        return _refunded(obj)
    if kind == "charge.dispute.created":
        return _disputed(obj)
    return "ignored"


def read_event(payload: bytes, signature: str) -> Any:
    """verify Stripe's signature; raises PaymentError 400 if it isn't theirs"""
    try:
        return _stripe().construct_event(payload, signature, settings.stripe_webhook_secret)
    except (ValueError, stripe.SignatureVerificationError) as exc:
        raise PaymentError("Invalid signature.", 400) from exc


# ---------- charging autopay ----------

def next_charge_date(amount: float, limit: Any, now: Optional[datetime] = None) -> datetime:
    """`limit` is the one in the client's own agreement; without one, every
    charge gets the long notice"""
    if amount <= float(limit or 0):
        days = AUTOPAY_NOTICE_DAYS
    else:
        days = AUTOPAY_LONG_NOTICE_DAYS + 1  # charges run in the morning: a full 10 days, never 9 and a bit
    local = (now or _now()).astimezone(BUSINESS_TZ) + timedelta(days=days)
    return local.replace(hour=CHARGE_HOURS[0], minute=0, second=0, microsecond=0)


def schedule_autopay(invoice: dict, saved: dict, charge_on: datetime) -> bool:
    """call once the client has been sent the invoice (the notice they agreed to)"""
    _, changed = _transact("invoices", invoice["id"], lambda cur: (
        {"autopayStatus": "scheduled", "autopayChargeOn": charge_on, "autopayLabel": _str(saved.get("label")),
         "updatedAt": _now()} if state(cur) == "open" and not cur.get("autopayStatus") else None))
    return changed


def _charge(invoice_id: str) -> str:
    now = _now()
    invoice = _invoice(invoice_id)
    saved = autopay_active(_str(invoice.get("clientId")))

    # a client halfway through paying it themselves: close that first
    link = _repo(LINKS).get_by_id(invoice_id)
    if link and invoice.get("autopayStatus") == "scheduled":
        _close_open_checkout(link)

    def claim(cur: dict) -> Optional[dict]:
        if cur.get("autopayStatus") == "charging":
            return {"updatedAt": now} if not _online(cur).get("status") == "processing" else None
        if cur.get("autopayStatus") != "scheduled":
            return None
        if state(cur) != "open" or not saved:
            return {"autopayStatus": "cancelled", "updatedAt": now}
        return {"autopayStatus": "charging", "autopayClaimedAt": now, "updatedAt": now}

    invoice, changed = _transact("invoices", invoice_id, claim)
    if not changed or invoice.get("autopayStatus") != "charging":
        return "skipped"
    claimed = _as_datetime(invoice.get("autopayClaimedAt")) or now
    if not saved or now - claimed > RETRY_WINDOW:
        _transact("invoices", invoice_id, lambda cur: {"autopayStatus": "failed", "updatedAt": now})
        _notify(NOTIFY_PROBLEM, f"Check the autopay charge for {_str(invoice.get('invoiceNumber'))}",
                "Anchor couldn't confirm whether it went through. Look it up in Stripe before charging again.",
                invoice_id)
        return "gave up"
    method = _str(saved.get("method")) or "card"
    amount = amount_due(invoice, method)
    number = _str(invoice.get("invoiceNumber"))
    params: dict = {
        "amount": _cents(amount), "currency": "usd", "customer": _str(saved.get("customerId")),
        "payment_method": _str(saved.get("paymentMethodId")), "off_session": True, "confirm": True,
        "automatic_payment_methods": {"enabled": True, "allow_redirects": "never"},
        "payment_method_configuration": settings.stripe_pmc_card if method == "card" else settings.stripe_pmc_bank,
        "description": f"Invoice {number} (autopay)",
        "metadata": {"invoiceId": invoice_id, "clientId": _str(invoice.get("clientId")), "invoiceNumber": number,
                     "method": method, "kind": "autopay", "consentId": _str(saved.get("consentId"))},
    }
    email = quotes._contact(_estimate_of(invoice))["email"]
    if email:
        params["receipt_email"] = email
    try:
        intent = _stripe().v1.payment_intents.create(params, {"idempotency_key": f"autopay-{invoice_id}"})
        return apply_autopay(intent.id)
    except stripe.CardError as exc:  # declined
        intent = getattr(exc.error, "payment_intent", None) if exc.error else None
        intent_id = _id(intent) or (intent.get("id") if isinstance(intent, dict) else "")
        _failed(invoice_id, intent_id or f"autopay-{invoice_id}", method, amount, True,
                _str(exc.user_message) or "The card was declined.")
        return "failed"
    except stripe.InvalidRequestError as exc:  # e.g. the saved method no longer exists; retrying won't help
        logger.exception("autopay charge refused for %s", number)
        _failed(invoice_id, f"autopay-{invoice_id}", method, amount, True,
                "Stripe refused the charge (" + (_str(exc.code) or "invalid request") + ").")
        return "failed"
    # any other StripeError (network, Stripe down) is retried by the next run
    # with the same idempotency key, which can't charge twice


def charge_due(now: Optional[datetime] = None) -> dict:
    """charge autopay invoices whose notice period is over. Hourly, during
    the business day; reads only invoices waiting on autopay."""
    if not configured():
        return {}
    now = now or _now()
    if not CHARGE_HOURS[0] <= now.astimezone(BUSINESS_TZ).hour < CHARGE_HOURS[1]:
        return {}
    results: dict[str, int] = {}
    due = [i for i in _where("invoices", autopayStatus="scheduled")
           if (_as_datetime(i.get("autopayChargeOn")) or now) <= now]
    due += [i for i in _where("invoices", autopayStatus="charging")
            if not _online(i).get("status") == "processing"
            and now - (_as_datetime(i.get("autopayClaimedAt")) or now) > STUCK_AFTER]
    for invoice in due:
        try:
            outcome = _charge(_str(invoice.get("id"))) or "retry"
        except Exception:
            logger.exception("autopay charge failed for %s", invoice.get("invoiceNumber"))
            outcome = "retry"
        results[outcome] = results.get(outcome, 0) + 1
    return results


# ---------- sending invoices ----------

def auto_send_since() -> Optional[datetime]:
    """when the owner turned on automatic invoice sending (Owner Settings).
    None = off, which is also the default: nothing goes to a client by itself."""
    return _as_datetime(quotes._owner().get("auto_send_invoices_since"))


def may_auto_send(invoice: dict) -> bool:
    """only invoices made after the switch was turned on, so turning it on
    never messages anyone about an older one"""
    since, created = auto_send_since(), _as_datetime(invoice.get("createdAt"))
    return bool(since and created and created >= since)


def email_body(text: str, url: str) -> str:
    """the same message without the bare link: the email's button carries it"""
    if not url:
        return text
    kept = [p for p in text.split("\n\n") if not (p.startswith("Pay online") and url in p)]
    return "\n\n".join(kept).replace(f": {url}", ".")


def _send(invoice: dict, text: str, subject: str, button: str, prefer: Optional[str] = None) -> str:
    """the client's channel (text stays text, email stays email), with the
    pay link as a button in emails. A text needs their opt-in or a text
    conversation they're already in. Returns text | email | held | failed."""
    estimate = _estimate_of(invoice)
    contact = quotes._contact(estimate)
    options = quotes.channels(estimate, contact)
    can_text = contact["smsOptIn"] or any(
        e.get("channel") == "text" and e.get("direction") == "inbound"
        for e in quotes._conversation(contact, estimate))
    order = [prefer or options["default"] or "email"]
    order += [c for c in ("email", "text") if c not in order]
    url = pay_link(invoice["id"])
    for channel in order:
        if not options[channel]["available"] or (channel == "text" and not can_text):
            continue
        try:
            if channel == "text":
                quotes._send_text(contact, estimate, text, kind="invoice")
            else:
                quotes._send_email(contact, estimate, subject, text,
                                   quotes._email_html(email_body(text, url), button, url), kind="invoice")
        except Exception:
            logger.exception("couldn't send invoice %s by %s", invoice.get("invoiceNumber"), channel)
            return "failed"
        return channel
    return "held"


def how_to_pay(invoice: dict) -> tuple[str, Optional[dict], Optional[datetime]]:
    """the "how this gets paid" paragraph for an invoice message, and the
    autopay charge to schedule once it's been sent"""
    url = pay_link(invoice["id"])
    saved = autopay_active(_str(invoice.get("clientId"))) if invoice.get("origin") == "mowing" else None
    if saved and state(invoice) == "open" and not invoice.get("autopayStatus"):
        amount = amount_due(invoice, _str(saved.get("method")))
        when = next_charge_date(amount, saved.get("limit"))
        return (f"You're on autopay, so there's nothing to do. We'll charge {_money(amount)} to your {_str(saved['label'])} "
                f"on {_day(when)}. See this invoice or turn off autopay here: {url}", saved, when)
    return f"Pay online by bank or card: {url}", None, None


def send_invoice(invoice_id: str, kind: str = "invoice", channel: Optional[str] = None,
                 automatic: bool = True) -> dict:
    """send (or remind about) an invoice with its pay link. `automatic` sends
    (new invoices and reminders) need the owner's "Send invoices
    automatically" setting, and respect the client's own switch."""
    if not configured():
        return {"configured": False, "sent": False}
    invoice = _invoice(invoice_id)
    if state(invoice) != "open":
        raise PaymentError("Only an unpaid invoice can be sent.", 409)
    if kind == "reminder" and is_settling(invoice):
        return {"configured": True, "sent": False, "reason": "A payment is already on its way."}
    if automatic and not may_auto_send(invoice):
        return {"configured": True, "sent": False, "reason": "Automatic invoice sending is off."}
    if automatic and kind == "invoice" and \
            (_repo("client_signups").get_by_id(_str(invoice.get("clientId"))) or {}).get("auto_send_invoices") is False:
        return {"configured": True, "sent": False, "reason": "Automatic sending is off for this client."}
    number, total = _str(invoice.get("invoiceNumber")), float(invoice.get("total") or 0)
    business = quotes._business()["name"]
    name = quotes._contact(_estimate_of(invoice))["name"]
    pct = invoice.get("cashDiscountPercent")
    price = _money(total) + (f" with the cash discount, or {_money(templates.regular_price(total, pct))} by card"
                             if templates.cash_discount_on(pct) else "")
    pay, saved, charge_on = how_to_pay(invoice)
    first = quotes._first_name(name)
    if kind == "reminder":
        text = f"Hi {first}, a reminder from {business} that invoice {number} is still unpaid: {price}.\n\n{pay}"
        subject = f"Reminder: invoice {number} from {business}"
    else:
        lines = "\n".join(f"- {_str(i.get('name'))}: {_money(i.get('price')).replace('$-', '-$')}"
                          for i in invoice.get("services") or [] if isinstance(i, dict))
        text = f"Hi {first}, here's your invoice {number} from {business}: {price}.\n\n{lines}\n\n{pay}\n\nThank you!"
        subject = f"Invoice {number} from {business}"
    via = _send(invoice, text, subject, "View and pay invoice", channel)
    if via in {"text", "email"}:
        _repo("invoices").update(invoice_id, {"lastSentAt": _now(), "lastSentVia": via})
        if saved and charge_on:
            schedule_autopay(invoice, saved, charge_on)
        return {"configured": True, "sent": True, "channel": via}
    reason = "There's no way to reach them yet (texts wait for Quo, and there's no email on file)." \
        if via == "held" else "Sending failed."
    if automatic:
        _notify(NOTIFY_PROBLEM, f"{number} didn't go out to {name}",
                f"{reason} Copy the pay link from the invoice and send it yourself.", invoice_id)
    return {"configured": True, "sent": False, "reason": reason}
