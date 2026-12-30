"""Several properties quoted together: one link, one signature, one estimate
each (quote_link_service.py), and the mowing payment hold that goes with it.
Runs on the in-memory database; sends nothing.

  .venv/bin/python tests/test_quote_groups.py
"""

import base64
import io
import os
import re
import sys
import zlib
from datetime import datetime, timedelta, timezone
from pathlib import Path

os.environ.update(USE_MOCK_FIRESTORE="true", STRIPE_SECRET_KEY="", RESEND_API_KEY="test", QUO_API_KEY="",
                  ANTHROPIC_API_KEY="", TWILIO_ACCOUNT_SID="", TWILIO_AUTH_TOKEN="")
os.environ.pop("GOOGLE_SERVICE_ACCOUNT_JSON_BASE64", None)
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from fastapi.testclient import TestClient  # noqa: E402
from PIL import Image  # noqa: E402

from app.main import app  # noqa: E402
from app.repositories.firestore_repository import FirestoreRepository  # noqa: E402
from app.services import mowing_service as mowing  # noqa: E402
from app.services import quote_link_service as quotes  # noqa: E402
from app.services.anchor_data_service import _now  # noqa: E402

store = FirestoreRepository._memory_store
api = TestClient(app)
failures = 0
emails = []
quotes._send_email = lambda contact, est, subject, text, html, attachments=None, **k: \
    emails.append((contact["email"], subject, text, attachments or []))


def check(name, ok, detail=""):
    global failures
    failures += 0 if ok else 1
    print(("PASS " if ok else "FAIL ") + name, "" if ok else detail)


def refused(fn, *a, **k):
    try:
        fn(*a, **k)
    except quotes.QuoteLinkError as exc:
        return str(exc)
    return None


for c in ("client_signups", "estimates", "invoices", "scheduled_work", "notifications", "estimate_links",
          "estimate_approvals", "legal_documents", "requests", "comms_log"):
    store[c] = {}
store["owner_settings"] = {"default": {"company_name": "RP Landscaping"}}
store["client_signups"]["c1"] = {"id": "c1", "first_name": "Lana", "last_name": "Lord", "email": "lana@example.com",
                                 "address": "1 Maple St"}
for doc in ("mowing_policy", "fall_cleanup_policy"):
    store["legal_documents"][doc] = {"id": doc, "title": doc.replace("_", " ").title(), "content": "# P\n\nRules."}
png = io.BytesIO()
Image.new("RGB", (60, 20), "white").save(png, "PNG")
SIG = "data:image/png;base64," + base64.b64encode(png.getvalue()).decode()


def mow(eid, number, address, weekly, group="g1", client="c1", **extra):
    store["estimates"][eid] = {
        "id": eid, "estimateNumber": number, "clientId": client, "type": "mowing", "status": "pending", "services": [],
        "groupId": group, "propertyId": eid, "propertyAddress": address, "cashDiscountPercent": 3.5, "createdAt": _now(), "revisionNumber": 1,
        "mowing": {"frequencyPrices": {"weekly": weekly, "biweekly": weekly + 15}, "addOnPrices": {},
                   "seasonalPrices": {}, "seasonStart": "2027-04-15", "seasonEnd": "2027-10-31",
                   "selection": {"frequency": None, "addOns": [], "interested": []}}} | extra


def pdf_text(data):
    """the words in one of our PDFs (fpdf2: zlib streams, Latin-1 strings)"""
    out = []
    for stream in re.findall(rb"stream\r?\n(.*?)\r?\nendstream", data, re.S):
        try:
            raw = zlib.decompress(stream).decode("latin-1")
        except zlib.error:
            continue
        out += [re.sub(r"\\(.)", r"\1", s) for s in re.findall(r"\(((?:\\.|[^\\)])*)\) ?Tj", raw)]
    return " ".join(out)


def fresh():
    for c in ("estimates", "estimate_links", "estimate_approvals", "notifications"):
        store[c].clear()
    emails.clear()
    mow("a", "EST-0001", "1 Maple St", 45.0)
    mow("b", "EST-0002", "2 Oak St", 60.0)
    mow("c", "EST-0003", "3 Elm St", 50.0)


def token_of(eid):
    return store["estimate_links"][eid]["url"].rsplit("/", 1)[-1]


