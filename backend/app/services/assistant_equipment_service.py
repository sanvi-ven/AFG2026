"""Equipment service tracking for the assistant MCP connector.

Mirrors the app (frontend/lib/core/services/): EquipmentMeterService
(updateUnitHours), ServiceRecordService.finishSession, BrokenReportService
.flagFromService, EquipmentService (createEquipment, updateUnitDetails,
syncUnitServiceDates) and EquipmentServiceTaskService (validate, save), and
writes the same Firestore shapes and field names as the Dart toMap()s. What's
due is worked out by equipment_service_due.py, the Python mirror of the app's
service_due.dart (never stored).

Same boundary rules as the other assistant services: the Admin SDK bypasses
firestore.rules, so everything returned is built by a whitelisted shaper, and
every write here is one the owner could make in the app. No tool deletes
anything. Writes are made as the owner (id "owner") named "Claude (assistant)".
"""

import math
import re
import uuid
from datetime import date, datetime, time
from typing import Any, Optional

from app.repositories.firestore_repository import FirestoreRepository
from app.services import anchor_data_service as data
from app.services import equipment_service_due as due
from app.services.anchor_data_service import (
    ASSISTANT_AUTHOR_NAME,
    BUSINESS_TZ,
    AnchorDataError,
    _all,
    _clip,
    _get,
    _iso,
    _now,
    _str,
    _where,
)

ACTOR_ROLE = "owner"
ACTOR_ID = "owner"
ACTOR_NAME = ASSISTANT_AUTHOR_NAME

MAX_UNITS = 100
MAX_PARTS = 40
_UNIT_DETAIL_FIELDS = {
    "make": "make", "model_name": "modelName", "model_number": "modelNumber",
    "serial_number": "serialNumber", "engine_model": "engineModel",
    "engine_spec": "engineSpec", "engine_serial": "engineSerial",
}
METER_TYPES = ("hours", "none")


# ---------- writes (batch-capable, mock-capable) ----------

def _new_id(collection: str) -> str:
    repo = FirestoreRepository(collection)
    if repo.db is None:  # USE_MOCK_FIRESTORE=true
        return uuid.uuid4().hex[:20]
    return repo.db.collection(collection).document().id


def _set(collection: str, doc_id: str, payload: dict, merge: bool = False) -> None:
    _Batch().set(collection, doc_id, payload, merge).commit()


class _Batch:
    """a Firestore write batch, or plain in-memory writes in mock mode"""

    def __init__(self) -> None:
        self._ops: list[tuple[str, str, dict, bool]] = []

    def set(self, collection: str, doc_id: str, payload: dict, merge: bool = False) -> "_Batch":
        self._ops.append((collection, doc_id, payload, merge))
        return self

    def commit(self) -> None:
        if not self._ops:
            return
        probe = FirestoreRepository(self._ops[0][0])
        if probe.db is None:
            store = FirestoreRepository._memory_store
            for collection, doc_id, payload, merge in self._ops:
                bucket = store.setdefault(collection, {})
                bucket[doc_id] = ({**bucket.get(doc_id, {}), **payload} if merge else dict(payload))
            return
        batch = probe.db.batch()
        for collection, doc_id, payload, merge in self._ops:
            batch.set(probe.db.collection(collection).document(doc_id), payload, merge=merge)
        batch.commit()


# ---------- input helpers ----------

def _number(value: Any, label: str, minimum: Optional[float] = None, maximum: Optional[float] = None,
            allow_none: bool = True) -> Optional[float]:
    if value is None or value == "":
        if allow_none:
            return None
        raise AnchorDataError(f"{label} is required.")
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise AnchorDataError(f"{label} must be a number.")
    if minimum is not None and value < minimum:
        raise AnchorDataError(f"{label} can't be less than {minimum:g}.")
    if maximum is not None and value > maximum:
        raise AnchorDataError(f"{label} can't be more than {maximum:g}.")
    return float(value)


def _text(value: Any, label: str, limit: int = 2000) -> str:
    if value is None:
        return ""
    if not isinstance(value, str):
        raise AnchorDataError(f"{label} must be text.")
    return _clip(value, limit)


def _meter_hours(value: Any) -> float:
    """an hours reading: any number; due.validate_meter_reading checks the range"""
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise AnchorDataError("Enter the hours on the meter.")
    return float(value)


def _local_midnight(day: date) -> datetime:
    return datetime.combine(day, time.min, tzinfo=BUSINESS_TZ)


