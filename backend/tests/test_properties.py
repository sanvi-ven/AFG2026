"""Clients with several properties and a separate billing address, against the
in-memory mock Firestore. No network.

Run: backend/.venv/bin/python backend/tests/test_properties.py
"""

import json
import os
import sys
from datetime import datetime, timedelta
from pathlib import Path

os.environ.update(USE_MOCK_FIRESTORE="true", STRIPE_SECRET_KEY="", RESEND_API_KEY="", QUO_API_KEY="",
                  LEAD_BCC_EMAIL="", TWILIO_AUTH_TOKEN="")
os.environ.pop("GOOGLE_SERVICE_ACCOUNT_JSON_BASE64", None)
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from app.repositories.firestore_repository import FirestoreRepository  # noqa: E402
from app.services import anchor_data_service as data  # noqa: E402
from app.services import assistant_estimate_service as drafts  # noqa: E402
from app.services import assistant_ops_service as ops  # noqa: E402
from app.services import estimate_templates as templates  # noqa: E402
from app.services import mowing_service as mowing  # noqa: E402
from app.services import payment_service as pay  # noqa: E402
from app.services import quote_link_service as quotes  # noqa: E402
from app.services.anchor_data_service import BUSINESS_TZ, _now  # noqa: E402

store = FirestoreRepository._memory_store
failures = 0


def check(name, ok, detail=""):
    global failures
    failures += 0 if ok else 1
    print(("PASS " if ok else "FAIL ") + name, "" if ok else detail)


def refused(fn, *a, **k):
    try:
        fn(*a, **k)
    except data.AnchorDataError as exc:
        return str(exc)
    return None


for c in ("client_signups", "estimates", "invoices", "scheduled_work", "notifications", "estimate_links",
          "estimate_approvals", "invoice_links", "legal_documents", "requests", "comms_log", "internal_notes", "teams"):
    store[c] = {}
store["owner_settings"] = {"default": {"company_name": "RP Landscaping", "next_estimate_number": 50}}

# ---------- the shared split ----------
for case in json.loads((Path(__file__).parent / "property_split_cases.json").read_text()):
    lines = [{"name": n, "price": p} | ({"propertyId": pid, "propertyAddress": f"{pid} St"} if pid else {})
             for n, pid, p in case["lines"]]
    got = [[j["id"], [[l["name"], l["price"]] for l in j["lines"]]]
           for j in templates.split_by_property(lines, case["document"], None)]
    check(f"split: {case['name']}", got == case["jobs"], got)

# ---------- a landlord ----------
made = drafts.create_client("Lana", "Lord", "555-0111", "lana@example.com", "", billing_name="Lord LLC",
                            billing_address="9 Office Pl", properties=[
                                {"address": "1 Maple St", "tenants": [{"name": "Tia", "phone": "555-0122"}]},
                                {"address": "2 Oak St", "name": "Duplex"}])["client"]
cid, (maple, oak) = made["id"], [p["id"] for p in made["properties"]]
check("client has both properties and billing", made["address"] == "1 Maple St" and made["billingName"] == "Lord LLC"
      and made["properties"][0]["tenants"][0]["name"] == "Tia", made)
check("search finds a second property", [c["id"] for c in data.search_clients("oak")] == [cid])

err = refused(drafts.create_estimate_draft, cid, services=[{"name": "Mulch", "price": 300}])
check("several properties: must say which", err and "several properties" in err, err)
check("unknown property refused", "no property" in (refused(
    drafts.create_estimate_draft, cid, services=[{"name": "Mulch", "price": 300}], property_id="zzz") or ""))
check("a cleanup can't cover several", "one property" in (refused(
    drafts.create_estimate_draft, cid, "fall_cleanup",
    services=[{"name": "Brush", "price": 5, "property_id": maple}]) or ""))
