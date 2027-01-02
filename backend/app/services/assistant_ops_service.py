"""Scheduling, staff and operations for the assistant MCP connector.

Same rules as anchor_data_service.py: the Admin SDK bypasses
firestore.rules, so every function here returns a whitelisted dict built by
a shaper, never a raw document.

Scheduling writes (create / reschedule / assign / complete jobs) mirror
ScheduledWorkService and EstimateService in the app, minus the texts: the
app texts the client on reschedule/complete and the crew on assignment, but
nothing here contacts anyone. Callers are told so in each result.

Never shaped out of a document, on purpose: an employee's birth date,
allergies, home address or guardian contact details; a contract's guardian
sign tokens, drawn signatures, or guardian email/phone; password and claim
fields. Everything else about staff and operations is readable.
"""

from __future__ import annotations

import calendar
import re
import uuid
from datetime import date, datetime, time, timedelta
from typing import Any, Optional

from google.cloud.firestore_v1.base_query import FieldFilter

from app.repositories.firestore_repository import FirestoreRepository
from app.services import anchor_data_service as data
from app.services.anchor_data_service import (
    BUSINESS_TZ,
    AnchorDataError,
    _all,
    _as_datetime,
    _clip,
    _get,
    _iso,
    _newest_first,
    _now,
    _str,
    _where,
    parse_day,
)
from app.services import assistant_equipment_service as service_tracking
from app.services import estimate_templates as templates
from app.services.estimate_templates import CLEANUPS, billable_services, services_sum

MAX_OCCURRENCES = 52
REPEAT_DAYS = {"weekly": 7, "biweekly": 14}
NOT_NOTIFIED = ("Nobody was texted. In the app this change texts the client or crew; "
                "tell the owner if they should let them know.")


# ---------- helpers ----------

def _day_range(first: Optional[str], last: Optional[str], max_days: int = 62) -> tuple[str, str]:
    start = parse_day(first)
    end = parse_day(last) if last else start
    if end < start:
        raise AnchorDataError("end must be on or after start.")
    if (end - start).days > max_days:
        raise AnchorDataError(f"Ask for at most {max_days} days at a time.")
    return start.isoformat(), end.isoformat()


def _date_string_range(collection: str, first: str, last: str) -> list[dict]:
    """docs whose yyyy-MM-dd `date` string falls in [first, last]"""
    repo = FirestoreRepository(collection)
    if repo.db is None:  # USE_MOCK_FIRESTORE=true
        return [r for r in repo.list() if first <= _str(r.get("date")) <= last]
    query = (repo.db.collection(collection)
             .where(filter=FieldFilter("date", ">=", first))
             .where(filter=FieldFilter("date", "<=", last)))
    return [doc.to_dict() | {"id": doc.id} for doc in query.stream()]


def _parse_time(value: Optional[str]) -> time:
    text = _str(value).upper().replace(".", "")
    match = re.fullmatch(r"(\d{1,2})(?::(\d{2}))?\s*(AM|PM)?", text)
    if not match:
        raise AnchorDataError("time must look like 09:30, 14:00 or 2:30 PM.")
    hour, minute, half = int(match.group(1)), int(match.group(2) or 0), match.group(3)
    if half:
        if not 1 <= hour <= 12:
            raise AnchorDataError("Hour must be 1–12 with AM/PM.")
        hour = hour % 12 + (12 if half == "PM" else 0)
    if hour > 23 or minute > 59:
        raise AnchorDataError("That isn't a valid time.")
    return time(hour, minute)


def _when(day: str, at: str) -> datetime:
    return datetime.combine(parse_day(day), _parse_time(at), tzinfo=BUSINESS_TZ)


def _local(value: Any) -> Optional[datetime]:
    dt = _as_datetime(value)
    return dt.astimezone(BUSINESS_TZ) if dt else None


def _add_months(dt: datetime, months: int) -> datetime:
    month_index = dt.month - 1 + months
    year, month = dt.year + month_index // 12, month_index % 12 + 1
    day = min(dt.day, calendar.monthrange(year, month)[1])
    return dt.replace(year=year, month=month, day=day)


def _money(value: float) -> float:
    return round(value + 1e-9, 2)


# ---------- employees and teams ----------

def _employee_name(doc: dict) -> str:
    name = f"{_str(doc.get('first_name'))} {_str(doc.get('last_name'))}".strip()
    return name or _str(doc.get("email")) or "(unnamed employee)"


def _employees() -> dict[str, dict]:
    return {_str(e.get("id")): e for e in _all("employee_signups")}


def _employee_names() -> dict[str, str]:
    return {k: _employee_name(v) for k, v in _employees().items()}


def _rate(doc: Optional[dict]) -> Optional[float]:
    value = (doc or {}).get("hourly_rate")
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def _employee_out(doc: dict, teams: dict[str, str]) -> dict:
    team_id = _str(doc.get("teamId"))
    return {
        "id": _str(doc.get("id")),
        "name": _employee_name(doc),
        "email": _str(doc.get("email")).lower(),
        "phone": _str(doc.get("phone_number")),
        "teamId": team_id or None,
        "team": teams.get(team_id) if team_id else None,
        "hourlyRate": _rate(doc),
        "active": bool(doc.get("active", True)),
        "archived": bool(doc.get("archived", False)),
        "smsOptIn": bool(doc.get("sms_opt_in", False)),
    }