def parse_parts(parts: Any) -> list[dict]:
    """tool input -> ServicePart.toMap() dicts, validated like
    EquipmentServiceTaskService.validate. Accepts qty/quantity, kit/kit_number/
    kitNumber, only_if_worn/onlyIfWorn."""
    if parts is None:
        return []
    if not isinstance(parts, list) or len(parts) > MAX_PARTS:
        raise AnchorDataError(f"parts must be a list of at most {MAX_PARTS} parts.")
    out = []
    for p in parts:
        if not isinstance(p, dict):
            raise AnchorDataError("Each part must be an object with a name.")
        qty = p.get("quantity", p.get("qty"))
        part = {
            "name": _text(p.get("name"), "A part name", 200),
            "number": _text(p.get("number"), "A part number", 100),
            "quantity": _number(qty, "A part quantity"),
            "kitNumber": _text(p.get("kitNumber", p.get("kit_number", p.get("kit"))), "A kit number", 100),
            "onlyIfWorn": bool(p.get("onlyIfWorn", p.get("only_if_worn", False))),
        }
        out.append(part)
    error = due.validate_task("x", None, None, None, [
        due.ServicePartSpec(p["name"], p["number"], p["quantity"], p["kitNumber"], p["onlyIfWorn"]) for p in out])
    if error:
        raise AnchorDataError(error)
    return out


# ---------- lookups ----------

def season() -> due.ServiceSeason:
    settings = _get("owner_settings", "default") or {}
    return due.ServiceSeason.parse(settings.get("service_season_start"), settings.get("service_season_end"))


def _equipment_or_error(equipment_id: str, for_write: bool = False) -> dict:
    doc = _get("equipment", equipment_id)
    if doc is None:
        raise AnchorDataError(f"No equipment with id {equipment_id!r}. Find one with list_equipment.")
    doc = doc | {"id": _str(equipment_id)}
    if _str(doc.get("type")) == "supply":
        raise AnchorDataError(f"{_str(doc.get('name'))!r} is a supply, which has no units to service.")
    if for_write and doc.get("isArchived"):
        raise AnchorDataError(f"{_str(doc.get('name'))!r} is archived; unarchive it in the app first.")
    return doc


def _unit_or_error(doc: dict, unit_number: int) -> dict:
    for unit in doc.get("units") or []:
        if isinstance(unit, dict) and unit.get("unitNumber") == unit_number:
            return unit
    raise AnchorDataError(f"{_str(doc.get('name'))!r} has no unit #{unit_number}.")


def _unit_number(value: Any) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or value < 1:
        raise AnchorDataError("unit_number must be a whole number, 1 or more.")
    return value


def _tasks_for(equipment_id: str, unit_number: Optional[int] = None) -> list[dict]:
    rows = _where("equipment_service_tasks", "equipmentId", equipment_id)
    if unit_number is not None:
        rows = [t for t in rows if t.get("unitNumber") == unit_number]
    return rows


def _meter(equipment_id: str, unit_number: int) -> Optional[dict]:
    return _get("equipment_meters", f"{equipment_id}_{unit_number}")


def _record_rows(records: list[dict], unit_number: int) -> list[dict]:
    """a unit's service records reduced to what the due logic needs"""
    out = []
    for r in records:
        if r.get("unitNumber") != unit_number:
            continue
        hours = r.get("meterHours")
        out.append({
            "date": due.to_day(r.get("servicedDate")),
            "hours": float(hours) if isinstance(hours, (int, float)) and not isinstance(hours, bool) else None,
            "results": {_str(t.get("taskId")): t.get("result")
                        for t in r.get("taskResults") or [] if isinstance(t, dict) and t.get("result")},
        })
    return [r for r in out if r["date"] is not None]


def evaluate(unit: dict, task_docs: list[dict], records: list[dict], meter: Optional[dict],
             season_: due.ServiceSeason, today_: Optional[date] = None) -> due.UnitDue:
    """EquipmentServiceTaskService.evaluateUnit"""
    unit_number = unit.get("unitNumber")
    tasks = [due.task_from_doc(t) for t in task_docs if t.get("unitNumber") == unit_number]
    rows = _record_rows(records, unit_number)
    last_record = max((r["date"] for r in rows), default=None)
    hours = (meter or {}).get("hours")
    return due.evaluate_unit(
        tasks, {t.id: due.last_service_done(t.id, rows) for t in tasks}, unit.get("meterType") == "hours",
        float(hours) if isinstance(hours, (int, float)) and not isinstance(hours, bool) else None,
        due.to_day((meter or {}).get("updatedAt")), today_ or due.today(), season_, last_record)


# ---------- shapers ----------

def _day_out(value: Optional[date]) -> Optional[str]:
    return value.isoformat() if value else None


def _task_due_out(task: due.ServiceTask, task_due: due.TaskDue) -> dict:
    last = task_due.last_done
    return {
        "taskId": task.id, "name": task.name, "type": task.type, "doneBy": task.done_by,
        "status": task_due.status, "reason": task_due.reason or None,
        "nextDueHours": task_due.next_due_hours, "nextDueDate": _day_out(task_due.next_due_date),
        "lastDone": {"date": _day_out(last.date), "hours": last.hours} if last else None,
        "paused": task_due.paused,
        "intervalHours": task.interval_hours, "intervalDays": task.interval_days,
        "firstDueHours": task.first_due_hours, "pauseOffSeason": task.pause_off_season,
    }


