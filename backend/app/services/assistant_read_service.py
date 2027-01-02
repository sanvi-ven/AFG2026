"""Read-only tools for the rest of Anchor: one invoice in full, expenses,
messages with clients, notifications, settings, legal documents, parts to buy
and hour readings.

Same rule as anchor_data_service: every function returns a whitelisted dict,
never a raw document. Left out on purpose, everywhere: sign-in and connection
tokens, invite and claim codes, quote and pay links (anyone holding a quote
link can approve it), drawn signatures, IP addresses, Stripe ids, and
employees' birth dates, allergies, home addresses and guardian contacts.
"""

from __future__ import annotations

from datetime import datetime, time, timedelta
from typing import Any, Optional

from app.services import anchor_data_service as data
from app.services import estimate_templates as templates
from app.services.anchor_data_service import (
    BUSINESS_TZ, AnchorDataError, _all, _clip, _get, _in_range, _iso, _newest_first, _str, _where, parse_day)


def _limit(value: int, most: int = 200) -> int:
    return max(1, min(value, most))


def _latest(collection: str, limit: int, field: str = "createdAt") -> list[dict]:
    """the newest `limit` rows, without reading the whole collection"""
    from google.cloud import firestore

    repo = data.FirestoreRepository(collection)
    if repo.db is None:
        return _newest_first(_all(collection), field)[:limit]
    query = repo.db.collection(collection).order_by(field, direction=firestore.Query.DESCENDING).limit(limit)
    return [doc.to_dict() | {"id": doc.id} for doc in query.stream()]


# ---------- invoices and payments ----------

def _payment_out(doc: dict) -> dict:
    return {"invoiceNumber": _str(doc.get("invoiceNumber")), "status": _str(doc.get("status")),
            "method": _str(doc.get("method")) or None, "amount": doc.get("amount"),
            "autopay": bool(doc.get("auto")), "reason": _str(doc.get("reason")) or None,
            "refunded": doc.get("refunded"), "disputed": bool(doc.get("disputed")),
            "updatedAt": _iso(doc.get("updatedAt"))}


def get_invoice(invoice_id: str) -> dict:
    doc = _get("invoices", invoice_id)
    if doc is None:
        raise AnchorDataError(f"No invoice with id {invoice_id!r}.")
    invoice_id = invoice_id.strip()
    client = _get("client_signups", _str(doc.get("clientId"))) or {}
    names = {_str(doc.get("clientId")): data._client_name(client)} if client else {}
    out = data._invoice_out(doc | {"id": invoice_id}, names)
    out["jobs"] = [{"id": _str(j.get("id")), "scheduledDate": _iso(j.get("scheduledDate")),
                    "status": _str(j.get("status")), "address": _str(j.get("address"))}
                   for j in _newest_first(_where("scheduled_work", "invoiceId", invoice_id), "scheduledDate")]
    out["onlinePayments"] = [_payment_out(p) for p in
                             _newest_first(_where("invoice_payments", "invoiceId", invoice_id), "updatedAt")]
    return out


def client_billing(client_id: str) -> dict:
    """autopay and recent online payments, for get_client"""
    saved = _get("client_autopay", client_id) or {}
    return {
        "autopay": {"status": _str(saved.get("status")) or "off", "paymentMethod": _str(saved.get("label")) or None,
                    "since": _iso(saved.get("onAt"))},
        "onlinePayments": [_payment_out(p) for p in
                           _newest_first(_where("invoice_payments", "clientId", client_id), "updatedAt")[:10]],
    }


# ---------- expenses ----------

def list_expenses(start: Optional[str] = None, end: Optional[str] = None, category: Optional[str] = None) -> dict:
    last = parse_day(end)
    first = parse_day(start) if start else last - timedelta(days=30)
    if last < first:
        raise AnchorDataError("end must be on or after start.")
    if (last - first).days > 366:
        raise AnchorDataError("Ask for at most a year of expenses at a time.")
    lo = datetime.combine(first, time(0), tzinfo=BUSINESS_TZ)
    hi = datetime.combine(last + timedelta(days=1), time(0), tzinfo=BUSINESS_TZ)
    rows = _newest_first(_in_range("expenses", "date", lo, hi), "date")
    if category:
        rows = [r for r in rows if _str(r.get("category")).lower() == category.strip().lower()]
    totals: dict[str, float] = {}
    for r in rows:
        key = _str(r.get("category")) or "other"
        totals[key] = round(totals.get(key, 0) + float(r.get("amount") or 0), 2)
    return {"from": first.isoformat(), "to": last.isoformat(), "total": round(sum(totals.values()), 2),
            "byCategory": totals,
            "expenses": [{"id": _str(r.get("id")), "date": _iso(r.get("date")), "category": _str(r.get("category")),
                          "amount": r.get("amount"), "description": _clip(_str(r.get("description")), 1000)}
                         for r in rows]}


# ---------- messages ----------

def list_client_messages(client_id: Optional[str] = None, limit: int = 50) -> list[dict]:
    limit = _limit(limit)
    if client_id:
        rows = _newest_first(_where("client_messages", "targetClientId", client_id.strip()))[:limit]
    else:
        rows = _latest("client_messages", limit)
    names = data._client_names()
    return [{"id": _str(r.get("id")), "clientId": _str(r.get("targetClientId")),
             "clientName": names.get(_str(r.get("targetClientId")), ""), "from": _str(r.get("senderRole")) or "owner",
             "title": _str(r.get("title")), "body": _clip(_str(r.get("body"))),
             "sentToEveryone": bool(r.get("broadcastId")), "read": bool(r.get("read", False)),
             "createdAt": _iso(r.get("createdAt"))} for r in rows]