def list_employees(include_inactive: bool = False) -> list[dict]:
    teams = data._team_names()
    rows = [_employee_out(e, teams) for e in _all("employee_signups")]
    if not include_inactive:
        rows = [r for r in rows if r["active"] and not r["archived"]]
    return sorted(rows, key=lambda r: r["name"].lower())


def list_teams() -> list[dict]:
    employees = [e for e in _all("employee_signups") if e.get("active", True) and not e.get("archived")]
    out = []
    for team in _all("teams"):
        team_id = _str(team.get("id"))
        out.append({
            "id": team_id,
            "name": _str(team.get("name")),
            "members": [{"id": _str(e.get("id")), "name": _employee_name(e)}
                        for e in employees if _str(e.get("teamId")) == team_id],
        })
    return sorted(out, key=lambda t: t["name"].lower())


def _active_employee_or_error(employee_id: str) -> dict:
    doc = _get("employee_signups", employee_id)
    if doc is None:
        raise AnchorDataError(f"No employee with id {employee_id!r}. See list_employees.")
    if not doc.get("active", True) or doc.get("archived"):
        raise AnchorDataError(f"{_employee_name(doc)} is inactive; reactivate them in the app first.")
    return doc


# ---------- scheduling (writes) ----------

def _job_or_error(job_id: str) -> dict:
    doc = _get("scheduled_work", job_id)
    if doc is None:
        raise AnchorDataError(f"No job with id {job_id!r}.")
    return doc | {"id": job_id.strip()}


def _assignment(team_id: Optional[str], employee_ids: Optional[list]) -> tuple[Optional[str], list[str]]:
    if team_id and employee_ids:
        raise AnchorDataError("Assign a team or specific employees, not both.")
    if team_id:
        if _get("teams", team_id) is None:
            raise AnchorDataError(f"No team with id {team_id!r}. See list_teams.")
        return team_id.strip(), []
    ids: list[str] = []
    for employee_id in employee_ids or []:
        _active_employee_or_error(_str(employee_id))
        if _str(employee_id) not in ids:
            ids.append(_str(employee_id))
    return None, ids


def _checklist(template_id: Optional[str]) -> list[dict]:
    if not template_id:
        return []
    template = _get("checklist_templates", template_id)
    if template is None:
        raise AnchorDataError(f"No checklist template with id {template_id!r}. See list_checklist_templates.")
    items = template.get("items") or []
    return [{"label": _str(i.get("label") if isinstance(i, dict) else i), "done": False} for i in items
            if _str(i.get("label") if isinstance(i, dict) else i)]


def _quick_estimate(client_id: str, services: Any, property_id: Optional[str] = None) -> dict:
    """Quick Add Job: an already-approved estimate made on the spot
    (EstimateService.createApprovedEstimate), so the job has one behind it."""
    from app.services import assistant_estimate_service as drafts

    client = drafts._client_or_error(client_id)
    rows = drafts._services_in(services)
    if not rows:
        raise AnchorDataError("Give at least one service line, or schedule an approved estimate.")
    rows, place = drafts._place(client, "standard", rows, property_id)
    now = _now()
    estimate_id = f"assistant-{uuid.uuid4().hex[:20]}"
    record = {
        "id": estimate_id, "estimateNumber": drafts._next_estimate_number(), "clientId": client_id.strip(),
        "services": rows, "total": _money(services_sum(rows)), "status": "approved",
        "createdAt": now, "updatedAt": now, "convertedToInvoice": False, "convertedInvoiceId": None,
        "convertedAt": None, "isScheduled": False, "scheduledWorkId": None, "revisionNumber": 1,
        "changeRequestMessage": None, "changeRequestedAt": None, "resentAt": None, "originalVersion": None,
        "archived": False, "approvedByOwner": False, "ownerApprovalMethod": None, "ownerApprovalNote": None,
        "ownerApprovedAt": None, "notes": "", "terms": "", "depositPercent": None, "type": "standard",
        "fallCleanup": None, "secondVisitInvoiceId": None, "discount": None,
        "createdBy": drafts.CREATED_BY_ASSISTANT, "sourceRequestId": None, "origin": None,
        "cashDiscountPercent": templates.owner_cash_discount(
            FirestoreRepository("owner_settings").get_by_id("default")),
        **place,
    }
    FirestoreRepository("estimates").create_with_id(estimate_id, record)
    return record