def sign(token, answers, **k):
    return quotes.approve(token, typed_name="Lana Lord", signature_png=SIG, agreed_to_policy=k.pop("agree", True),
                          quotes=answers, **k)


# ---------- one link ----------
fresh()
mow("other", "EST-0009", "9 Far St", 40.0, client="c2")  # same groupId, someone else's: never on this link
status = quotes.owner_status("a")
check("dialog counts the properties", status["numbers"] == ["EST-0001", "EST-0002", "EST-0003"]
      and "3 properties" in status["message"], status)
quotes.send_link("b", "email", "")
links = store["estimate_links"]
check("one URL for the group, only this client's", len({links[e]["url"] for e in "abc"}) == 1 and "other" not in links)
check("sent once, stamped on all", len(emails) == 1 and all(links[e]["sentVia"] == "email" for e in "abc"), emails)
token = token_of("a")
quotes.send_link("c", "email", "")
check("sending again keeps the link", token_of("b") == token)

view = quotes.public_view(token)
check("page shows each property", view["group"] and [q["property"] for q in view["quotes"]] ==
      ["1 Maple St", "2 Oak St", "3 Elm St"] and view["state"] == "active", view)
check("policy once", len(view["policies"]) == 1 and "content" not in view["quotes"][0]["policy"])
check("opened: one notification", sum(n["type"] == "quoteViewed" for n in store["notifications"].values()) == 1
      and links["c"]["views"] == 1)

# ---------- approving ----------
weekly = {"frequency": "weekly"}
check("nothing ticked is refused", "at least one" in (refused(sign, token, []) or ""))
err = refused(sign, token, [{"id": "a", "picks": weekly}, {"id": "b", "picks": {}}])
check("a property with nothing picked is refused, by address", err and err.startswith("2 Oak St"), err)
check("...and nothing was approved", all(store["estimates"][e]["status"] == "pending" for e in "abc"))
check("policy required", refused(sign, token, [{"id": "a", "picks": weekly}], agree=False))
check("another client's estimate is refused", refused(sign, token, [{"id": "other", "picks": weekly}]))
check("wrong shown total is refused", refused(sign, token, [{"id": "a", "picks": weekly, "shown_total": 44}]))

emails.clear()
res = api.post(f"/api/v1/quote/{token}/approve", json={
    "typed_name": "Lana Lord", "signature_png": SIG, "agreed_to_policy": True,
    "quotes": [{"id": "a", "picks": weekly, "shown_total": 45}, {"id": "b", "picks": {"frequency": "biweekly"}, "shown_total": 75}]})
est = store["estimates"]
check("two approved, one left open", res.status_code == 200 and res.json()["total"] == 120 and
      [est[e]["status"] for e in "abc"] == ["approved", "approved", "pending"], res.text)
check("own picks and totals", est["a"]["total"] == 45 and est["b"]["mowing"]["selection"]["frequency"] == "biweekly")
check("a signed record each", set(store["estimate_approvals"]) == {"a", "b"}
      and store["estimate_approvals"]["a"]["approvedWith"] == ["b"])
check("one email, one PDF with both", len(emails) == 1 and [a["filename"] for a in emails[0][3]] ==
      ["EST-0001-to-EST-0002-approved.pdf"], [e[:3] for e in emails])
check("a schedule notification each", sorted(n["relatedId"] for n in store["notifications"].values()
                                             if n["type"] == "quoteApproved") == ["a", "b"])
view = quotes.public_view(token)
check("page: two approved, one to go", [q["state"] for q in view["quotes"]] == ["approved", "approved", "active"])
check("signed copies by property", api.get(f"/api/v1/quote/{token}/pdf?quote=b").content[:4] == b"%PDF"
      and api.get(f"/api/v1/quote/{token}/pdf?quote=c").status_code == 404)
signed_sample = api.get(f"/api/v1/quote/{token}/pdf").content
words = pdf_text(signed_sample)
check("the signed copy covers both properties", all(w in words for w in (
    "2 properties", "1 Maple St", "2 Oak St", "EST-0001", "EST-0002", "Weekly mowing", "$45.00 / mow",
    "Per mow, all properties: $120.00")) and "3 Elm St" not in words, words)
check("card price once per total, not on every line", words.count("Regular price by card") == 3 and
      "Regular price by card: $124.35 per mow." in words and "Regular $" not in words, words)
