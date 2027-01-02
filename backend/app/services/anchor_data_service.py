"""Read/write layer behind the assistant MCP connector (app/assistant/).

Everything here goes through the Admin SDK, which bypasses firestore.rules,
so this module IS the access boundary: every function returns a trimmed,
whitelisted dict (never a raw document), and the writes are limited to
things the owner can see and undo in the app. Nothing here contacts a
client (no SMS, no email). Draft estimates and assistant-made clients live
in assistant_estimate_service.py.

Field names mirror the Flutter models in frontend/lib/models/ so documents
written here render normally in the app.
"""

from __future__ import annotations

import re
import uuid
from datetime import date, datetime, time, timedelta, timezone
from typing import Any, Iterable, Optional
from zoneinfo import ZoneInfo

from google.cloud.firestore_v1.base_query import FieldFilter

from app.repositories.firestore_repository import FirestoreRepository
from app.services import estimate_templates as templates

BUSINESS_TZ = ZoneInfo("America/New_York")

# same rule as ReminderCheckService.isInvoiceOverdue (frontend)
INVOICE_OVERDUE_AFTER = timedelta(days=7)
_SENT_INVOICE_STATUSES = {"sent", "approved"}

_MAX_LIST = 100
_MAX_TEXT = 4000

ASSISTANT_AUTHOR_NAME = "Claude (assistant)"
ASSISTANT_REQUEST_SOURCE = "assistant"
ASSISTANT_NOTIFICATION_TYPE = "assistantFlag"
OWNER_RECIPIENT_ID = "owner"

NOTE_ENTITY_COLLECTIONS = {"estimate": "estimates", "scheduledWork": "scheduled_work",
                           "request": "requests", "client": "client_signups"}
REQUEST_STATUSES_SETTABLE = {"new", "declined"}
PREFERRED_CONTACT = {"call", "text", "email"}


class AnchorDataError(ValueError):
    """a caller-facing error (bad id, bad argument) — safe to show the assistant"""


# ---------- small helpers ----------

def _now() -> datetime:
    return datetime.now(timezone.utc)


def _as_datetime(value: Any) -> Optional[datetime]:
    if isinstance(value, datetime):
        return value if value.tzinfo else value.replace(tzinfo=timezone.utc)
    if isinstance(value, str) and value.strip():
        try:
            parsed = datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
        except ValueError:
            return None
        return parsed if parsed.tzinfo else parsed.replace(tzinfo=timezone.utc)
    return None


def _iso(value: Any) -> Optional[str]:
    """timestamps out in the business's local time, so 'today' reads right"""
    parsed = _as_datetime(value)
    return parsed.astimezone(BUSINESS_TZ).isoformat(timespec="minutes") if parsed else None


def _str(value: Any) -> str:
    return value.strip() if isinstance(value, str) else ""


def _clip(text: str, limit: int = _MAX_TEXT) -> str:
    text = text.strip()
    return text if len(text) <= limit else text[: limit - 1] + "…"


def _local_day_bounds(day: date) -> tuple[datetime, datetime]:
    start = datetime.combine(day, time.min, tzinfo=BUSINESS_TZ)
    return start.astimezone(timezone.utc), (start + timedelta(days=1)).astimezone(timezone.utc)


def parse_day(value: Optional[str]) -> date:
    """'YYYY-MM-DD', or today in the business's timezone when omitted"""
    if not value:
        return datetime.now(BUSINESS_TZ).date()
    try:
        return date.fromisoformat(value.strip())
    except ValueError as exc:
        raise AnchorDataError(f"Dates must be YYYY-MM-DD, got {value!r}.") from exc


def _all(collection: str) -> list[dict]:
    return _where(collection)


def _where(collection: str, field: Optional[str] = None, equals: Any = None) -> list[dict]:
    """like FirestoreRepository.list, but every row carries its doc id
    (repo.list() returns bare to_dict(), and not every collection stores
    its own id as a field — client_signups doesn't reliably)"""
    repo = FirestoreRepository(collection)
    if repo.db is None:  # USE_MOCK_FIRESTORE=true
        rows = repo.list()
        return [r for r in rows if field is None or r.get(field) == equals]
    query = repo.db.collection(collection)
    if field is not None:
        query = query.where(filter=FieldFilter(field, "==", equals))
    return [doc.to_dict() | {"id": doc.id} for doc in query.stream()]