def create_job(day: str, at: str, estimate_id: Optional[str] = None, client_id: Optional[str] = None,
               services: Any = None, team_id: Optional[str] = None, employee_ids: Optional[list] = None,
               repeat: Optional[str] = None, occurrences: int = 1,
               checklist_template_id: Optional[str] = None, note: str = "",
               external_id: Optional[str] = None, property_id: Optional[str] = None) -> dict:
    if property_id and estimate_id:
        raise AnchorDataError("property_id is only for a quick job; an estimate already says where it is.")
    if bool(estimate_id) == bool(client_id):
        raise AnchorDataError("Give estimate_id (schedule an approved estimate) or client_id + services "
                              "(a quick job), not both.")
    if repeat not in (None, "", "weekly", "biweekly", "monthly"):
        raise AnchorDataError("repeat must be 'weekly', 'biweekly' or 'monthly'.")
    count = occurrences if repeat else 1
    if not isinstance(count, int) or not 1 <= count <= MAX_OCCURRENCES:
        raise AnchorDataError(f"occurrences must be 1–{MAX_OCCURRENCES}.")
    first_when = _when(day, at)
    team, people = _assignment(team_id, employee_ids)
    checklist = _checklist(checklist_template_id)

    prefix = None
    if external_id:
        safe = re.sub(r"[^A-Za-z0-9_.-]", "_", external_id.strip())[:100]
        if not safe:
            raise AnchorDataError("external_id is empty.")
        prefix = f"assistant-{safe}"
        if _get("scheduled_work", f"{prefix}-1") is not None:
            return {"created": False, "jobs": [data.get_job(f"{prefix}-{n}")
                                               for n in range(1, MAX_OCCURRENCES + 1)
                                               if _get("scheduled_work", f"{prefix}-{n}")]}

    if estimate_id:
        estimate = _get("estimates", estimate_id)
        if estimate is None:
            raise AnchorDataError(f"No estimate with id {estimate_id!r}.")
        estimate = estimate | {"id": estimate_id.strip()}
        if _str(estimate.get("status")) != "approved":
            raise AnchorDataError("Only an approved estimate can be scheduled. Pending ones wait on the client; "
                                  "the owner can approve one on the client's behalf in the app.")
        if estimate.get("isScheduled"):
            raise AnchorDataError("That estimate is already scheduled. Use reschedule_job, or create a quick job "
                                  "for extra visits.")
        cleanup = CLEANUPS.get(_str(estimate.get("type")))
        if cleanup is not None:
            selection = (estimate.get(cleanup.field) or {}).get("selection") or {}
            if not selection.get("package"):
                raise AnchorDataError(f"No {cleanup.name.lower()} package is picked on that estimate yet.")
        if estimate.get("type") == "mowing":
            selection = (estimate.get("mowing") or {}).get("selection") or {}
            if not selection.get("frequency"):
                raise AnchorDataError("No mowing frequency is picked on that estimate yet.")
    else:
        estimate = _quick_estimate(_str(client_id), services, property_id)

    client = _get("client_signups", _str(estimate.get("clientId"))) or {}
    # one job per property the estimate covers (ScheduledWorkService.scheduleVisit)
    parts = templates.split_by_property(billable_services(estimate), _str(estimate.get("propertyId")) or None,
                                        _str(estimate.get("propertyAddress")))
    if len(parts) * count > MAX_OCCURRENCES:
        raise AnchorDataError(f"That would make {len(parts) * count} jobs; at most {MAX_OCCURRENCES} at a time.")
    known = data.client_properties(client)
    group_ids = [uuid.uuid4().hex[:20] if count > 1 else None for _ in parts]
    now = _now()
    job_ids = []
    repo = FirestoreRepository("scheduled_work")
    for n in range(count):
        if repeat == "monthly":
            when = _add_months(first_when, n)
        else:
            when = first_when + timedelta(days=REPEAT_DAYS.get(repeat or "", 0) * n)
        visit = uuid.uuid4().hex[:20] if len(parts) > 1 else None
        for part, group_id in zip(parts, group_ids):
            place = next((p for p in known if p["id"] == part["id"]), None) if part["id"] else \
                (known[0] if known else None)
            job_id = f"{prefix}-{len(job_ids) + 1}" if prefix else f"assistant-{uuid.uuid4().hex[:20]}"
            repo.create_with_id(job_id, {
                # ScheduledWork.toMap()
                "id": job_id, "estimateId": estimate["id"], "estimateNumber": _str(estimate.get("estimateNumber")),
                "clientId": _str(estimate.get("clientId")), "services": part["lines"],
                "total": _money(services_sum(part["lines"])),
                "scheduledDate": when, "status": "scheduled", "invoiceId": None, "teamId": team,
                "employeeIds": people,
                "address": (place or {}).get("address") or part["address"] or data._client_address(client),
                "propertyId": part["id"], "tenants": (place or {}).get("tenants") or [], "visitGroupId": visit,
                "phoneNumber": _str(client.get("phone_number") or client.get("phone")),
                "createdAt": now, "updatedAt": now, "archived": False, "recurringGroupId": group_id,
                "reminderSentAt": None, "checklistItems": checklist, "routeOrder": None,
                "createdBy": "assistant", "jobType": "mowing" if estimate.get("type") == "mowing" else None,
            })
            job_ids.append(job_id)
    FirestoreRepository("estimates").update(estimate["id"], {
        "isScheduled": True, "scheduledWorkId": job_ids[0], "updatedAt": now})
    if _clip(note or ""):
        data.add_internal_note("scheduledWork", job_ids[0], note)
    return {"created": True, "estimateNumber": _str(estimate.get("estimateNumber")),
            "jobs": [data.get_job(j) for j in job_ids], "notified": NOT_NOTIFIED}


def reschedule_job(job_id: str, day: str, at: Optional[str] = None) -> dict:
    job = _job_or_error(job_id)
    current = _local(job.get("scheduledDate"))
    when = _when(day, at) if at else datetime.combine(
        parse_day(day), (current.timetz().replace(tzinfo=None) if current else time(9, 0)), tzinfo=BUSINESS_TZ)
    FirestoreRepository("scheduled_work").update(job["id"], {"scheduledDate": when, "updatedAt": _now()})
    return {"job": data.get_job(job["id"]), "previousDate": _iso(job.get("scheduledDate")), "notified": NOT_NOTIFIED}