check("...each signed, policy once", words.count("IP address") == 2 and words.count("Client Approval") == 2
      and words.count("Rules.") == 1, words)
check("can't approve twice", "already" in (refused(sign, token, [{"id": "a", "picks": weekly}]) or ""))

new = quotes.create_link("c")
check("a new link leaves approved ones on theirs", token_of("a") == token and token_of("c") != token)
check("old link still has the signed copies", quotes.public_view(token)["quotes"][0]["state"] == "approved")
check("the last one is a normal single page", "group" not in quotes.public_view(token_of("c")))

# ---------- edits, changes, off ----------
fresh()
quotes.create_link("a")
token = token_of("a")
est["b"]["mowing"]["frequencyPrices"]["weekly"] = 70.0
view = quotes.public_view(token)
check("editing one outdates only it", [q["state"] for q in view["quotes"]] == ["active", "outdated", "active"])
check("all or nothing when one changed", refused(sign, token, [{"id": "a", "picks": weekly}, {"id": "b", "picks": weekly}])
      and est["a"]["status"] == "pending")
quotes.send_link("a", "email", "")
check("sending again covers the edited one", token_of("a") == token_of("b") != token
      and all(q["state"] == "active" for q in quotes.public_view(token_of("a"))["quotes"]))
token = token_of("a")
quotes.request_changes(token, "Cheaper please", quote_id="b")
check("changes for one property", [est[e]["status"] for e in "abc"] == ["pending", "changes_requested", "pending"])
quotes.request_changes(token, "All cheaper")
check("changes for all", all(est[e]["status"] == "changes_requested" for e in "abc"))
quotes.revoke("c")
check("turning it off kills the whole link", quotes.public_view(token)["state"] == "invalid")

# ---------- cleanups, and a plain single quote ----------
fresh()
for eid, price in (("a", 400.0), ("b", 650.0)):
    est[eid] |= {"type": "fall_cleanup", "mowing": None, "discount": {"type": "percent", "value": 10}, "fallCleanup": {
        "packagePrices": {"essential": price}, "disposalPrices": {"woods_curb": 0.0}, "extraPrices": {},
        "selection": {"package": None, "disposal": None, "extras": []}}}
est.pop("c")
quotes.create_link("a")
view = quotes.public_view(token_of("a"))
keys = {g["key"]: g["options"][0]["key"] for g in view["quotes"][0]["groups"] if g.get("required")}
packages = [o["key"] for o in view["quotes"][0]["groups"][0]["options"]]
picks = keys | {"package": "essential" if "essential" in packages else packages[0]}
res = sign(token_of("a"), [{"id": "a", "picks": picks}, {"id": "b", "picks": picks}])
check("cleanups with a discount on each", [est["a"]["status"], est["b"]["status"]] == ["approved"] * 2, res)

fresh()
est["a"]["groupId"] = None
quotes.create_link("a")
res = api.post(f"/api/v1/quote/{token_of('a')}/approve", json={
    "typed_name": "Lana Lord", "signature_png": SIG, "agreed_to_policy": True, "picks": weekly, "shown_total": 45})
view = quotes.public_view(token_of("a"))
check("an ordinary quote works as before", res.status_code == 200 and view["state"] == "approved"
      and "group" not in view and est["b"]["status"] == "pending", res.text)

# ---------- payment hold: per property ----------
fresh()
for i, (eid, number) in enumerate((("a", "INV-1"), ("b", "INV-2"), ("c", "INV-3"))):
    store["invoices"][number] = {"id": number, "invoiceNumber": number, "clientId": "c1", "origin": "mowing",
                                 "status": "sent", "total": 45.0, "sourceEstimateId": eid}
    store["scheduled_work"][f"j{i}"] = {"id": f"j{i}", "clientId": "c1", "jobType": "mowing", "status": "scheduled",
                                        "estimateId": eid, "scheduledDate": _now() + timedelta(days=5)}
check("one unpaid mow at each property: no hold", mowing.payment_holds()["held"] == 0)
store["invoices"]["INV-4"] = store["invoices"]["INV-1"] | {"id": "INV-4", "invoiceNumber": "INV-4"}
check("two at one property: every mow waits", mowing.payment_holds()["held"] == 3)
store["invoices"]["INV-4"]["status"] = "paid"
check("paid: released", mowing.payment_holds()["released"] == 3)