def _task_out(doc: dict) -> dict:
    """a plan task, with how-to and parts (no due info)"""
    task = due.task_from_doc(doc)
    return {
        "taskId": _str(doc.get("id")), "unitNumber": doc.get("unitNumber"), "name": task.name,
        "type": task.type, "doneBy": task.done_by, "active": task.active, "sortOrder": task.sort_order,
        "intervalHours": task.interval_hours, "intervalDays": task.interval_days,
        "firstDueHours": task.first_due_hours, "pauseOffSeason": task.pause_off_season,
        "howTo": _clip(task.how_to, 2000),
        "parts": [{"name": p.name, "number": p.number or None, "quantity": p.quantity,
                   "kitNumber": p.kit_number or None, "onlyIfWorn": p.only_if_worn} for p in task.parts],
    }


def _unit_due_out(eq: dict, unit: dict, unit_due: due.UnitDue, meter: Optional[dict],
                  include_ok: bool, session_open: bool) -> dict:
    counts: dict[str, int] = {}
    for _, task_due in unit_due.tasks:
        counts[task_due.status] = counts.get(task_due.status, 0) + 1
    hidden = {due.DueStatus.OK, due.DueStatus.NOT_SCHEDULED}
    hours = (meter or {}).get("hours")
    return {
        "equipmentId": _str(eq.get("id")), "equipment": _str(eq.get("name")),
        "unitNumber": unit.get("unitNumber"), "unitStatus": _str(unit.get("status")) or "active",
        "serialNumber": _str(unit.get("serialNumber")) or None,
        "status": unit_due.status,
        "hours": float(hours) if isinstance(hours, (int, float)) and not isinstance(hours, bool) else None,
        "hoursUpdatedAt": _iso((meter or {}).get("updatedAt")),
        "hoursStale": unit_due.hours_stale,
        "meterType": unit.get("meterType") if unit.get("meterType") == "hours" else "none",
        "lastServiceDate": _day_out(unit_due.last_service_date),
        "nextServiceDueDate": _day_out(unit_due.next_service_due_date),
        "serviceInProgress": session_open,
        "taskCounts": counts,
        "tasks": [_task_due_out(t, d) for t, d in unit_due.tasks if include_ok or d.status not in hidden],
    }


# ---------- reads ----------

def _tracked(unit: dict, equipment_id: str, tasks: list[dict]) -> bool:
    return unit.get("meterType") == "hours" or any(
        t.get("equipmentId") == equipment_id and t.get("unitNumber") == unit.get("unitNumber") for t in tasks)


def list_due_service(include_ok: bool = False) -> list[dict]:
    """every unit with an hour meter or a plan, most urgent first"""
    equipment = [e for e in _all("equipment")
                 if _str(e.get("type")) != "supply" and not e.get("isArchived")]
    tasks = _all("equipment_service_tasks")
    meters = {(m.get("equipmentId"), m.get("unitNumber")): m for m in _all("equipment_meters")}
    sessions = {_str(s.get("id")) for s in _all("service_sessions")}
    season_ = season()
    today_ = due.today()
    rows = []
    for eq in equipment:
        eq_id = _str(eq.get("id"))
        units = [u for u in eq.get("units") or [] if isinstance(u, dict) and _tracked(u, eq_id, tasks)]
        if not units:
            continue
        records = _where("service_records", "equipmentId", eq_id)
        eq_tasks = [t for t in tasks if t.get("equipmentId") == eq_id]
        for unit in units:
            meter = meters.get((eq_id, unit.get("unitNumber")))
            unit_due = evaluate(unit, eq_tasks, records, meter, season_, today_)
            rows.append(_unit_due_out(eq, unit, unit_due, meter, include_ok,
                                      f"{eq_id}_{unit.get('unitNumber')}" in sessions))
    rows.sort(key=lambda r: (due.DueStatus.rank(r["status"]), not r["hoursStale"], r["equipment"].lower(),
                             r["unitNumber"] or 0))
    return rows


def service_summary(equipment_id: str) -> list[dict]:
    """one item's tracked units with what's due and the full plan (for get_equipment)"""
    eq = _equipment_or_error(equipment_id)
    tasks = _tasks_for(equipment_id)
    records = _where("service_records", "equipmentId", equipment_id)
    season_ = season()
    out = []
    for unit in eq.get("units") or []:
        if not isinstance(unit, dict) or not _tracked(unit, equipment_id, tasks):
            continue
        meter = _meter(equipment_id, unit.get("unitNumber"))
        row = _unit_due_out(eq, unit, evaluate(unit, tasks, records, meter, season_), meter, False,
                            _get("service_sessions", f"{equipment_id}_{unit.get('unitNumber')}") is not None)
        row["plan"] = [_task_out(t) for t in sorted(
            (t for t in tasks if t.get("unitNumber") == unit.get("unitNumber")),
            key=lambda t: t.get("sortOrder") or 0)]
        out.append(row)
    return out


# ---------- equipment doc helpers ----------

