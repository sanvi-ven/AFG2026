"""What the Claude connector can read, and what it must never return.

Run: backend/.venv/bin/python backend/tests/test_assistant_reads.py
"""

import asyncio
import json
import os
import sys
from datetime import timedelta
from pathlib import Path

os.environ.update(USE_MOCK_FIRESTORE="true", STRIPE_SECRET_KEY="", RESEND_API_KEY="", QUO_API_KEY="")
os.environ.pop("GOOGLE_SERVICE_ACCOUNT_JSON_BASE64", None)
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from app.assistant import mcp_server  # noqa: E402
from app.repositories.firestore_repository import FirestoreRepository  # noqa: E402
from app.services import anchor_data_service as data  # noqa: E402
from app.services import assistant_ops_service as ops  # noqa: E402
from app.services import assistant_read_service as reads  # noqa: E402

store = FirestoreRepository._memory_store
now = data._now()
failures = 0


def check(name, ok, detail=""):
    global failures
    failures += 0 if ok else 1
    print(("PASS " if ok else "FAIL ") + name, "" if ok else detail)


SECRET = "SECRET-DO-NOT-RETURN"
line = {"name": "Mulch", "description": "3 yards of dark brown mulch", "price": 180.0, "quantity": 3, "unit": "yard",
        "unitPrice": 60.0}
store.clear()
for name, rows in {
    "client_signups": [{"id": "c1", "first_name": "Lana", "last_name": "Lord", "claim_code": SECRET}],
    "employee_signups": [{"id": "w1", "first_name": "Sam", "dateOfBirth": SECRET, "address": SECRET,
                          "foodAllergies": SECRET, "guardianPhone": SECRET}],
    "estimates": [{"id": "e1", "estimateNumber": "EST-0001", "clientId": "c1", "status": "approved", "total": 5,
                   "services": [line], "createdAt": now, "notes": "Gate code on file",
                   "clientApproval": {"name": "Lana Lord", "at": now, "signed": True, "ip": SECRET,
                                      "signature": SECRET}}],
    "invoices": [{"id": "i1", "invoiceNumber": "INV-0001", "clientId": "c1", "status": "paid", "total": 180.0,
                  "services": [line], "notes": "Thanks", "createdAt": now, "paymentMethod": "card", "paidAt": now,
                  "amountPaid": 186.53, "onlinePayment": {"status": "paid", "paymentIntentId": SECRET}}],
    "invoice_payments": [{"id": SECRET, "invoiceId": "i1", "clientId": "c1", "status": "succeeded", "amount": 186.53}],
    "invoice_links": [{"id": "i1", "url": SECRET}], "estimate_links": [{"id": "e1", "url": SECRET}],
    "client_autopay": [{"id": "c1", "status": "on", "label": "Visa ending 4242", "customerId": SECRET,
                        "paymentMethodId": SECRET}],
    "scheduled_work": [{"id": "j1", "estimateId": "e1", "clientId": "c1", "invoiceId": "i1", "services": [line],
                        "scheduledDate": now, "status": "invoiced"}],
    "expenses": [{"id": "x1", "amount": 40.5, "category": "fuel", "description": "Gas", "date": now},
                 {"id": "x2", "amount": 9, "category": "fuel", "date": now - timedelta(days=90)}],
    "client_messages": [{"id": "m1", "targetClientId": "c1", "title": "Hi", "body": "See you Friday",
                         "senderRole": "owner", "createdAt": now}],
    "comms_log": [{"id": "l1", "clientId": "c1", "direction": "inbound", "channel": "text", "body": "Thanks!", "at": now}],
    "notifications": [{"id": "n1", "recipientRole": "owner", "title": "New lead", "isRead": False, "createdAt": now},
                      {"id": "n2", "recipientRole": "client", "title": "Not the owner's", "createdAt": now}],
    "lead_autoreply_log": [{"id": "a1", "requestId": "r1", "action": "flag", "outcome": "flagged", "at": now}],
    "owner_settings": [{"id": "default", "company_name": "RP Landscaping", "cash_discount_percent": 3.5}],
    "assistant_config": [{"id": "lead_replies", "instructions": "Be brief"}],
    "legal_documents": [{"id": "mowing_policy", "title": "Lawn Mowing Policy", "content": "Skips: 3 a season"}],
    "parts_to_buy": [{"id": "p1", "name": "Oil filter", "quantity": 2, "equipmentIds": ["q1"]}],
    "equipment": [{"id": "q1", "name": "Hustler"}],
    "meter_readings": [{"id": "r1", "equipmentId": "q1", "unitNumber": 1, "hours": 120, "at": now}],
}.items():
    store[name] = {r["id"]: r for r in rows}