def _get(collection: str, doc_id: str) -> Optional[dict]:
    doc_id = _str(doc_id)
    if not doc_id or "/" in doc_id:
        return None
    return FirestoreRepository(collection).get_by_id(doc_id)


def _in_range(collection: str, field: str, start: datetime, end: datetime) -> list[dict]:
    """docs whose `field` timestamp falls in [start, end). A single-field
    range filter, so Firestore serves it without a composite index."""
    repo = FirestoreRepository(collection)
    if repo.db is None:  # USE_MOCK_FIRESTORE=true
        rows = repo.list()
        return [r for r in rows if (dt := _as_datetime(r.get(field))) and start <= dt < end]
    query = (
        repo.db.collection(collection)
        .where(filter=FieldFilter(field, ">=", start))
        .where(filter=FieldFilter(field, "<", end))
    )
    return [doc.to_dict() | {"id": doc.id} for doc in query.stream()]


def _newest_first(rows: Iterable[dict], field: str = "createdAt") -> list[dict]:
    epoch = datetime.min.replace(tzinfo=timezone.utc)
    return sorted(rows, key=lambda r: _as_datetime(r.get(field)) or epoch, reverse=True)


# ---------- name lookups ----------

def _client_name(doc: dict) -> str:
    first = _str(doc.get("first_name") or doc.get("firstName"))
    last = _str(doc.get("last_name") or doc.get("lastName"))
    combined = f"{first} {last}".strip()
    return combined or _str(doc.get("name")) or _str(doc.get("email")) or "(unnamed client)"


def _client_address(doc: dict) -> str:
    address = doc.get("address")
    if isinstance(address, str):
        return address.strip()
    if isinstance(address, dict):  # legacy shape
        parts = [_str(address.get(k)) for k in ("street", "city", "state", "zip_code", "country")]
        return ", ".join(p for p in parts if p)
    return ""


def client_properties(doc: dict) -> list[dict]:
    """every place we work on for a client (ClientProfile.allProperties): the
    stored list, the first always at the client's `address`; just that
    address for a client with no list"""
    address = _client_address(doc)
    rows = [r for r in (doc.get("properties") or []) if isinstance(r, dict)]
    if not rows:
        return [{"id": "main", "name": "", "address": address, "tenants": []}] if address else []
    return [{
        "id": _str(r.get("id")), "name": _str(r.get("name")),
        "address": (address if i == 0 and address else _str(r.get("address"))),
        "tenants": [{"name": _str(t.get("name")), "phone": _str(t.get("phone")), "email": _str(t.get("email"))}
                    for t in (r.get("tenants") or []) if isinstance(t, dict)],
    } for i, r in enumerate(rows)]


def _client_names() -> dict[str, str]:
    return {_str(c.get("id")): _client_name(c) for c in _all("client_signups")}


def _team_names() -> dict[str, str]:
    return {_str(t.get("id")): _str(t.get("name")) for t in _all("teams")}


# ---------- shapers (whitelists — add a field here deliberately, never pass a raw doc) ----------

def _services(doc: dict) -> list[dict]:
    rows = doc.get("services") or []
    return [
        {"name": _str(s.get("name")), "description": _str(s.get("description")), "price": s.get("price")}
        | {k: s.get(k) for k in ("quantity", "unit", "unitPrice") if s.get(k) not in (None, "")}
        | ({"propertyId": _str(s.get("propertyId")), "propertyAddress": _str(s.get("propertyAddress"))}
           if s.get("propertyId") else {})
        for s in rows
        if isinstance(s, dict)
    ]