def assign_job(job_id: str, team_id: Optional[str] = None, employee_ids: Optional[list] = None,
               unassign: bool = False) -> dict:
    job = _job_or_error(job_id)
    if unassign:
        if team_id or employee_ids:
            raise AnchorDataError("unassign clears the job; don't pass a team or employees with it.")
        team, people = None, []
    else:
        if not team_id and not employee_ids:
            raise AnchorDataError("Give team_id or employee_ids (or unassign=true).")
        team, people = _assignment(team_id, employee_ids)
    # assignTeam / assignEmployees: the two are exclusive, and routeOrder
    # doesn't carry across buckets
    FirestoreRepository("scheduled_work").update(job["id"], {
        "teamId": team, "employeeIds": people, "routeOrder": None, "updatedAt": _now()})
    return {"job": data.get_job(job["id"]), "notified": NOT_NOTIFIED}


def complete_job(job_id: str) -> dict:
    job = _job_or_error(job_id)
    status = _str(job.get("status")) or "scheduled"
    if status != "scheduled":
        raise AnchorDataError(f"That job is already {status}.")
    FirestoreRepository("scheduled_work").update(job["id"], {"status": "completed", "updatedAt": _now()})
    return {"job": data.get_job(job["id"]), "notified": NOT_NOTIFIED}


# ---------- job extras (for get_job) ----------

def job_extras(doc: dict) -> dict:
    names = _employee_names()
    form = _get("job_completion_forms", _str(doc.get("id")))
    return {
        "teamId": _str(doc.get("teamId")) or None,
        "assignedEmployees": [{"id": e, "name": names.get(e, e)} for e in (doc.get("employeeIds") or [])],
        "recurringGroupId": doc.get("recurringGroupId"),
        "checklist": [{"label": _str(i.get("label")), "done": bool(i.get("done"))}
                      for i in (doc.get("checklistItems") or []) if isinstance(i, dict)],
        "completionForm": None if form is None else {
            "submittedBy": _str(form.get("submittedByName")),
            "startTime": _iso(form.get("startTime")),
            "endTime": _iso(form.get("endTime")),
            "notes": _clip(_str(form.get("notes"))),
            "beforePhotoUrls": [_str(u) for u in form.get("beforePhotoUrls") or []],
            "afterPhotoUrls": [_str(u) for u in form.get("afterPhotoUrls") or []],
            "submittedAt": _iso(form.get("createdAt")),
        },
    }


def list_checklist_templates() -> list[dict]:
    return sorted(({"id": _str(t.get("id")), "name": _str(t.get("name")),
                    "items": [_str(i.get("label") if isinstance(i, dict) else i) for i in t.get("items") or []]}
                   for t in _all("checklist_templates")), key=lambda t: t["name"].lower())


# ---------- availability, time and pay ----------

def list_availability(start: Optional[str] = None, end: Optional[str] = None,
                      employee_id: Optional[str] = None) -> list[dict]:
    first, last = _day_range(start, end)
    names = _employee_names()
    rows = _date_string_range("employee_availability", first, last)
    if employee_id:
        rows = [r for r in rows if _str(r.get("employeeId")) == employee_id.strip()]
    out = [{
        "employeeId": _str(r.get("employeeId")),
        "employee": names.get(_str(r.get("employeeId")), _str(r.get("employeeId"))),
        "date": _str(r.get("date")),
        "start": (_local(r.get("startTime")) or datetime.min).strftime("%H:%M") if r.get("startTime") else None,
        "end": (_local(r.get("endTime")) or datetime.min).strftime("%H:%M") if r.get("endTime") else None,
    } for r in rows]
    return sorted(out, key=lambda r: (r["date"], r["start"] or "", r["employee"]))


def list_time_entries(start: Optional[str] = None, end: Optional[str] = None,
                      employee_id: Optional[str] = None, unpaid_only: bool = False) -> dict:
    first, last = _day_range(start, end, max_days=93)
    employees = _employees()
    rows = _date_string_range("time_entries", first, last)
    if employee_id:
        rows = [r for r in rows if _str(r.get("employeeId")) == employee_id.strip()]
    if unpaid_only:
        rows = [r for r in rows if not r.get("isPaid")]
    entries, totals = [], {}
    for r in rows:
        emp_id = _str(r.get("employeeId"))
        clock_in, clock_out = _local(r.get("clockInAt")), _local(r.get("clockOutAt"))
        hours = round((clock_out - clock_in).total_seconds() / 3600, 2) if clock_in and clock_out else None
        override = r.get("wageOverride")
        rate = float(override) if isinstance(override, (int, float)) else _rate(employees.get(emp_id))
        pay = _money(hours * rate) if hours is not None and rate is not None else None
        name = _employee_name(employees[emp_id]) if emp_id in employees else emp_id
        entries.append({
            "id": _str(r.get("id")), "employeeId": emp_id, "employee": name, "date": _str(r.get("date")),
            "clockIn": clock_in.isoformat() if clock_in else None,
            "clockOut": clock_out.isoformat() if clock_out else None,
            "stillClockedIn": bool(clock_in and not clock_out),
            "hours": hours, "rate": rate, "rateIsOverride": isinstance(override, (int, float)),
            "pay": pay, "isPaid": bool(r.get("isPaid")), "notes": _clip(_str(r.get("notes")), 500),
        })
        t = totals.setdefault(emp_id, {"employeeId": emp_id, "employee": name, "hours": 0.0, "pay": 0.0,
                                       "unpaidPay": 0.0, "entries": 0})
        t["entries"] += 1
        t["hours"] = round(t["hours"] + (hours or 0), 2)
        t["pay"] = _money(t["pay"] + (pay or 0))
        if not r.get("isPaid"):
            t["unpaidPay"] = _money(t["unpaidPay"] + (pay or 0))
    entries.sort(key=lambda e: (e["date"], e["employee"]))
    return {"from": first, "to": last, "entries": entries,
            "totals": sorted(totals.values(), key=lambda t: t["employee"]),
            "note": "pay = hours × rate (a shift's wage override, else the employee's hourly rate); "
                    "open shifts have no hours yet."}