def _full_unit(unit: dict) -> dict:
    """a unit with every field EquipmentUnit.toMap writes"""
    return {
        "unitNumber": unit.get("unitNumber"),
        "status": _str(unit.get("status")) or "active",
        "currentBrokenReportId": unit.get("currentBrokenReportId"),
        "lastServiceDate": unit.get("lastServiceDate"),
        "nextServiceDueDate": unit.get("nextServiceDueDate"),
        "serviceIntervalDays": unit.get("serviceIntervalDays"),
        "serviceDueSnoozedUntil": unit.get("serviceDueSnoozedUntil"),
        "serviceDueNotifiedAt": unit.get("serviceDueNotifiedAt"),
        **{key: _str(unit.get(key)) for key in _UNIT_DETAIL_FIELDS.values()},
        "meterType": "hours" if unit.get("meterType") == "hours" else "none",
    }


def _update_unit(equipment_id: str, unit_number: int, changes: dict) -> None:
    """EquipmentService._updateUnit: rewrite one unit in the embedded list"""
    doc = _get("equipment", equipment_id)
    if doc is None:
        raise AnchorDataError("That equipment no longer exists.")
    units = []
    found = False
    for unit in doc.get("units") or []:
        if isinstance(unit, dict) and unit.get("unitNumber") == unit_number:
            units.append({**_full_unit(unit), **changes})
            found = True
        else:
            units.append(unit)
    if not found:
        raise AnchorDataError(f"Unit #{unit_number} does not exist on this item.")
    _set("equipment", equipment_id, {"units": units, "updatedAt": _now()}, merge=True)


def sync_unit_service_dates(equipment_id: str, unit_number: int) -> None:
    """EquipmentService.syncUnitServiceDates: restamp the unit's legacy
    lastServiceDate / nextServiceDueDate from its plan. Nothing for a unit
    with no plan. Clears the 'notified' stamp once nothing is due."""
    tasks = _tasks_for(equipment_id, unit_number)
    if not tasks:
        return
    doc = _get("equipment", equipment_id)
    unit = next((u for u in (doc or {}).get("units") or []
                 if isinstance(u, dict) and u.get("unitNumber") == unit_number), None)
    if unit is None:
        return
    records = _where("service_records", "equipmentId", equipment_id)
    unit_due = evaluate(unit, tasks, records, _meter(equipment_id, unit_number), season())
    is_due = unit_due.status in (due.DueStatus.OVERDUE, due.DueStatus.DUE_SOON)
    last = unit_due.last_service_date
    nxt = unit_due.next_service_due_date
    _update_unit(equipment_id, unit_number, {
        "lastServiceDate": _local_midnight(last) if last else unit.get("lastServiceDate"),
        "nextServiceDueDate": _local_midnight(nxt) if nxt else None,
        "serviceDueNotifiedAt": unit.get("serviceDueNotifiedAt") if is_due else None,
    })


def build_equipment_doc(equipment_id: str, name: str, type_: str, quantity: int, unit_of_measure: str = "",
                        low_stock_threshold: Optional[int] = None,
                        default_service_interval_days: Optional[int] = None,
                        unit_details: Optional[dict] = None, now: Optional[datetime] = None) -> dict:
    """EquipmentService.createEquipment / EquipmentItem.toMap. unit_details
    (camelCase unit fields incl. meterType) apply to unit 1 only."""
    now = now or _now()
    is_equipment = type_ == "equipment"
    units = []
    if is_equipment:
        for i in range(1, quantity + 1):
            unit = _full_unit({"unitNumber": i, "status": "active",
                               "serviceIntervalDays": default_service_interval_days})
            if i == 1 and unit_details:
                unit.update(unit_details)
            units.append(unit)
    return {
        "id": equipment_id, "type": type_, "name": name.strip(), "photoUrls": [], "quantity": quantity,
        "unitOfMeasure": unit_of_measure.strip(),
        "lowStockThreshold": low_stock_threshold if type_ == "supply" else None,
        "lowStockManualFlag": False, "lowStockNotifiedAt": None,
        "defaultServiceIntervalDays": default_service_interval_days if is_equipment else None,
        "units": units, "isArchived": False, "createdAt": now, "updatedAt": now,
    }


def build_task_doc(task_id: str, equipment_id: str, unit_number: int, name: str, how_to: str, sort_order: int,
                   active: bool, type_: str, interval_hours: Optional[float], interval_days: Optional[int],
                   first_due_hours: Optional[float], done_by: str, pause_off_season: bool, parts: list[dict],
                   created_at: datetime, updated_at: datetime) -> dict:
    """ServiceTask.toMap"""
    return {
        "id": task_id, "equipmentId": equipment_id, "unitNumber": unit_number, "name": name.strip(),
        "howTo": how_to.strip(), "sortOrder": sort_order, "active": active, "type": type_,
        "intervalHours": interval_hours, "intervalDays": interval_days, "firstDueHours": first_due_hours,
        "doneBy": done_by, "pauseOffSeason": pause_off_season, "parts": parts,
        "createdAt": created_at, "updatedAt": updated_at,
    }