def _client_out(doc: dict) -> dict:
    return {
        "id": _str(doc.get("id")),
        "name": _client_name(doc),
        "email": _str(doc.get("email")).lower(),
        "phone": _str(doc.get("phone_number") or doc.get("phone")),
        "address": _client_address(doc),
        # who's billed when it isn't the client's own name / property
        "billingName": _str(doc.get("billing_name")) or None,
        "billingAddress": _str(doc.get("billing_address")) or None,
        "properties": client_properties(doc),
        "smsOptIn": bool(doc.get("sms_opt_in", doc.get("smsOptIn", False))),
        "hasLogin": bool(_str(doc.get("uid"))),
        "mowingBilling": _str(doc.get("mowing_billing")) or "per_mow",
        "autoSendInvoices": doc.get("auto_send_invoices") is not False,
        "createdAt": _iso(doc.get("createdAt") or doc.get("created_at")),
        "archived": bool(doc.get("archived", False)),
    }


def _job_out(doc: dict, names: dict[str, str], teams: dict[str, str]) -> dict:
    client_id = _str(doc.get("clientId"))
    team_id = _str(doc.get("teamId"))
    return {
        "id": _str(doc.get("id")),
        "estimateId": _str(doc.get("estimateId")) or None,
        "estimateNumber": _str(doc.get("estimateNumber")),
        "clientId": client_id,
        "clientName": names.get(client_id, client_id),
        "jobType": _str(doc.get("jobType")) or None,
        "skipReason": _str(doc.get("skipReason")) or None,
        "paymentHold": bool(doc.get("paymentHold", False)),
        "scheduledDate": _iso(doc.get("scheduledDate")),
        "status": _str(doc.get("status")) or "scheduled",
        "address": _str(doc.get("address")),
        "propertyId": _str(doc.get("propertyId")) or None,
        "tenants": [{"name": _str(t.get("name")), "phone": _str(t.get("phone"))}
                    for t in (doc.get("tenants") or []) if isinstance(t, dict)],
        "phone": _str(doc.get("phoneNumber")),
        "services": _services(doc),
        "total": doc.get("total", 0),
        "team": teams.get(team_id, team_id) if team_id else None,
        "assignedEmployeeCount": len(doc.get("employeeIds") or []),
        "invoiceId": doc.get("invoiceId"),
        "routeOrder": doc.get("routeOrder"),
        "archived": bool(doc.get("archived", False)),
    }


def _estimate_total(doc: dict) -> Any:
    """derived like the app's Estimate.total: the stored one goes stale when
    a client picks their options"""
    try:
        return templates.estimate_total(doc)
    except (templates.TemplateError, TypeError, ValueError, KeyError):
        return doc.get("total", 0)


def _approval_out(doc: dict) -> Optional[dict]:
    """who approved it and how (never the signature itself)"""
    client = doc.get("clientApproval")
    if isinstance(client, dict):
        return {"by": "client", "name": _str(client.get("name")), "at": _iso(client.get("at")),
                "signed": bool(client.get("signed")), "agreedToPolicy": bool(client.get("agreedToPolicy"))}
    if doc.get("approvedByOwner"):
        return {"by": "owner", "method": _str(doc.get("ownerApprovalMethod")) or None,
                "note": _str(doc.get("ownerApprovalNote")) or None, "at": _iso(doc.get("ownerApprovedAt"))}
    return None