# ---------- contracts ----------

def _signature_out(sig: Any) -> Optional[dict]:
    if not isinstance(sig, dict):
        return None
    # drawingBase64 and consent text left out on purpose
    return {"method": _str(sig.get("method")), "typedName": _str(sig.get("typedName")),
            "signedAt": _iso(sig.get("signedAt"))}


def _amendment_out(doc: dict, full: bool) -> dict:
    out = {
        "id": _str(doc.get("id")), "version": doc.get("version"), "status": _str(doc.get("status")),
        "sectionHeading": _str(doc.get("sectionHeading")), "changedSections": doc.get("changedSections"),
        "guardianRequired": bool(doc.get("guardianRequired")),
        "employeeInitials": _signature_out(doc.get("employeeInitials")),
        "guardianInitials": _signature_out(doc.get("guardianInitials")),
        "createdAt": _iso(doc.get("createdAt")),
    }
    if full:
        out["previousText"] = _clip(_str(doc.get("previousText")))
        out["newText"] = _clip(_str(doc.get("newText")))
    return out


def _contract_out(doc: dict, names: dict[str, str]) -> dict:
    emp_id = _str(doc.get("employeeId") or doc.get("id"))
    uploaded = doc.get("uploadedFile")
    return {
        "employeeId": emp_id, "employee": names.get(emp_id, emp_id),
        "status": _str(doc.get("status")), "contractVersion": doc.get("contractVersion"),
        "method": _str(doc.get("method")) or None,
        "guardianRequired": bool(doc.get("guardianRequired")),
        "isMinorAtSigning": doc.get("isMinorAtSigning"),
        "guardianName": _str(doc.get("guardianName")) or None,
        "employeeSignature": _signature_out(doc.get("employeeSignature")),
        "guardianSignature": _signature_out(doc.get("guardianSignature")),
        "guardianReminderCount": doc.get("guardianReminderCount"),
        "paperCopyUploaded": bool(uploaded),
        "issuedBy": _str(doc.get("createdBy")) or None,
        "createdAt": _iso(doc.get("createdAt")), "updatedAt": _iso(doc.get("updatedAt")),
    }


def list_contracts() -> list[dict]:
    names = _employee_names()
    amendments = _all("contract_amendments")
    out = []
    for doc in _all("employment_contracts"):
        row = _contract_out(doc, names)
        mine = [a for a in amendments if _str(a.get("employeeId")) == row["employeeId"]]
        row["amendments"] = len(mine)
        row["amendmentsAwaitingInitials"] = sum(1 for a in mine if _str(a.get("status")) != "fully_initialed")
        out.append(row)
    contracted = {r["employeeId"] for r in out}
    for emp_id, name in names.items():
        if emp_id not in contracted:
            out.append({"employeeId": emp_id, "employee": name, "status": "no_contract"})
    return sorted(out, key=lambda r: r["employee"].lower())


def get_contract(employee_id: str) -> dict:
    rows = _where("employment_contracts", "employeeId", employee_id.strip())
    doc = rows[0] if rows else _get("employment_contracts", employee_id)
    if doc is None:
        raise AnchorDataError("That employee has no contract on file.")
    out = _contract_out(doc, _employee_names())
    out["content"] = _clip(_str(doc.get("content")), 30000)
    out["amendments"] = [_amendment_out(a, full=True) for a in
                         sorted(_where("contract_amendments", "employeeId", employee_id.strip()),
                                key=lambda a: a.get("version") or 0)]
    return out


# ---------- crew points ----------

def _season(season_id: Optional[str]) -> dict:
    if season_id:
        season = _get("points_seasons", season_id)
        if season is None:
            raise AnchorDataError(f"No points season with id {season_id!r}.")
        return season | {"id": season_id.strip()}
    seasons = _all("points_seasons")
    if not seasons:
        raise AnchorDataError("No crew points season has been set up.")
    today = datetime.now(BUSINESS_TZ).date()

    def covers(s: dict) -> bool:
        start, end = _local(s.get("startDate")), _local(s.get("endDate"))
        return bool(start and end and start.date() <= today <= end.date())

    current = [s for s in seasons if covers(s)]
    return (current or _newest_first(seasons, "startDate"))[0]