def build_meter_docs(equipment_id: str, unit_number: int, hours: float, previous: Optional[float],
                     correction: bool, role: str, actor_id: str, actor_name: str, reading_id: str,
                     now: Optional[datetime] = None) -> tuple[dict, dict]:
    """(MeterReading.toMap, EquipmentMeter.toMap)"""
    now = now or _now()
    reading = {
        "id": reading_id, "equipmentId": equipment_id, "unitNumber": unit_number, "hours": hours,
        "previousHours": previous, "correction": bool(previous is not None and hours < previous and correction),
        "at": now, "recordedByRole": role, "recordedById": actor_id, "recordedByName": actor_name,
    }
    meter = {
        "equipmentId": equipment_id, "unitNumber": unit_number, "hours": hours, "updatedAt": now,
        "updatedByRole": role, "updatedById": actor_id, "updatedByName": actor_name, "readingId": reading_id,
    }
    return reading, meter


# ---------- tools: hours ----------

def _write_hours(equipment_id: str, unit_number: int, hours: float, correction: bool) -> dict:
    previous_doc = _meter(equipment_id, unit_number)
    previous = previous_doc.get("hours") if previous_doc else None
    previous = float(previous) if isinstance(previous, (int, float)) and not isinstance(previous, bool) else None
    error = due.validate_meter_reading(previous, hours, True, correction)
    if error:
        raise AnchorDataError(error)
    reading_id = _new_id("meter_readings")
    reading, meter = build_meter_docs(equipment_id, unit_number, hours, previous, correction, ACTOR_ROLE,
                                      ACTOR_ID, ACTOR_NAME, reading_id)
    (_Batch().set("meter_readings", reading_id, reading)
     .set("equipment_meters", f"{equipment_id}_{unit_number}", meter).commit())
    return reading


def update_equipment_hours(equipment_id: str, unit_number: int, hours: float, correction: bool = False) -> dict:
    eq = _equipment_or_error(equipment_id, for_write=True)
    unit_number = _unit_number(unit_number)
    unit = _unit_or_error(eq, unit_number)
    if unit.get("meterType") != "hours":
        raise AnchorDataError("This unit has no hour meter. Turn one on first with "
                              "update_equipment_details(meter_type='hours').")
    reading = _write_hours(_str(equipment_id), unit_number, _meter_hours(hours), bool(correction))
    sync_unit_service_dates(_str(equipment_id), unit_number)
    return {"equipment": _str(eq.get("name")), "unitNumber": unit_number, "hours": reading["hours"],
            "previousHours": reading["previousHours"], "correction": reading["correction"],
            "readingId": reading["id"], "unit": _unit_summary(_str(equipment_id), unit_number)}


def _unit_summary(equipment_id: str, unit_number: int) -> dict:
    """the unit's due rows after a write (due items only)"""
    for row in service_summary(equipment_id):
        if row["unitNumber"] == unit_number:
            row.pop("plan", None)
            return row
    return {}


# ---------- tools: service records ----------

def _flag_from_service(equipment_id: str, unit_number: int, record_id: str, task_id: str, note: str) -> str:
    """BrokenReportService.flagFromService, as the owner"""
    open_reports = [r for r in _where("broken_reports", "equipmentId", equipment_id)
                    if r.get("unitNumber") == unit_number and r.get("status") == "open"]
    tag = f"{record_id}/{task_id}"
    if open_reports:
        report = open_reports[0]
        flags = [f for f in report.get("serviceFlags") or [] if isinstance(f, str)]
        is_own = report.get("serviceRecordId") == record_id and report.get("serviceTaskId") == task_id
        if not is_own and tag not in flags:
            existing = _str(report.get("note"))
            _set("broken_reports", _str(report.get("id")), {
                "note": note.strip() if not existing else f"{existing}\n\n{note.strip()}",
                "serviceFlags": [*flags, tag],
            }, merge=True)
        return _str(report.get("id"))
    report_id = _new_id("broken_reports")
    _set("broken_reports", report_id, {
        "id": report_id, "equipmentId": equipment_id, "unitNumber": unit_number, "note": note.strip(),
        "reportedByEmployeeId": ACTOR_ID, "reportedByEmployeeName": ACTOR_NAME, "reportedAt": _now(),
        "status": "open", "resolvedAt": None, "resolvedNote": "", "repairAttempts": [],
        "serviceRecordId": record_id, "serviceTaskId": task_id,
    })
    _update_unit(equipment_id, unit_number, {"status": "broken", "currentBrokenReportId": report_id})
    return report_id