def _estimate_out(doc: dict, names: dict[str, str]) -> dict:
    client_id = _str(doc.get("clientId"))
    return {
        "id": _str(doc.get("id")),
        "estimateNumber": _str(doc.get("estimateNumber")),
        "clientId": client_id,
        "clientName": names.get(client_id, client_id),
        "type": _str(doc.get("type")) or "standard",
        "status": _str(doc.get("status")) or "pending",
        "total": _estimate_total(doc),
        "services": _services(doc),
        # one property for the whole estimate; null when each line has its own
        "propertyId": _str(doc.get("propertyId")) or None,
        "propertyAddress": _str(doc.get("propertyAddress")) or None,
        # estimates quoted together (one per property, one link) share this
        "groupId": _str(doc.get("groupId")) or None,
        "changeRequestMessage": _str(doc.get("changeRequestMessage")) or None,
        "isScheduled": bool(doc.get("isScheduled", False)),
        "convertedToInvoice": bool(doc.get("convertedToInvoice", False)),
        "discount": doc.get("discount") if isinstance(doc.get("discount"), dict) else None,
        "cashDiscountPercent": doc.get("cashDiscountPercent"),
        "approval": _approval_out(doc),
        "sentAt": _iso(doc.get("sentAt")),
        "revisionNumber": doc.get("revisionNumber"),
        "secondVisitInvoiceId": doc.get("secondVisitInvoiceId"),
        "createdBy": _str(doc.get("createdBy")) or None,
        # 'direct_invoice': an invoice made without a client-approved estimate
        # (or, while status is 'draft', an invoice draft); invoiceNumber is
        # the number it has or will have
        "origin": _str(doc.get("origin")) or None,
        "invoiceNumber": (re.sub(r"^EST", "INV", _str(doc.get("estimateNumber")), flags=re.I)
                          if _str(doc.get("origin")) == "direct_invoice" else None),
        "convertedInvoiceId": doc.get("convertedInvoiceId"),
        "sourceRequestId": doc.get("sourceRequestId"),
        "createdAt": _iso(doc.get("createdAt")),
        "updatedAt": _iso(doc.get("updatedAt")),
        "archived": bool(doc.get("archived", False)),
    }


def _invoice_is_overdue(doc: dict) -> bool:
    if _str(doc.get("status")).lower() not in _SENT_INVOICE_STATUSES:
        return False
    since = _as_datetime(doc.get("lastReminderSentAt")) or _as_datetime(doc.get("createdAt"))
    return since is not None and _now() - since >= INVOICE_OVERDUE_AFTER


def _invoice_out(doc: dict, names: dict[str, str]) -> dict:
    client_id = _str(doc.get("clientId"))
    online = doc.get("onlinePayment") if isinstance(doc.get("onlinePayment"), dict) else None
    return {
        "origin": _str(doc.get("origin")) or None,
        "sourceEstimateId": doc.get("sourceEstimateId"),
        "id": _str(doc.get("id")),
        "invoiceNumber": _str(doc.get("invoiceNumber")),
        "clientId": client_id,
        "clientName": names.get(client_id, client_id),
        "status": _str(doc.get("status")) or "pending",
        "total": doc.get("total", 0),
        "overdue": _invoice_is_overdue(doc),
        "services": _services(doc),
        "notes": _str(doc.get("notes")),
        "terms": _str(doc.get("terms")),
        "propertyId": _str(doc.get("propertyId")) or None,
        "propertyAddress": _str(doc.get("propertyAddress")) or None,
        "cashDiscountPercent": doc.get("cashDiscountPercent"),
        "paymentMethod": _str(doc.get("paymentMethod")) or None,
        "amountPaid": doc.get("amountPaid"),
        "paidAt": _iso(doc.get("paidAt")),
        "onlinePayment": ({"status": _str(online.get("status")), "method": _str(online.get("method")) or None,
                           "amount": online.get("amount"), "reason": _str(online.get("reason")) or None,
                           "refunded": online.get("refunded"), "disputed": bool(online.get("disputed"))}
                          if online else None),
        "autopayStatus": _str(doc.get("autopayStatus")) or None,
        "autopayChargeOn": _iso(doc.get("autopayChargeOn")),
        "lastSentAt": _iso(doc.get("lastSentAt")),
        "lastSentVia": _str(doc.get("lastSentVia")) or None,
        "createdAt": _iso(doc.get("createdAt")),
        "lastReminderSentAt": _iso(doc.get("lastReminderSentAt")),
        "archived": bool(doc.get("archived", False)),
    }


def _request_out(doc: dict) -> dict:
    return {
        "id": _str(doc.get("id")),
        "name": _str(doc.get("name")),
        "email": _str(doc.get("email")),
        "phone": _str(doc.get("phone")),
        "address": _str(doc.get("address")),
        "description": _str(doc.get("description")),
        "services": [s for s in (doc.get("services") or []) if isinstance(s, str)],
        "source": _str(doc.get("source")) or "app",
        "status": _str(doc.get("status")) or "new",
        "preferredContact": _str(doc.get("preferredContact")) or None,
        "smsOptIn": bool(doc.get("smsOptIn", False)),
        "photoCount": len(doc.get("photoUrls") or []),
        "photoUrls": [_str(u) for u in doc.get("photoUrls") or [] if isinstance(u, str)],
        "contact": {k: (_iso(v) if isinstance(v, datetime) else v)
                    for k, v in (doc.get("contact") or {}).items()} or None,
        "declineReason": _str(doc.get("declineReason")) or None,
        "convertedEstimateId": doc.get("convertedEstimateId"),
        "createdAt": _iso(doc.get("createdAt")),
    }