def get_client_conversation(client_id: str, limit: int = 50) -> dict:
    from app.services.lead_comms_service import entry_out

    client = _get("client_signups", client_id)
    if client is None:
        raise AnchorDataError(f"No client with id {client_id!r}.")
    rows = _newest_first(_where("comms_log", "clientId", client_id.strip()), "at")[:_limit(limit)]
    messages = []
    for row in reversed(rows):  # oldest first, like get_lead_conversation
        entry = entry_out(row)
        messages.append(entry | {"from": "client" if entry["from"] == "lead" else entry["from"]})
    return {"clientId": client_id.strip(), "clientName": data._client_name(client), "messages": messages}


def list_notifications(unread_only: bool = False, limit: int = 50) -> list[dict]:
    """the owner's own; what was sent to clients and crew isn't included"""
    # unread is a small set; for everything, look through the latest few hundred
    rows = _where("notifications", "isRead", False) if unread_only else _latest("notifications", _limit(limit) * 4)
    rows = [r for r in rows if r.get("recipientRole") == "owner"]
    return [{"id": _str(r.get("id")), "type": _str(r.get("type")), "title": _str(r.get("title")),
             "body": _clip(_str(r.get("body"))), "relatedId": _str(r.get("relatedId")) or None,
             "read": bool(r.get("isRead", False)), "createdAt": _iso(r.get("createdAt"))}
            for r in _newest_first(rows)[:_limit(limit)]]


def list_auto_replies(request_id: Optional[str] = None, limit: int = 50) -> list[dict]:
    """what Anchor's automatic lead replies decided, and why"""
    rows = (_where("lead_autoreply_log", "requestId", request_id.strip()) if request_id
            else _latest("lead_autoreply_log", _limit(limit), "at"))
    return [{"requestId": _str(r.get("requestId")), "trigger": _str(r.get("trigger")), "action": _str(r.get("action")),
             "message": _str(r.get("message")), "noteToOwner": _str(r.get("ownerNote")) or None,
             "outcome": _str(r.get("outcome")), "detail": _str(r.get("detail")) or None, "at": _iso(r.get("at")),
             "costUsd": r.get("estimatedCostUsd")}
            for r in _newest_first(rows, "at")[:_limit(limit)]]


# ---------- settings and legal documents ----------

def get_business_settings() -> dict:
    owner = _get("owner_settings", "default") or {}
    replies = _get("assistant_config", "lead_replies") or {}
    return {
        "companyName": _str(owner.get("company_name")), "address": _str(owner.get("address")),
        "phone": _str(owner.get("phone")), "email": _str(owner.get("email")),
        "logoUrl": _str(owner.get("logo_url")) or None,
        "estimateFileName": _str(owner.get("estimate_file_name_template")),
        "invoiceFileName": _str(owner.get("invoice_file_name_template")),
        "nextEstimateNumber": owner.get("next_estimate_number"),
        "cashDiscountPercent": templates.owner_cash_discount(owner),
        "sendsInvoicesAutomatically": owner.get("auto_send_invoices_since") is not None,
        "serviceSeason": {"start": _str(owner.get("service_season_start")) or "03-15",
                          "end": _str(owner.get("service_season_end")) or "12-15"},
        "autoReplyInstructions": _clip(_str(replies.get("instructions")), 8000),
    }


def list_legal_documents() -> list[dict]:
    return sorted(({"id": _str(d.get("id")), "title": _str(d.get("title")), "updatedAt": _iso(d.get("updatedAt"))}
                   for d in _all("legal_documents")), key=lambda d: d["title"])


def get_legal_document(document_id: str) -> dict:
    doc = _get("legal_documents", document_id)
    if doc is None:
        raise AnchorDataError(f"No document {document_id!r}. list_legal_documents has the ids.")
    return {"id": document_id.strip(), "title": _str(doc.get("title")), "updatedAt": _iso(doc.get("updatedAt")),
            "content": _clip(_str(doc.get("content")), 40000)}


# ---------- equipment extras ----------

def list_parts_to_buy() -> list[dict]:
    equipment = {_str(e.get("id")): _str(e.get("name")) for e in _all("equipment")}
    return sorted(({"id": _str(p.get("id")), "name": _str(p.get("name")), "number": _str(p.get("number")) or None,
                    "quantity": p.get("quantity"), "price": p.get("price"), "vendor": _str(p.get("vendor")) or None,
                    "for": [equipment.get(_str(i), _str(i)) for i in p.get("equipmentIds") or []]}
                   for p in _all("parts_to_buy")), key=lambda p: p["name"].lower())


def list_meter_readings(equipment_id: str, unit_number: Optional[int] = None, limit: int = 50) -> list[dict]:
    rows: list[dict[str, Any]] = _where("meter_readings", "equipmentId", equipment_id.strip())
    if unit_number is not None:
        rows = [r for r in rows if r.get("unitNumber") == unit_number]
    return [{"unitNumber": r.get("unitNumber"), "hours": r.get("hours"), "previousHours": r.get("previousHours"),
             "correction": bool(r.get("correction")), "by": _str(r.get("recordedByName")), "at": _iso(r.get("at"))}
            for r in _newest_first(rows, "at")[:_limit(limit)]]