def get_crew_points(season_id: Optional[str] = None, employee_id: Optional[str] = None,
                    recent: int = 40) -> dict:
    season = _season(season_id)
    sid = _str(season.get("id"))
    participants = [p for p in season.get("participants") or [] if isinstance(p, dict)]
    names = {_str(p.get("employeeId")): _str(p.get("name")) for p in participants}
    point_value = float(season.get("pointValue") or 0)
    events = _where("points_events", "seasonId", sid)
    raw = {e: 0 for e in names}
    for ev in events:
        if _str(ev.get("status")) == "approved":
            for emp in ev.get("employeeIds") or []:
                raw[emp] = raw.get(emp, 0) + int(ev.get("points") or 0)
    shown = {e: max(0, p) for e, p in raw.items()}
    ordered = sorted(shown.items(), key=lambda kv: -kv[1])
    standings = []
    for emp, pts in ordered:
        rank = 1 + sum(1 for v in shown.values() if v > pts)  # ties share a rank
        standings.append({"rank": rank, "employeeId": emp, "name": names.get(emp, emp), "points": pts,
                          "rawPoints": raw[emp], "payout": _money(pts * point_value)})

    def event_out(ev: dict) -> dict:
        return {"id": _str(ev.get("id")), "day": _str(ev.get("day")), "category": _str(ev.get("category")),
                "points": ev.get("points"), "status": _str(ev.get("status")),
                "people": [names.get(e, e) for e in ev.get("employeeIds") or []],
                "crew": _str(ev.get("crewName")) or None, "note": _clip(_str(ev.get("note")), 500),
                "by": _str(ev.get("createdByName")), "reviewNote": _clip(_str(ev.get("reviewNote")), 500)}

    picked = events
    if employee_id:
        picked = [e for e in events if employee_id.strip() in (e.get("employeeIds") or [])]
    picked = sorted(picked, key=lambda e: (_str(e.get("day")), _iso(e.get("createdAt")) or ""), reverse=True)
    challenges = _where("points_challenges", "seasonId", sid)
    return {
        "season": {"id": sid, "name": _str(season.get("name")), "startDate": _iso(season.get("startDate")),
                   "endDate": _iso(season.get("endDate")), "pointValue": point_value,
                   "finalized": season.get("finalizedAt") is not None},
        "standings": standings,
        "pendingCallouts": [event_out(e) for e in events if _str(e.get("status")) == "pending"],
        "recentEvents": [event_out(e) for e in picked[:max(1, min(recent, 200))]],
        "challenges": [{"employee": _str(c.get("employeeName")), "event": _str(c.get("eventSummary")),
                        "reason": _clip(_str(c.get("reason")), 500), "status": _str(c.get("status")),
                        "ownerNote": _clip(_str(c.get("ownerNote")), 500), "createdAt": _iso(c.get("createdAt"))}
                       for c in challenges],
        "note": "Totals count approved events only and are floored at 0; payout = points × pointValue.",
    }


def get_crews(day: Optional[str] = None, season_id: Optional[str] = None) -> dict:
    season = _season(season_id)
    key = parse_day(day).isoformat()
    doc = _get("points_crews", f"{_str(season.get('id'))}_{key}") or {}
    names = {_str(p.get("employeeId")): _str(p.get("name")) for p in season.get("participants") or []
             if isinstance(p, dict)}
    return {"day": key, "crews": [{"id": _str(c.get("id")), "name": _str(c.get("name")),
                                   "members": [names.get(m, m) for m in c.get("memberIds") or []]}
                                  for c in doc.get("crews") or [] if isinstance(c, dict)]}


# ---------- applicants ----------

def _applicant_out(doc: dict, full: bool) -> dict:
    out = {"id": _str(doc.get("id")), "name": _str(doc.get("name")), "email": _str(doc.get("email")),
           "phone": _str(doc.get("phone")), "status": _str(doc.get("status")) or "new",
           "experience": _str(doc.get("experience")), "appliedAt": _iso(doc.get("createdAt"))}
    if full:
        for field in ("address", "driversLicense", "vehicleInfo", "experienceDetails", "availability",
                      "physicalCapability", "resumeUrl", "ownerNotes"):
            out[field] = _clip(_str(doc.get(field)))
    return out


def list_applicants(status: Optional[str] = None, limit: int = 50) -> list[dict]:
    rows = _all("applicants")
    if status:
        rows = [r for r in rows if (_str(r.get("status")) or "new") == status.strip()]
    return [_applicant_out(r, False) for r in _newest_first(rows)[:max(1, min(limit, 200))]]


def list_app_feedback(status: Optional[str] = "new", limit: int = 100) -> list[dict]:
    """the app's "Send feedback" entries (app_feedback): what held people back"""
    rows = _all("app_feedback")
    if status:
        rows = [r for r in rows if (_str(r.get("status")) or "new") == status.strip()]
    return [{"id": _str(r.get("id")), "from": _str(r.get("authorName")), "role": _str(r.get("role")),
             "where": _str(r.get("area")), "text": _str(r.get("text")), "status": _str(r.get("status")) or "new",
             "at": _iso(r.get("createdAt"))}
            for r in _newest_first(rows)[:max(1, min(limit, 200))]]


def get_applicant(applicant_id: str) -> dict:
    doc = _get("applicants", applicant_id)
    if doc is None:
        raise AnchorDataError(f"No applicant with id {applicant_id!r}.")
    return _applicant_out(doc | {"id": applicant_id.strip()}, True)


# ---------- equipment and operations ----------

_UNIT_DETAILS = ("make", "modelName", "modelNumber", "serialNumber", "engineModel", "engineSpec", "engineSerial")


def _unit_out(unit: dict) -> dict:
    return {"unitNumber": unit.get("unitNumber"), "status": _str(unit.get("status")) or "active",
            "lastServiceDate": _iso(unit.get("lastServiceDate")),
            "nextServiceDueDate": _iso(unit.get("nextServiceDueDate")),
            "serviceIntervalDays": unit.get("serviceIntervalDays"),
            "brokenReportId": unit.get("currentBrokenReportId"),
            "details": {key: _str(unit.get(key)) or None for key in _UNIT_DETAILS},
            "meterType": "hours" if unit.get("meterType") == "hours" else "none"}