def create_service_record(equipment_id: str, unit_number: int, results: Any, hours: Any = None,
                          notes: str = "", parts_used: Any = None, cost: Any = None,
                          serviced_date: Optional[str] = None) -> dict:
    eq = _equipment_or_error(equipment_id, for_write=True)
    equipment_id = _str(equipment_id)
    unit_number = _unit_number(unit_number)
    unit = _unit_or_error(eq, unit_number)

    if _get("service_sessions", f"{equipment_id}_{unit_number}") is not None:
        raise AnchorDataError("A service is in progress on this unit in the app. Ask the owner to finish "
                              "or discard it there first, then log this.")
    if not isinstance(results, list) or not results:
        raise AnchorDataError("Give at least one task result: [{task_id, result, note?}].")
    plan = {_str(t.get("id")): t for t in _tasks_for(equipment_id, unit_number) if t.get("active", True)}
    if not plan:
        raise AnchorDataError("This unit has no active service plan yet. Add tasks with upsert_service_task.")

    task_results, seen = [], set()
    for r in results:
        if not isinstance(r, dict):
            raise AnchorDataError("Each result must be an object: {task_id, result, note?}.")
        task_id = _str(r.get("task_id", r.get("taskId")))
        result = _str(r.get("result"))
        if task_id not in plan:
            raise AnchorDataError(f"Task {task_id!r} isn't an active task in this unit's plan. "
                                  "See list_due_service for task ids.")
        if task_id in seen:
            raise AnchorDataError(f"Task {task_id!r} appears twice.")
        if result not in due.Result.ALL:
            raise AnchorDataError(f"result must be one of {', '.join(due.Result.ALL)}.")
        seen.add(task_id)
        task_results.append({"taskId": task_id, "taskName": _str(plan[task_id].get("name")), "result": result,
                             "note": _text(r.get("note"), "A task note", 1000).strip(), "photoUrls": []})

    meter_hours = None
    if hours is not None:
        if unit.get("meterType") != "hours":
            raise AnchorDataError("This unit has no hour meter, so hours can't be recorded.")
        meter_hours = _meter_hours(hours)
        previous = (_meter(equipment_id, unit_number) or {}).get("hours")
        error = due.validate_meter_reading(
            float(previous) if isinstance(previous, (int, float)) and not isinstance(previous, bool) else None,
            meter_hours, True, False)
        if error:
            raise AnchorDataError(error + " (To correct the meter, use update_equipment_hours with "
                                          "correction=true first.)")

    parts = []
    for p in parts_used or []:
        if not isinstance(p, dict) or not _str(p.get("name")):
            raise AnchorDataError("Every part used needs a name.")
        qty = _number(p.get("quantity", p.get("qty")), "A part quantity", minimum=0)
        parts.append({"name": _text(p.get("name"), "A part name", 200).strip(),
                      "number": _text(p.get("number"), "A part number", 100).strip(), "quantity": qty})
    cost_value = _number(cost, "cost", minimum=0, maximum=1_000_000)

    now = _now()
    when = now
    if serviced_date:
        day = data.parse_day(serviced_date)
        if day > due.today():
            raise AnchorDataError("serviced_date can't be in the future.")
        when = datetime.combine(day, time(12, 0), tzinfo=BUSINESS_TZ)

    record_id = _new_id("service_records")
    broken_ids: list[str] = []
    for r in task_results:
        if r["result"] != due.Result.NEEDS_ATTENTION:
            continue
        found = (f"Found in service: {r['taskName']}" if not r["note"]
                 else f"Found in service: {r['taskName']}. {r['note']}")
        report_id = _flag_from_service(equipment_id, unit_number, record_id, r["taskId"], found)
        if report_id not in broken_ids:
            broken_ids.append(report_id)

    _set("service_records", record_id, {
        "id": record_id, "equipmentId": equipment_id, "unitNumber": unit_number, "servicedDate": when,
        "note": _text(notes, "notes", 2000).strip(), "nextServiceMode": "plan",
        "nextServiceExplicitDate": None, "nextServiceIntervalDays": None, "nextServiceDueDate": None,
        "recordedByRole": ACTOR_ROLE, "recordedById": ACTOR_ID, "recordedByName": ACTOR_NAME, "createdAt": now,
        "meterHours": meter_hours, "taskResults": task_results, "partsUsed": parts, "cost": cost_value,
        "photoUrls": [], "sessionId": "", "brokenReportIds": broken_ids,
    })

    # the hours go on the meter unless it already shows more
    meter_updated = False
    if meter_hours is not None:
        current = (_meter(equipment_id, unit_number) or {}).get("hours")
        if current is None or meter_hours > current:
            _write_hours(equipment_id, unit_number, meter_hours, False)
            meter_updated = True

    sync_unit_service_dates(equipment_id, unit_number)
    return {
        "recordId": record_id, "equipment": _str(eq.get("name")), "unitNumber": unit_number,
        "tasksLogged": len(task_results), "brokenReportIds": broken_ids, "meterUpdated": meter_updated,
        "unit": _unit_summary(equipment_id, unit_number),
        "note": ("Tasks you didn't include stay due. " +
                 ("A problem was flagged: the unit now shows broken in the app." if broken_ids else "")).strip(),
    }


# ---------- tools: equipment ----------