def _note_out(doc: dict) -> dict:
    return {
        "id": _str(doc.get("id")),
        "text": _str(doc.get("text")),
        "authorName": _str(doc.get("authorName")),
        "createdAt": _iso(doc.get("createdAt")),
    }


def _notes_for(entity_type: str, entity_id: str) -> list[dict]:
    rows = _where("internal_notes", "entityId", entity_id)
    rows = [r for r in rows if _str(r.get("entityType")) == entity_type]
    return [_note_out(r) for r in _newest_first(rows)]


# ---------- reads ----------

def list_requests(status: Optional[str] = None, since: Optional[str] = None, limit: int = 50) -> list[dict]:
    rows = _all("requests")
    if status:
        rows = [r for r in rows if (_str(r.get("status")) or "new") == status.strip()]
    if since:
        start, _ = _local_day_bounds(parse_day(since))
        rows = [r for r in rows if (dt := _as_datetime(r.get("createdAt"))) and dt >= start]
    return [_request_out(r) for r in _newest_first(rows)[: min(limit, _MAX_LIST)]]


def get_request(request_id: str) -> dict:
    doc = _get("requests", request_id)
    if doc is None:
        raise AnchorDataError(f"No request with id {request_id!r}.")
    return _request_out(doc) | {"internalNotes": _notes_for("request", request_id)}


def search_clients(query: str, include_archived: bool = False, limit: int = 25) -> list[dict]:
    needle = query.strip().lower()
    if not needle:
        raise AnchorDataError("Search query is empty.")
    digits = re.sub(r"\D", "", needle)
    matches = []
    for doc in _all("client_signups"):
        client = _client_out(doc)
        if client["archived"] and not include_archived:
            continue
        haystack = " ".join([client["name"], client["email"], client["address"], client["billingName"] or "",
                             client["billingAddress"] or "",
                             *(f"{p['name']} {p['address']}" for p in client["properties"])]).lower()
        phone_digits = re.sub(r"\D", "", client["phone"])
        if needle in haystack or (len(digits) >= 4 and digits in phone_digits):
            matches.append(client)
    matches.sort(key=lambda c: c["name"].lower())
    return matches[: min(limit, _MAX_LIST)]


def get_client(client_id: str) -> dict:
    doc = _get("client_signups", client_id)
    if doc is None:
        raise AnchorDataError(f"No client with id {client_id!r}.")
    client = _client_out(doc | {"id": client_id})
    names = {client_id: client["name"]}
    teams = _team_names()
    repo = lambda c: _where(c, "clientId", client_id)  # noqa: E731
    client["recentJobs"] = [_job_out(j, names, teams) for j in _newest_first(repo("scheduled_work"), "scheduledDate")[:10]]
    client["recentEstimates"] = [_estimate_out(e, names) for e in _newest_first(repo("estimates"))[:10]]
    client["recentInvoices"] = [_invoice_out(i, names) for i in _newest_first(repo("invoices"))[:10]]
    client["internalNotes"] = _notes_for("client", client_id)
    from app.services.assistant_read_service import client_billing

    client.update(client_billing(client_id))
    return client


def list_jobs(start: Optional[str], end: Optional[str], status: Optional[str] = None,
              include_archived: bool = False) -> list[dict]:
    first = parse_day(start)
    last = parse_day(end) if end else first
    if last < first:
        raise AnchorDataError("end must be on or after start.")
    if (last - first).days > 62:
        raise AnchorDataError("Ask for at most about two months of jobs at a time.")
    range_start, _ = _local_day_bounds(first)
    _, range_end = _local_day_bounds(last)
    rows = _in_range("scheduled_work", "scheduledDate", range_start, range_end)
    if not include_archived:
        rows = [r for r in rows if not r.get("archived")]
    if status:
        rows = [r for r in rows if (_str(r.get("status")) or "scheduled") == status.strip()]
    names, teams = _client_names(), _team_names()
    jobs = [_job_out(r, names, teams) for r in rows]
    jobs.sort(key=lambda j: (j["scheduledDate"] or "", j["routeOrder"] if j["routeOrder"] is not None else 9999))
    return jobs