one = drafts.create_estimate_draft(cid, services=[{"name": "Mulch", "price": 300}], property_id=oak)["estimate"]
check("one property goes on the document", one["propertyAddress"] == "2 Oak St" and
      "propertyId" not in one["services"][0], one)
one = drafts.update_estimate_draft(one["id"], services=[{"name": "Mulch", "price": 310}])
check("editing lines keeps the property", one["propertyId"] == oak and one["services"][0]["price"] == 310, one)

est = drafts.create_estimate_draft(cid, services=[
    {"name": "Mulch", "price": 300, "property_id": maple}, {"name": "Mow", "price": 100, "property_id": oak}],
    discount={"type": "percent", "value": 10})["estimate"]
check("several: each line has its own", est["propertyId"] is None and est["total"] == 360
      and [s["propertyAddress"] for s in est["services"]] == ["1 Maple St", "2 Oak St"], est)

off = drafts.update_estimate_draft(est["id"], notes="Hi")["pricing"]
store["owner_settings"]["default"]["cash_discount_percent"] = 3.5
on = drafts.update_estimate_draft(est["id"], notes="")["pricing"]
store["owner_settings"]["default"].pop("cash_discount_percent")
check("a draft says whether the cash discount is on", "OFF" in off and "3.5%" in on, (off, on))

# quote page and signed PDF
doc = store["estimates"][est["id"]]
doc.update(status="pending", sentAt=_now())
url = quotes.create_link(est["id"])["url"] if hasattr(quotes, "create_link") else None
check("made a quote link", bool(url), [n for n in dir(quotes) if "link" in n])
if url:
    view = quotes.public_view(url.rsplit("/", 1)[-1], preview=True)
    check("quote page names each property", [l.get("property") for l in view["lines"]] == ["1 Maple St", "2 Oak St"]
          and view["client"]["address"] == "", view.get("lines"))
bill = quotes.bill_to_lines(store["client_signups"][cid], "1 Maple St", doc)
check("bill to the landlord", bill == ["Lord LLC", "Attn: Lana Lord", "9 Office Pl", "555-0111", "lana@example.com"], bill)
bill = quotes.bill_to_lines(store["client_signups"][cid], "1 Maple St", store["estimates"][one["id"]])
check("one property is labeled", bill[-1] == "Service address: 2 Oak St", bill)
plain = {"first_name": "Al", "last_name": "B", "address": "5 Elm", "phone_number": "1", "email": "x@no-login.internal"}
check("ordinary client unchanged", quotes.bill_to_lines(plain, "5 Elm", {"services": []}) == ["Al B", "5 Elm", "1"])
pdf = quotes.build_pdf([(doc | {"status": "approved"}, {"approvedAt": _now(), "signerName": "Lana Lord", "total": 360}, None)])
check("signed PDF builds", pdf[:4] == b"%PDF" and len(pdf) > 1500)
if len(sys.argv) > 1:
    Path(sys.argv[1]).write_bytes(pdf)

# scheduling: a job each
doc["status"] = "approved"
made = ops.create_job("2027-05-03", "09:00", estimate_id=est["id"], external_id="t1")
jobs = [store["scheduled_work"][j["id"]] for j in made["jobs"]]
check("one job per property, adding up to the total", [(j["address"], j["total"]) for j in jobs] ==
      [("1 Maple St", 270.0), ("2 Oak St", 90.0)], [(j["address"], j["total"]) for j in jobs])
check("jobs share a visit; tenants copied", jobs[0]["visitGroupId"] and
      jobs[0]["visitGroupId"] == jobs[1]["visitGroupId"] and jobs[0]["tenants"][0]["phone"] == "555-0122")
check("retry makes nothing new", ops.create_job("2027-05-03", "09:00", estimate_id=est["id"],
                                                external_id="t1")["created"] is False
      and len(store["scheduled_work"]) == 2)
quick = ops.create_job("2027-05-04", "09:00", client_id=cid, services=[{"name": "Trim", "price": 40}], property_id=oak)
check("quick job at a property", quick["jobs"][0]["address"] == "2 Oak St", quick)