# ---- Claude's drafts for several properties ----
from app.services import assistant_estimate_service as drafts  # noqa: E402
from app.services.anchor_data_service import AnchorDataError  # noqa: E402


def draft_refused(*a, **k):
    before = len(store["estimates"])
    try:
        drafts.create_property_estimate_drafts(*a, **k)
    except AnchorDataError as exc:
        return str(exc) if len(store["estimates"]) == before else "WROTE SOMETHING"
    return ""


store["client_signups"]["c9"] = {"id": "c9", "first_name": "Max", "last_name": "Roe", "email": "max@example.com",
                                 "address": "1 A St", "properties": [
                                     {"id": "main", "address": "1 A St"}, {"id": "p2", "address": "2 B St"},
                                     {"id": "p3", "address": "3 C St"}]}
store["owner_settings"]["default"]["next_estimate_number"] = 500
weekly = {"frequency_prices": {"weekly": 50}}
check("standard is sent to the ordinary tool", "create_estimate_draft" in draft_refused(
    "c9", "standard", [{"property_id": "main"}, {"property_id": "p2"}]))
check("unknown property: nothing made", "no property" in draft_refused(
    "c9", "mowing", [{"property_id": "main"}, {"property_id": "zz"}], mowing=weekly))
check("no mowing price: nothing made", "Property p2" in draft_refused(
    "c9", "mowing", [{"property_id": "main", "mowing": weekly}, {"property_id": "p2"}]))
check("same property twice", "used once" in draft_refused(
    "c9", "mowing", [{"property_id": "p2"}, {"property_id": "p2"}], mowing=weekly))
check("numbers aren't used up by refusals", store["owner_settings"]["default"]["next_estimate_number"] == 500)

store["notifications"].clear()
args = dict(mowing=weekly, external_id="season27")
rows = [{"property_id": "main"}, {"property_id": "p2", "mowing": {"frequency_prices": {"weekly": 70}},
                                  "services": [{"name": "Brush", "price": 90}]}]
made = drafts.create_property_estimate_drafts("c9", "mowing", rows, **args)
ests = made["estimates"]
check("one draft per property", [(e["estimateNumber"], e["propertyAddress"], e["status"]) for e in ests] ==
      [("EST-0500", "1 A St", "draft"), ("EST-0501", "2 B St", "draft")], ests)
check("they share a group", ests[0]["groupId"] and ests[0]["groupId"] == ests[1]["groupId"])
check("own prices beat the shared ones", [store["estimates"][e["id"]]["mowing"]["frequencyPrices"]["weekly"]
                                          for e in ests] == [50, 70])
check("one notification", len(store["notifications"]) == 1)
again = drafts.create_property_estimate_drafts("c9", "mowing", rows, **args)
check("a retry makes nothing new", not again["created"] and [e["id"] for e in again["estimates"]] ==
      [e["id"] for e in ests] and len(store["notifications"]) == 1)
try:
    drafts.update_estimate_draft(ests[0]["id"], template="standard", services=[{"name": "x", "price": 1}])
    check("template is fixed in a group", False)
except AnchorDataError as exc:
    check("template is fixed in a group", "together" in str(exc))
changed = drafts.update_estimate_draft(ests[0]["id"], mowing={"frequency_prices": {"weekly": 55}})
check("one can still be edited", changed["groupId"] == ests[0]["groupId"] and changed["propertyAddress"] == "1 A St")
for e in ests:  # what Send all does in the app
    store["estimates"][e["id"]]["status"] = "pending"
view = quotes.public_view(quotes.create_link(ests[0]["id"])["url"].rsplit("/", 1)[-1])
check("the client gets both on one link", view.get("group") and [q["property"] for q in view["quotes"]] ==
      ["1 A St", "2 B St"], view)
fall = drafts.create_property_estimate_drafts("c9", "fall_cleanup", [
    {"property_id": p, "discount": {"type": "percent", "value": 10}} for p in ("main", "p2", "p3")],
    fall_cleanup={"package_prices": {"essential": 300}})["estimates"]
check("fall cleanup at three", len(fall) == 3 and all(e["discount"]["value"] == 10 for e in fall))

# ---- adding and editing an existing client's properties ----
from app.services import anchor_data_service as data  # noqa: E402