def _equipment_out(doc: dict) -> dict:
    """service dates and status live on each unit; the item itself has none"""
    quantity, threshold = doc.get("quantity"), doc.get("lowStockThreshold")
    is_supply = _str(doc.get("type")) == "supply"
    return {
        "id": _str(doc.get("id")), "name": _str(doc.get("name")), "type": _str(doc.get("type")) or "equipment",
        "quantity": quantity, "unitOfMeasure": _str(doc.get("unitOfMeasure")) or None,
        "lowStock": bool(is_supply and (doc.get("lowStockManualFlag") or (
            isinstance(quantity, (int, float)) and isinstance(threshold, (int, float)) and quantity <= threshold))),
        "lowStockThreshold": threshold,
        "units": [_unit_out(u) for u in doc.get("units") or [] if isinstance(u, dict)],
        "archived": bool(doc.get("isArchived", False)),
    }


def list_equipment(type: Optional[str] = None, include_archived: bool = False) -> list[dict]:
    rows = [_equipment_out(e) for e in _all("equipment")]
    if not include_archived:
        rows = [r for r in rows if not r["archived"]]
    if type:
        rows = [r for r in rows if r["type"] == type.strip()]
    return sorted(rows, key=lambda r: r["name"].lower())


def _reservation_out(doc: dict) -> dict:
    return {
        "id": _str(doc.get("id")), "equipmentId": _str(doc.get("equipmentId")),
        "equipment": _str(doc.get("equipmentName")), "unitNumber": doc.get("unitNumber"),
        "date": _str(doc.get("date")), "start": _iso(doc.get("startTime")), "end": _iso(doc.get("endTime")),
        "employee": _str(doc.get("employeeName")), "employeeId": _str(doc.get("employeeId")),
        "jobId": _str(doc.get("workId")) or None, "jobAddress": _str(doc.get("jobAddress")),
        "basketId": _str(doc.get("basketId")) or None,
        "checkedOutAt": _iso(doc.get("checkedOutAt")), "returnedAt": _iso(doc.get("returnedAt")),
        "cancelled": bool(doc.get("isCancelled")), "cancelReason": _str(doc.get("cancelReason")) or None,
    }


def _broken_out(doc: dict) -> dict:
    return {
        "id": _str(doc.get("id")), "equipmentId": _str(doc.get("equipmentId")), "unitNumber": doc.get("unitNumber"),
        "status": _str(doc.get("status")), "note": _clip(_str(doc.get("note")), 1000),
        "reportedBy": _str(doc.get("reportedByEmployeeName") or doc.get("employeeName")),
        "reportedAt": _iso(doc.get("reportedAt")), "resolvedAt": _iso(doc.get("resolvedAt")),
        "resolvedNote": _clip(_str(doc.get("resolvedNote")), 1000),
        "repairAttempts": [{"by": _str(a.get("employeeName")), "at": _iso(a.get("attemptedAt")),
                            "note": _clip(_str(a.get("note")), 500)}
                           for a in doc.get("repairAttempts") or [] if isinstance(a, dict)],
    }


def _service_record_out(doc: dict) -> dict:
    hours, cost = doc.get("meterHours"), doc.get("cost")
    return {"id": _str(doc.get("id")), "equipmentId": _str(doc.get("equipmentId")),
            "unitNumber": doc.get("unitNumber"), "servicedDate": _iso(doc.get("servicedDate")),
            "note": _clip(_str(doc.get("note")), 1000), "by": _str(doc.get("recordedByName")),
            "nextServiceDueDate": _iso(doc.get("nextServiceDueDate")),
            "meterHours": hours if isinstance(hours, (int, float)) and not isinstance(hours, bool) else None,
            "taskResults": [{"taskId": _str(t.get("taskId")), "task": _str(t.get("taskName")),
                             "result": _str(t.get("result")) or None, "note": _clip(_str(t.get("note")), 500),
                             "photoUrls": [_str(u) for u in t.get("photoUrls") or [] if isinstance(u, str)]}
                            for t in doc.get("taskResults") or [] if isinstance(t, dict)],
            "partsUsed": [{"name": _str(p.get("name")), "number": _str(p.get("number")) or None,
                           "quantity": p.get("quantity")}
                          for p in doc.get("partsUsed") or [] if isinstance(p, dict)],
            "cost": cost if isinstance(cost, (int, float)) and not isinstance(cost, bool) else None,
            "photoUrls": [_str(u) for u in doc.get("photoUrls") or [] if isinstance(u, str)],
            "brokenReportIds": [_str(i) for i in doc.get("brokenReportIds") or [] if isinstance(i, str)]}