def get_job(job_id: str) -> dict:
    doc = _get("scheduled_work", job_id)
    if doc is None:
        raise AnchorDataError(f"No job with id {job_id!r}.")
    from app.services.assistant_ops_service import job_extras

    job = _job_out(doc | {"id": job_id}, _client_names(), _team_names())
    job.update(job_extras(doc | {"id": job_id}))
    job["internalNotes"] = _notes_for("scheduledWork", job_id)
    return job


def list_estimates(status: Optional[str] = None, include_archived: bool = False, limit: int = 50) -> list[dict]:
    rows = _all("estimates")
    if not include_archived:
        rows = [r for r in rows if not r.get("archived")]
    if status:
        rows = [r for r in rows if (_str(r.get("status")) or "pending") == status.strip()]
    names = _client_names()
    return [_estimate_out(r, names) for r in _newest_first(rows)[: min(limit, _MAX_LIST)]]


def get_estimate(estimate_id: str) -> dict:
    doc = _get("estimates", estimate_id)
    if doc is None:
        raise AnchorDataError(f"No estimate with id {estimate_id!r}.")
    estimate = _estimate_out(doc | {"id": estimate_id}, _client_names())
    estimate["notes"] = _str(doc.get("notes"))
    estimate["terms"] = _str(doc.get("terms"))
    estimate["depositPercent"] = doc.get("depositPercent")
    for field in ("fallCleanup", "springCleanup"):
        cleanup = doc.get(field)
        if isinstance(cleanup, dict):
            estimate[field] = {k: cleanup.get(k) for k in
                               ("packagePrices", "disposalPrices", "extraPrices", "selection")}
    mowing = doc.get("mowing")
    if isinstance(mowing, dict):
        estimate["mowing"] = {k: mowing.get(k) for k in
                              ("frequencyPrices", "addOnPrices", "seasonalPrices", "seasonStart", "seasonEnd",
                               "selection")}
    estimate["internalNotes"] = _notes_for("estimate", estimate_id)
    return estimate


def list_invoices(status: Optional[str] = None, overdue_only: bool = False,
                  include_archived: bool = False, limit: int = 50) -> list[dict]:
    rows = _all("invoices")
    if not include_archived:
        rows = [r for r in rows if not r.get("archived")]
    if status:
        rows = [r for r in rows if (_str(r.get("status")) or "pending") == status.strip()]
    if overdue_only:
        rows = [r for r in rows if _invoice_is_overdue(r)]
    names = _client_names()
    return [_invoice_out(r, names) for r in _newest_first(rows)[: min(limit, _MAX_LIST)]]