def prop_refused(fn, *a, **k):
    try:
        fn(*a, **k)
    except AnchorDataError as exc:
        return str(exc)
    return ""


add, edit = drafts.add_client_property, drafts.update_client_property
store["client_signups"]["old"] = {"id": "old", "first_name": "Pat", "last_name": "Poe", "address": "10 Main St.",
                                  "email": "pat@example.com", "billing_name": "Poe LLC"}
store["notifications"].clear()
emails.clear()
main = {"id": "main", "name": "", "address": "10 Main St.", "tenants": []}
added = add("old", " 22 Side Rd ", "Rental", [{"name": "Tia", "phone": "555-0122"}, {}])
new_id = added["propertyId"]
check("adds a second property", added["created"] and new_id not in ("", "main") and added["property"] == {
    "id": new_id, "name": "Rental", "address": "22 Side Rd",
    "tenants": [{"name": "Tia", "phone": "555-0122", "email": ""}]}, added)
check("an address-only client keeps it as main", added["properties"][0] == main
      and store["client_signups"]["old"]["properties"][0] == main
      and store["client_signups"]["old"]["address"] == "10 Main St.")
check("same shape as get_client", data.get_client("old")["properties"] == added["properties"])
check("the rest of the client is untouched", store["client_signups"]["old"]["billing_name"] == "Poe LLC")
two = drafts.create_property_estimate_drafts("old", "mowing", [{"property_id": "main"}, {"property_id": new_id}],
                                             mowing=weekly)["estimates"]
check("then a two-property mowing draft", [e["propertyAddress"] for e in two] == ["10 Main St.", "22 Side Rd"], two)

for typed, pid in (("22 SIDE  rd.", new_id), ("10 main st", "main")):
    dup = add("old", typed)
    check(f"duplicate {typed!r}: nothing made", not dup["created"] and dup["propertyId"] == pid
          and len(store["client_signups"]["old"]["properties"]) == 2, dup)
forced = add("old", "22 side rd", force=True)
check("force adds it anyway", forced["created"] and len(forced["properties"]) == 3
      and len({p["id"] for p in forced["properties"]}) == 3)
renamed = edit("old", forced["propertyId"], address="22 Side Rd", name="Unit B")
check("a forced twin can still be edited", renamed["property"]["name"] == "Unit B")

lines = drafts.create_estimate_draft("old", services=[{"name": "Mulch", "price": 5, "property_id": "main"},
                                                      {"name": "Mulch", "price": 6, "property_id": new_id}])["estimate"]
sent = drafts.create_estimate_draft("old", services=[{"name": "Edging", "price": 5}], property_id=new_id)["estimate"]
store["estimates"][sent["id"]]["status"] = "pending"
approved = drafts.create_estimate_draft("old", services=[{"name": "Beds", "price": 5}], property_id=new_id)["estimate"]
store["estimates"][approved["id"]]["status"] = "approved"
store["invoices"]["INV-P"] = {"id": "INV-P", "clientId": "old", "status": "sent", "propertyId": new_id,
                              "propertyAddress": "22 Side Rd", "services": []}
for jid, status, extra in (("up", "scheduled", {}), ("done", "completed", {}), ("off", "scheduled", {"archived": True}),
                           ("else", "scheduled", {"propertyId": "main", "address": "10 Main St."})):
    store["scheduled_work"][jid] = {"id": jid, "clientId": "old", "status": status, "propertyId": new_id,
                                    "address": "22 Side Rd", "tenants": []} | extra
frozen = {k: dict(store["estimates"][k]) for k in (sent["id"], approved["id"])}
moved = edit("old", new_id, address="24 Side Rd")
check("a new address keeps the id, name and tenants", moved["property"] == added["property"] | {"address": "24 Side Rd"}
      and moved["properties"][0] == main, moved)
check("unsent drafts follow", store["estimates"][two[1]["id"]]["propertyAddress"] == "24 Side Rd"
      and [s["propertyAddress"] for s in store["estimates"][lines["id"]]["services"]] == ["10 Main St.", "24 Side Rd"]
      and store["estimates"][two[0]["id"]]["propertyAddress"] == "10 Main St."
      and moved["draftsUpdated"] == sorted([two[1]["estimateNumber"], lines["estimateNumber"]]), moved)