def get_equipment(equipment_id: str) -> dict:
    doc = _get("equipment", equipment_id)
    if doc is None:
        raise AnchorDataError(f"No equipment with id {equipment_id!r}.")
    out = _equipment_out(doc | {"id": equipment_id.strip()})
    out["photoUrls"] = [_str(u) for u in doc.get("photoUrls") or []]
    today = datetime.now(BUSINESS_TZ).date().isoformat()
    reservations = _where("equipment_reservations", "equipmentId", equipment_id.strip())
    out["upcomingReservations"] = sorted(
        (_reservation_out(r) for r in reservations if _str(r.get("date")) >= today and not r.get("isCancelled")),
        key=lambda r: (r["date"], r["start"] or ""))[:50]
    out["brokenReports"] = [_broken_out(b) for b in
                            _newest_first(_where("broken_reports", "equipmentId", equipment_id.strip()),
                                          "reportedAt")[:20]]
    out["serviceRecords"] = [_service_record_out(s) for s in
                             _newest_first(_where("service_records", "equipmentId", equipment_id.strip()),
                                           "servicedDate")[:20]]
    if _str(doc.get("type")) != "supply":
        out["service"] = service_tracking.service_summary(equipment_id.strip())
    return out


def list_equipment_reservations(start: Optional[str] = None, end: Optional[str] = None,
                                employee_id: Optional[str] = None, include_cancelled: bool = False) -> list[dict]:
    first, last = _day_range(start, end)
    rows = [_reservation_out(r) for r in _date_string_range("equipment_reservations", first, last)]
    if employee_id:
        rows = [r for r in rows if r["employeeId"] == employee_id.strip()]
    if not include_cancelled:
        rows = [r for r in rows if not r["cancelled"]]
    return sorted(rows, key=lambda r: (r["date"], r["start"] or "", r["equipment"]))


def list_equipment_baskets(start: Optional[str] = None, end: Optional[str] = None) -> list[dict]:
    first, last = _day_range(start, end)
    reservations = _date_string_range("equipment_reservations", first, last)
    out = []
    for b in _date_string_range("equipment_baskets", first, last):
        bid = _str(b.get("id"))
        items = [_reservation_out(r) for r in reservations if _str(r.get("basketId")) == bid]
        out.append({
            "id": bid, "name": _str(b.get("name")), "date": _str(b.get("date")),
            "start": _iso(b.get("startTime")), "end": _iso(b.get("endTime")),
            "employee": _str(b.get("employeeName")), "jobId": _str(b.get("workId")) or None,
            "jobAddress": _str(b.get("jobAddress")), "kit": _str(b.get("kitName")) or None,
            "cancelled": bool(b.get("isCancelled")),
            "equipment": [{"equipment": i["equipment"], "unitNumber": i["unitNumber"],
                           "checkedOut": bool(i["checkedOutAt"]), "returned": bool(i["returnedAt"])}
                          for i in items],
            "supplies": [{"name": _str(s.get("name")), "quantity": s.get("quantity"),
                          "unitOfMeasure": _str(s.get("unitOfMeasure")), "used": s.get("consumedAt") is not None}
                         for s in b.get("supplyLines") or [] if isinstance(s, dict)],
        })
    return sorted(out, key=lambda b: (b["date"], b["start"] or ""))


def list_equipment_kits() -> list[dict]:
    return sorted(({"id": _str(k.get("id")), "name": _str(k.get("name")),
                    "description": _clip(_str(k.get("description")), 500),
                    "items": [{"equipmentId": _str(i.get("equipmentId")), "name": _str(i.get("name")),
                               "type": _str(i.get("type")), "quantity": i.get("quantity")}
                              for i in k.get("items") or [] if isinstance(i, dict)],
                    "createdBy": _str(k.get("createdByName"))} for k in _all("equipment_kits")),
                  key=lambda k: k["name"].lower())


def list_broken_reports(open_only: bool = True) -> list[dict]:
    equipment = {_str(e.get("id")): _str(e.get("name")) for e in _all("equipment")}
    rows = _newest_first(_all("broken_reports"), "reportedAt")
    if open_only:
        rows = [r for r in rows if _str(r.get("status")) != "resolved" and not r.get("resolvedAt")]
    return [_broken_out(r) | {"equipment": equipment.get(_str(r.get("equipmentId")), "")} for r in rows[:100]]


def list_service_records(equipment_id: Optional[str] = None, limit: int = 50) -> list[dict]:
    rows = _where("service_records", "equipmentId", equipment_id.strip()) if equipment_id else _all("service_records")
    equipment = {_str(e.get("id")): _str(e.get("name")) for e in _all("equipment")}
    return [_service_record_out(r) | {"equipment": equipment.get(_str(r.get("equipmentId")), "")}
            for r in _newest_first(rows, "servicedDate")[:max(1, min(limit, 200))]]


def list_job_completion_forms(start: Optional[str] = None, end: Optional[str] = None) -> list[dict]:
    first, last = _day_range(start, end)
    lo = datetime.combine(date.fromisoformat(first), time(0), tzinfo=BUSINESS_TZ)
    hi = datetime.combine(date.fromisoformat(last), time(0), tzinfo=BUSINESS_TZ) + timedelta(days=1)
    forms = data._in_range("job_completion_forms", "createdAt", lo, hi)
    return [{"jobId": _str(f.get("workId") or f.get("id")), "submittedBy": _str(f.get("submittedByName")),
             "submittedAt": _iso(f.get("createdAt")), "startTime": _iso(f.get("startTime")),
             "endTime": _iso(f.get("endTime")), "notes": _clip(_str(f.get("notes")), 1000),
             "photoCount": len(f.get("beforePhotoUrls") or []) + len(f.get("afterPhotoUrls") or []),
             "beforePhotoUrls": [_str(u) for u in f.get("beforePhotoUrls") or []],
             "afterPhotoUrls": [_str(u) for u in f.get("afterPhotoUrls") or []]}
            for f in _newest_first(forms)]