def _detail_args(**fields: Any) -> dict:
    """snake_case detail args -> camelCase unit fields (only the ones given)"""
    out = {}
    for arg, key in _UNIT_DETAIL_FIELDS.items():
        if fields.get(arg) is not None:
            out[key] = _text(fields[arg], arg, 200).strip()
    return out


def _meter_type(value: Any) -> Optional[str]:
    if value is None:
        return None
    if value not in METER_TYPES:
        raise AnchorDataError("meter_type must be 'hours' or 'none'.")
    return value


def create_equipment(name: str, type: str = "equipment", quantity: int = 1, unit_of_measure: str = "",
                     low_stock_threshold: Optional[int] = None,
                     default_service_interval_days: Optional[int] = None, make: Optional[str] = None,
                     model_name: Optional[str] = None, model_number: Optional[str] = None,
                     serial_number: Optional[str] = None, engine_model: Optional[str] = None,
                     engine_spec: Optional[str] = None, engine_serial: Optional[str] = None,
                     meter_type: Optional[str] = None) -> dict:
    name = _text(name, "name", 200).strip()
    if not name:
        raise AnchorDataError("Give the equipment a name.")
    if type not in ("equipment", "supply"):
        raise AnchorDataError("type must be 'equipment' or 'supply'.")
    if isinstance(quantity, bool) or not isinstance(quantity, int):
        raise AnchorDataError("quantity must be a whole number.")
    if quantity < (1 if type == "equipment" else 0) or quantity > (MAX_UNITS if type == "equipment" else 100000):
        raise AnchorDataError("quantity is out of range (equipment: 1 to 100 units).")
    for label, value in (("low_stock_threshold", low_stock_threshold),
                         ("default_service_interval_days", default_service_interval_days)):
        if value is not None and (isinstance(value, bool) or not isinstance(value, int) or value < 1):
            raise AnchorDataError(f"{label} must be a whole number, 1 or more.")
    details = _detail_args(make=make, model_name=model_name, model_number=model_number,
                           serial_number=serial_number, engine_model=engine_model, engine_spec=engine_spec,
                           engine_serial=engine_serial)
    mt = _meter_type(meter_type)
    if mt:
        details["meterType"] = mt
    if details and type == "supply":
        raise AnchorDataError("Supplies have no units, so they take no unit details.")
    if details and quantity != 1:
        raise AnchorDataError("Unit details and meter_type go on a single-unit item. Create it with "
                              "quantity 1, or set details per unit later with update_equipment_details.")
    for existing in _all("equipment"):
        if not existing.get("isArchived") and _str(existing.get("name")).lower() == name.lower():
            raise AnchorDataError(f"There is already an item called {_str(existing.get('name'))!r} "
                                  f"(id {_str(existing.get('id'))}). Use update_equipment_details to change it.")
    equipment_id = _new_id("equipment")
    doc = build_equipment_doc(equipment_id, name, type, quantity, unit_of_measure,
                              low_stock_threshold, default_service_interval_days, details or None)
    _set("equipment", equipment_id, doc)
    return {"id": equipment_id, "name": doc["name"], "type": type, "quantity": quantity,
            "units": [{"unitNumber": u["unitNumber"], "meterType": u["meterType"]} for u in doc["units"]],
            "note": "No photos yet; the owner can add them in the app."}


def update_equipment_details(equipment_id: str, unit_number: int = 1, make: Optional[str] = None,
                             model_name: Optional[str] = None, model_number: Optional[str] = None,
                             serial_number: Optional[str] = None, engine_model: Optional[str] = None,
                             engine_spec: Optional[str] = None, engine_serial: Optional[str] = None,
                             meter_type: Optional[str] = None, name: Optional[str] = None) -> dict:
    eq = _equipment_or_error(equipment_id, for_write=True)
    equipment_id = _str(equipment_id)
    unit_number = _unit_number(unit_number)
    _unit_or_error(eq, unit_number)
    changes = _detail_args(make=make, model_name=model_name, model_number=model_number,
                           serial_number=serial_number, engine_model=engine_model, engine_spec=engine_spec,
                           engine_serial=engine_serial)
    mt = _meter_type(meter_type)
    if mt:
        changes["meterType"] = mt
    new_name = None
    if name is not None:
        new_name = _text(name, "name", 200).strip()
        if not new_name:
            raise AnchorDataError("The name can't be blank.")
    if not changes and new_name is None:
        raise AnchorDataError("Nothing to change: pass at least one detail, meter_type or name.")
    if changes:
        _update_unit(equipment_id, unit_number, changes)
    if new_name is not None:
        _set("equipment", equipment_id, {"name": new_name, "updatedAt": _now()}, merge=True)
    doc = _get("equipment", equipment_id) or {}
    unit = _unit_or_error(doc, unit_number)
    return {"id": equipment_id, "name": _str(doc.get("name")), "unitNumber": unit_number,
            "details": {key: _str(unit.get(key)) or None for key in _UNIT_DETAIL_FIELDS.values()},
            "meterType": "hours" if unit.get("meterType") == "hours" else "none"}