def daily_brief(day: Optional[str] = None) -> dict:
    target = parse_day(day)
    names, teams = _client_names(), _team_names()

    start, end = _local_day_bounds(target)
    jobs = [r for r in _in_range("scheduled_work", "scheduledDate", start, end) if not r.get("archived")]
    jobs_out = sorted((_job_out(j, names, teams) for j in jobs),
                      key=lambda j: (j["team"] or "", j["routeOrder"] if j["routeOrder"] is not None else 9999))

    new_requests = [r for r in _all("requests") if (_str(r.get("status")) or "new") == "new"]

    estimates = [e for e in _all("estimates") if not e.get("archived")]
    drafts = [e for e in estimates if _str(e.get("status")) == "draft"]
    changes_requested = [e for e in estimates if _str(e.get("status")) == "changes_requested"]
    awaiting_client = [e for e in estimates if (_str(e.get("status")) or "pending") == "pending"]
    approved_unscheduled = [
        e for e in estimates
        if _str(e.get("status")) == "approved" and not e.get("isScheduled") and not e.get("convertedToInvoice")
    ]

    overdue = [i for i in _all("invoices") if not i.get("archived") and _invoice_is_overdue(i)]

    unread = [
        n for n in _where("notifications", "recipientRole", "owner")
        if not n.get("isRead")
    ]

    cap = 25
    try:
        from app.services.lead_comms_service import lead_inbox

        inbox = lead_inbox()
        leads = {k: len(inbox[k]) for k in ("awaitingReply", "followUpsDue", "notYetContacted")}
    except Exception:  # the brief must still work if the lead log can't be read
        leads = None
    return {
        "date": target.isoformat(),
        "leadInbox": leads,
        "timezone": str(BUSINESS_TZ),
        "jobs": jobs_out,
        "newRequests": [_request_out(r) for r in _newest_first(new_requests)[:cap]],
        "newRequestCount": len(new_requests),
        "estimateDraftsToReview": [_estimate_out(e, names) for e in _newest_first(drafts)[:cap]],
        "estimatesWithChangesRequested": [_estimate_out(e, names) for e in _newest_first(changes_requested)[:cap]],
        "estimatesAwaitingClient": [_estimate_out(e, names) for e in _newest_first(awaiting_client)[:cap]],
        "estimatesApprovedNotScheduled": [_estimate_out(e, names) for e in _newest_first(approved_unscheduled)[:cap]],
        "overdueInvoices": [_invoice_out(i, names) for i in _newest_first(overdue)[:cap]],
        "overdueInvoiceTotal": round(sum(float(i.get("total") or 0) for i in overdue), 2),
        "unreadOwnerNotifications": [
            {"title": _str(n.get("title")), "body": _str(n.get("body")), "type": _str(n.get("type")),
             "createdAt": _iso(n.get("createdAt"))}
            for n in _newest_first(unread)[:cap]
        ],
    }


# ---------- writes (visible in the app, reversible, never contact a client) ----------

def add_internal_note(entity_type: str, entity_id: str, text: str) -> dict:
    collection = NOTE_ENTITY_COLLECTIONS.get(entity_type)
    if collection is None:
        raise AnchorDataError("entity_type must be 'estimate', 'scheduledWork', 'request' or 'client'.")
    if _get(collection, entity_id) is None:
        raise AnchorDataError(f"No {entity_type} with id {entity_id!r}.")
    body = _clip(text)
    if not body:
        raise AnchorDataError("Note text is empty.")
    note_id = str(uuid.uuid4())
    # matches InternalNote.toMap(); authorId/authorRole 'owner' because the
    # assistant acts as the owner — the owner can delete it like any note
    record = {
        "id": note_id,
        "entityType": entity_type,
        "entityId": entity_id.strip(),
        "text": body,
        "authorId": "owner",
        "authorName": ASSISTANT_AUTHOR_NAME,
        "authorRole": "owner",
        "createdAt": _now(),
    }
    FirestoreRepository("internal_notes").create_with_id(note_id, record)
    return _note_out(record)