results = {
    "get_invoice": reads.get_invoice("i1"), "list_invoices": data.list_invoices(), "get_client": data.get_client("c1"),
    "get_estimate": data.get_estimate("e1"), "list_estimates": data.list_estimates(), "get_job": data.get_job("j1"),
    "list_expenses": reads.list_expenses(), "messages": reads.list_client_messages(),
    "one client's messages": reads.list_client_messages("c1"), "conversation": reads.get_client_conversation("c1"),
    "notifications": reads.list_notifications(), "settings": reads.get_business_settings(),
    "legal": [reads.list_legal_documents(), reads.get_legal_document("mowing_policy")],
    "auto replies": reads.list_auto_replies(), "parts": reads.list_parts_to_buy(), "readings": reads.list_meter_readings("q1"), "employees": ops.list_employees(),
}
for name in ("get_invoice", "get_estimate", "get_job"):
    got = results[name]["services"][0]
    check(f"{name} has the description and quantity", got["description"] == line["description"]
          and got["quantity"] == 3 and got["unitPrice"] == 60.0, got)
check("lists have descriptions too", results["list_invoices"][0]["services"][0]["description"] == line["description"])
inv = results["get_invoice"]
check("invoice: notes, payment, jobs", inv["notes"] == "Thanks" and inv["amountPaid"] == 186.53
      and inv["jobs"][0]["id"] == "j1" and inv["onlinePayments"][0]["amount"] == 186.53, inv)
check("estimate total is worked out, not the stale stored one", results["get_estimate"]["total"] == 180.0)
check("who approved it", results["get_estimate"]["approval"]["name"] == "Lana Lord")
check("client autopay", results["get_client"]["autopay"]["paymentMethod"] == "Visa ending 4242")
check("expenses default to 30 days", results["list_expenses"]["total"] == 40.5, results["list_expenses"])
check("messages both ways", results["messages"] == results["one client's messages"]
      and results["conversation"]["messages"][0]["from"] == "client")
check("only the owner's notifications", [n["id"] for n in results["notifications"]] == ["n1"])
check("unread notifications", [n["id"] for n in reads.list_notifications(unread_only=True)] == ["n1"])
check("settings", results["settings"]["cashDiscountPercent"] == 3.5
      and results["settings"]["autoReplyInstructions"] == "Be brief")
check("auto-reply decisions", results["auto replies"][0]["action"] == "flag")
check("policy text", "3 a season" in results["legal"][1]["content"])
check("parts and readings", results["parts"][0]["for"] == ["Hustler"] and results["readings"][0]["hours"] == 120)
for name, value in results.items():
    check(f"nothing private in {name}", SECRET not in json.dumps(value, default=str), value)
tools = {t.name for t in asyncio.run(mcp_server.mcp.list_tools())}
check("the tools are registered", {"get_invoice", "list_expenses", "list_client_messages", "get_client_conversation",
                                   "list_notifications", "get_business_settings", "list_legal_documents",
                                   "get_legal_document", "list_parts_to_buy", "list_meter_readings"} <= tools, tools)
print("all passed" if not failures else f"{failures} failed")
sys.exit(1 if failures else 0)