# ---------- tools: plan tasks ----------

_UNSET = object()


def upsert_service_task(equipment_id: str, unit_number: int, name: Optional[str] = None,
                        task_id: Optional[str] = None, how_to: Optional[str] = None,
                        type: Optional[str] = None, interval_hours: Optional[float] = None,
                        interval_days: Optional[int] = None, first_due_hours: Optional[float] = None,
                        done_by: Optional[str] = None, pause_off_season: Optional[bool] = None,
                        active: Optional[bool] = None, sort_order: Optional[int] = None,
                        parts: Any = None) -> dict:
    """create (no task_id) or update (task_id) one task. On update only the
    fields you pass change; interval_hours/interval_days/first_due_hours = 0
    clears that field; parts=[] clears the parts."""
    eq = _equipment_or_error(equipment_id, for_write=True)
    equipment_id = _str(equipment_id)
    unit_number = _unit_number(unit_number)
    _unit_or_error(eq, unit_number)

    existing = None
    if task_id:
        existing = _get("equipment_service_tasks", task_id)
        if existing is None or existing.get("equipmentId") != equipment_id or existing.get("unitNumber") != unit_number:
            raise AnchorDataError(f"No task {task_id!r} on this unit. See list_due_service (include_ok=true) "
                                  "for task ids.")
        base = due.task_from_doc(existing | {"id": task_id})
    else:
        if not _str(name):
            raise AnchorDataError("Give the task a name.")
        base = due.ServiceTask(id="", name="")

    def cleared(value: Any, label: str, minimum: float = 0) -> Any:
        number = _number(value, label, minimum=minimum)
        return _UNSET if number is None else (None if number == 0 else number)

    new_hours = cleared(interval_hours, "interval_hours")
    new_days = cleared(interval_days, "interval_days")
    new_first = cleared(first_due_hours, "first_due_hours")
    if interval_days is not None and (isinstance(interval_days, bool) or not float(interval_days).is_integer()):
        raise AnchorDataError("interval_days must be a whole number of days.")
    task_type = base.type if type is None else type
    if task_type not in due.TaskType.ALL:
        raise AnchorDataError(f"type must be one of {', '.join(due.TaskType.ALL)}.")
    who = base.done_by if done_by is None else done_by
    if who not in ("us", "dealer"):
        raise AnchorDataError("done_by must be 'us' or 'dealer'.")
    if sort_order is not None and (isinstance(sort_order, bool) or not isinstance(sort_order, int)):
        raise AnchorDataError("sort_order must be a whole number.")

    final_name = _text(name, "name", 200).strip() if name is not None else base.name
    final_hours = base.interval_hours if new_hours is _UNSET else new_hours
    final_days = base.interval_days if new_days is _UNSET else (None if new_days is None else int(new_days))
    final_first = base.first_due_hours if new_first is _UNSET else new_first
    final_parts = ([{"name": p.name, "number": p.number, "quantity": p.quantity, "kitNumber": p.kit_number,
                     "onlyIfWorn": p.only_if_worn} for p in base.parts] if parts is None else parse_parts(parts))
    error = due.validate_task(final_name, final_hours, final_days, final_first, [
        due.ServicePartSpec(p["name"], p["number"], p["quantity"], p["kitNumber"], p["onlyIfWorn"])
        for p in final_parts])
    if error:
        raise AnchorDataError(error)

    now = _now()
    if existing:
        final_id = task_id
        order = existing.get("sortOrder") if sort_order is None else sort_order
        created = existing.get("createdAt") or now
    else:
        final_id = _new_id("equipment_service_tasks")
        siblings = _tasks_for(equipment_id, unit_number)
        order = (max((t.get("sortOrder") or 0 for t in siblings), default=0) + 10) if sort_order is None else sort_order
        created = now
        for t in siblings:
            if _str(t.get("name")).lower() == final_name.lower():
                raise AnchorDataError(f"This unit already has a task called {final_name!r} "
                                      f"(id {_str(t.get('id'))}). Pass task_id to change it.")
    doc = build_task_doc(
        final_id, equipment_id, unit_number, final_name,
        base.how_to if how_to is None else _text(how_to, "how_to", 4000),
        order or 0, base.active if active is None else bool(active), task_type, final_hours, final_days,
        final_first, who, base.pause_off_season if pause_off_season is None else bool(pause_off_season),
        final_parts, created, now)
    _set("equipment_service_tasks", final_id, doc)
    sync_unit_service_dates(equipment_id, unit_number)

    unit = evaluate(_unit_or_error(_get("equipment", equipment_id) or {}, unit_number),
                    _tasks_for(equipment_id, unit_number), _where("service_records", "equipmentId", equipment_id),
                    _meter(equipment_id, unit_number), season())
    this = next(((t, d) for t, d in unit.tasks if t.id == final_id), None)
    return {"created": existing is None, "task": _task_out(doc),
            "due": _task_due_out(*this) if this else None, "unitStatus": unit.status}