def create_request(name: str, description: str, phone: str = "", email: str = "", address: str = "",
                   services: Optional[list[str]] = None, preferred_contact: Optional[str] = None,
                   external_id: Optional[str] = None, initial_message: str = "",
                   initial_channel: str = "email", initial_subject: str = "",
                   message_id: str = "", received_at: Optional[str] = None) -> dict:
    from app.api.v1.routes.integrations import _create_once  # same atomic create-if-absent

    name, phone, email, address = name.strip(), phone.strip(), email.strip(), address.strip()
    if not name:
        raise AnchorDataError("name is required.")
    if not phone and not email:
        raise AnchorDataError("Give at least a phone number or an email.")
    if preferred_contact and preferred_contact not in PREFERRED_CONTACT:
        raise AnchorDataError("preferred_contact must be 'call', 'text' or 'email'.")

    if external_id:
        safe = re.sub(r"[^A-Za-z0-9_.-]", "_", external_id.strip())[:120]
        if not safe:
            raise AnchorDataError("external_id is empty.")
        doc_id = f"assistant-{safe}"
    else:
        doc_id = f"assistant-{uuid.uuid4()}"

    record = {
        # same shape as the Flutter Request model (models/request.dart)
        "id": doc_id,
        "clientId": None,
        "name": _clip(name, 200),
        "email": _clip(email, 200),
        "phone": _clip(phone, 40),
        "address": _clip(address, 300),
        "description": _clip(description),
        "services": [_clip(s, 80) for s in (services or []) if isinstance(s, str) and s.strip()][:20],
        "photoUrls": [],
        "status": "new",
        "createdAt": _now(),
        "convertedEstimateId": None,
        "declineReason": "",
        # the assistant can't attest to text consent — that only comes from
        # the person themselves (request form / signup checkbox)
        "smsOptIn": False,
        "preferredContact": preferred_contact or ("email" if email and not phone else "call"),
        "source": ASSISTANT_REQUEST_SOURCE,
    }
    if initial_channel not in {"email", "text", "call"}:
        raise AnchorDataError("initial_channel must be 'email', 'text' or 'call'.")
    created = _create_once("requests", doc_id, record)
    if created:
        from app.services import lead_comms_service as comms

        if initial_message.strip():
            at = _as_datetime(received_at) if received_at else None
            comms.log_message(channel=initial_channel, direction="inbound", body=initial_message, request=record,
                              counterpart=email if initial_channel == "email" else phone, sent_by="lead",
                              kind="message", source="email" if initial_channel == "email" else "assistant",
                              external_id=message_id or None, at=at, subject=initial_subject,
                              message_id_header=message_id)
        # owner's new-lead alert; the assistant sends the first reply itself
        comms.intake(doc_id, first_contact=False)
    out = _request_out(record if created else (_get("requests", doc_id) or record))
    return {"created": created, "request": out}


def update_request_status(request_id: str, status: str, reason: str = "") -> dict:
    if status not in REQUEST_STATUSES_SETTABLE:
        raise AnchorDataError("status must be 'new' or 'declined' (converting needs an estimate, done in the app).")
    doc = _get("requests", request_id)
    if doc is None:
        raise AnchorDataError(f"No request with id {request_id!r}.")
    if _str(doc.get("status")) == "converted":
        raise AnchorDataError("That request was already converted to an estimate; change it in the app.")
    # mirrors RequestService.markDeclined's write, minus the decline text
    # message it sends — the assistant never contacts the requester
    FirestoreRepository("requests").update(request_id.strip(), {
        "status": status,
        "declineReason": _clip(reason, 500) if status == "declined" else "",
    })
    return get_request(request_id)


def create_owner_notification(title: str, body: str) -> dict:
    title, body = _clip(title, 120), _clip(body, 1000)
    if not title:
        raise AnchorDataError("title is required.")
    note_id = str(uuid.uuid4())
    record = {
        # AppNotification.toMap() shape; relatedId null so tapping it in the
        # app just marks it read instead of navigating somewhere unrelated
        "id": note_id,
        "recipientRole": "owner",
        "recipientId": OWNER_RECIPIENT_ID,
        "type": ASSISTANT_NOTIFICATION_TYPE,
        "title": title,
        "body": body,
        "relatedId": None,
        "createdAt": _now(),
        "isRead": False,
    }
    FirestoreRepository("notifications").create_with_id(note_id, record)
    return {"id": note_id, "title": title, "body": body}


# ---------- audit ----------

def write_audit(tool: str, args: dict, ok: bool, detail: str = "", via: str = "") -> None:
    """best-effort record of every assistant tool call, owner-readable"""
    def short(value: Any) -> Any:
        if isinstance(value, str):
            return _clip(value, 300)
        if isinstance(value, list):
            return [short(v) for v in value[:20]]
        return value if isinstance(value, (int, float, bool)) or value is None else str(value)[:300]

    entry_id = str(uuid.uuid4())
    FirestoreRepository("assistant_audit_log").create_with_id(entry_id, {
        "id": entry_id,
        "tool": tool,
        "args": {k: short(v) for k, v in args.items()},
        "ok": ok,
        "detail": _clip(detail, 500),
        # the OAuth connection (mcp_oauth_grants id) or "path-key"
        "via": via,
        "createdAt": _now(),
    })