check("sent and approved estimates don't", all(store["estimates"][k] == v for k, v in frozen.items()))
check("invoices don't", store["invoices"]["INV-P"]["propertyAddress"] == "22 Side Rd")
check("upcoming jobs do, others don't", moved["upcomingJobsUpdated"] == 1 and
      [store["scheduled_work"][j]["address"] for j in ("up", "done", "off", "else")] ==
      ["24 Side Rd", "22 Side Rd", "22 Side Rd", "10 Main St."]
      and store["scheduled_work"]["up"]["tenants"][0]["name"] == "Tia")
cleared = edit("old", new_id, tenants=[])
check("only the fields passed change", cleared["property"] == {"id": new_id, "name": "Rental", "tenants": [],
                                                                "address": "24 Side Rd"}
      and cleared["draftsUpdated"] == [], cleared)
store["estimates"]["plain"] = {"id": "plain", "clientId": "old", "status": "pending", "services": []}
first = edit("old", "main", address="12 Main St")
check("main moves the client's own address, and says what shows it", store["client_signups"]["old"]["address"] ==
      "12 Main St" and "1 sent" in first.get("note", ""), first)
store["client_signups"]["one"] = {"id": "one", "first_name": "Al", "address": "5 Elm St"}
edit("one", "main", address="6 Elm St")
check("a one-address client still needs no list", store["client_signups"]["one"]["properties"] == []
      and data.get_client("one")["properties"][0]["address"] == "6 Elm St")
store["client_signups"]["none"] = {"id": "none", "first_name": "Bo"}
check("the first property is main", add("none", "7 Oak St")["propertyId"] == "main"
      and store["client_signups"]["none"]["address"] == "7 Oak St")

check("unknown client", all("No client" in prop_refused(f, "nope", *a) for f, a in (
    (add, ("1 X St",)), (edit, ("main", "1 X St")))))
check("unknown property", "no property 'zz'" in prop_refused(edit, "old", "zz", "1 X St"))
check("blank address", all("blank" in prop_refused(f, *a) for f, a in (
    (add, ("old", "  ")), (add, ("old", " .,")), (edit, ("old", new_id, "")))))
check("another property's address", "already has" in prop_refused(edit, "old", new_id, "12 main st"))
check("nothing to change", "Pass" in prop_refused(edit, "old", new_id))
check("bad tenants", "tenants" in prop_refused(add, "old", "9 Z St", "", "Tia"))
store["client_signups"]["one"]["archived"] = True
check("archived client", "archived" in prop_refused(add, "one", "9 Z St"))
check("nothing was sent to the client", emails == [])

# ---------- one schedule message for contracts scheduled together ----------
fresh()
store["scheduled_work"].clear()  # left over from the payment hold checks
for eid, freq in (("a", "weekly"), ("b", "biweekly")):
    store["estimates"][eid]["status"] = "approved"
    store["estimates"][eid]["mowing"]["selection"]["frequency"] = freq
    for n, day in enumerate((19, 26)):
        store["scheduled_work"][f"{eid}{n}"] = {"id": f"{eid}{n}", "estimateId": eid, "status": "scheduled",
                                                "scheduledDate": datetime(2027, 4, day, 13, tzinfo=timezone.utc)}
said = []
mowing._send = lambda est, text, subject, **k: said.append(text) or "email"
mowing.send_schedule_notice("a", ["b"])
check("one message names both properties", len(said) == 1 and all(w in said[0] for w in (
    "2 properties", "1 Maple St: first mow Monday, April 19, then every week", "2 Oak St", "every other week",
    "$75.00")), said)
check("both marked as told", all(store["estimates"][e].get("mowingScheduleSentVia") == "email" for e in "ab"))
mow("z", "EST-0008", "9 Far St", 40.0, client="c2")
try:
    mowing.send_schedule_notice("a", ["z"])
    check("another client's contract is refused", False)
except mowing.MowingError:
    check("another client's contract is refused", len(said) == 1)
mowing.send_schedule_notice("a")
check("one property reads as before", "at 1 Maple St" in said[1] and "properties" not in said[1], said[1])

if len(sys.argv) > 1:
    Path(sys.argv[1]).write_bytes(signed_sample)
print(f"\n{failures} failed" if failures else "\nall passed")
sys.exit(1 if failures else 0)