# ---------- monthly mowing across contracts ----------
store["client_signups"][cid]["mowing_billing"] = "monthly"
store["scheduled_work"].clear()
for eid, pid, addr, price, once in (("m1", maple, "1 Maple St", 45.0, []),
                                    ("m2", oak, "2 Oak St", 60.0, [{"name": "Brush", "price": 80.0}])):
    store["estimates"][eid] = {
        "id": eid, "estimateNumber": f"EST-9{eid[1]}", "clientId": cid, "type": "mowing", "status": "approved",
        "services": once, "propertyId": pid, "propertyAddress": addr, "cashDiscountPercent": 3.5,
        "mowing": {"frequencyPrices": {"weekly": price}, "addOnPrices": {}, "seasonalPrices": {},
                   "seasonStart": "2027-04-15", "seasonEnd": "2027-10-31",
                   "selection": {"frequency": "weekly", "addOns": [], "interested": []}}}
    for d in (3, 10):
        store["scheduled_work"][f"{eid}-{d}"] = {
            "id": f"{eid}-{d}", "estimateId": eid, "clientId": cid, "status": "completed", "jobType": "mowing",
            "invoiceId": None, "scheduledDate": datetime(2027, 5, d, 9, tzinfo=BUSINESS_TZ), "address": addr,
            "recurringGroupId": eid}
later = datetime(2027, 6, 1, 6, tzinfo=BUSINESS_TZ)
check("month's contracts share one invoice", mowing.bill_due(later) == {"invoiced": 1})
inv = next(iter(store["invoices"].values()))
groups = {g["address"]: round(templates.services_sum(g["lines"]), 2) for g in templates.property_groups(inv["services"])}
check("grouped by property, one-time work included", groups == {"1 Maple St": 90.0, "2 Oak St": 200.0}
      and inv["total"] == 290.0 and inv["propertyId"] is None, (groups, inv["total"]))
check("every mow is billed", all(j["invoiceId"] == inv["id"] for j in store["scheduled_work"].values()))
check("nothing left to bill", mowing.bill_due(later + timedelta(minutes=5)) == {"invoiced": 0})
store["scheduled_work"]["m2-17"] = store["scheduled_work"]["m2-10"] | {
    "id": "m2-17", "status": "completed", "invoiceId": None, "billingClaimedAt": None,
    "scheduledDate": datetime(2027, 6, 7, 9, tzinfo=BUSINESS_TZ)}
mowing.bill_due(datetime(2027, 7, 1, 6, tzinfo=BUSINESS_TZ))
second = [i for i in store["invoices"].values() if i["id"] != inv["id"]][0]
check("one-time work isn't billed twice; one property is on the document", second["total"] == 60.0
      and second["propertyAddress"] == "2 Oak St", second)
store["client_signups"][cid].pop("mowing_billing")
store["scheduled_work"]["m1-6"] = store["scheduled_work"]["m1-10"] | {
    "id": "m1-6", "status": "completed", "invoiceId": None, "billingClaimedAt": None,
    "scheduledDate": datetime(2027, 7, 6, 9, tzinfo=BUSINESS_TZ)}
mowing.bill_due(datetime(2027, 7, 6, 18, tzinfo=BUSINESS_TZ))
third = store["invoices"][store["scheduled_work"]["m1-6"]["invoiceId"]]
check("per-mow billing: one mow, its own property", third["total"] == 45.0 and third["propertyAddress"] == "1 Maple St"
      and len(third["mowingVisitIds"]) == 1, third)

lines = quotes.grouped_lines(inv["services"], lambda i: {"name": i["name"]})
check("pay page lines carry the property", lines[0]["property"] == "1 Maple St" and lines[-1]["property"] == "2 Oak St")

print(f"\n{failures} failed" if failures else "\nall passed")
sys.exit(1 if failures else 0)
