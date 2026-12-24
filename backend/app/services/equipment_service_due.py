"""What's due on a piece of equipment: a faithful Python mirror of
frontend/lib/models/service_due.dart.

Nothing here is stored. It's worked out from the unit's plan (ServiceTask),
the unit's service records (reduced to ServiceDone entries) and its hour
meter. The app and these MCP tools must agree to the day, so both are tested
against the same table, backend/tests/service_due_cases.json: change the Dart
file, this file and that table together.

Dates are calendar days (datetime.date, no time of day). "Today" is the
business's today (America/New_York); see today().
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from datetime import date, datetime, timedelta
from typing import Any, Iterable, Optional

from app.services.anchor_data_service import BUSINESS_TZ


class DueStatus:
    OVERDUE = "overdue"
    DUE_SOON = "due_soon"
    NEEDS_BASELINE = "needs_baseline"
    OK = "ok"
    # baseline-only tasks, and tasks with no interval once they've been done
    NOT_SCHEDULED = "not_scheduled"

    ORDER = [OVERDUE, DUE_SOON, NEEDS_BASELINE, OK, NOT_SCHEDULED]

    @classmethod
    def rank(cls, status: str) -> int:
        return cls.ORDER.index(status) if status in cls.ORDER else len(cls.ORDER)


class TaskType:
    SERVICE = "service"
    INSPECT = "inspect"
    BASELINE_ONLY = "baseline_only"
    ALL = [SERVICE, INSPECT, BASELINE_ONLY]


class Result:
    DONE = "done"
    INSPECTED_OK = "inspected_ok"
    NEEDS_ATTENTION = "needs_attention"
    ALL = [DONE, INSPECTED_OK, NEEDS_ATTENTION]
    # results that count as the task having been done (reset its clock)
    RESETS = [DONE, INSPECTED_OK]


DUE_SOON_HOURS = 10.0
DUE_SOON_DAYS = 14
# hours older than this during the season show "update hours"
HOURS_STALE_DAYS = 30


def today() -> date:
    return datetime.now(BUSINESS_TZ).date()


def to_day(value: Any) -> Optional[date]:
    """a Firestore timestamp / datetime / ISO string -> the business-local calendar day"""
    if value is None:
        return None
    if isinstance(value, datetime):
        dt = value if value.tzinfo else value.replace(tzinfo=BUSINESS_TZ)
        return dt.astimezone(BUSINESS_TZ).date()
    if isinstance(value, date):
        return value
    if isinstance(value, str) and value.strip():
        text = value.strip()
        try:
            return to_day(datetime.fromisoformat(text.replace("Z", "+00:00")))
        except ValueError:
            return None
    return None


@dataclass(frozen=True)
class ServiceSeason:
    start_month: int = 3
    start_day: int = 15
    end_month: int = 12
    end_day: int = 15

    @classmethod
    def parse(cls, start: Optional[str], end: Optional[str]) -> "ServiceSeason":
        def md(text: Optional[str]) -> Optional[tuple[int, int]]:
            m = re.fullmatch(r"(\d{1,2})-(\d{1,2})", (text or "").strip())
            if not m:
                return None
            month, day = int(m.group(1)), int(m.group(2))
            if month < 1 or month > 12 or day < 1 or day > 31:
                return None
            return month, day

        a = md(start) or (3, 15)
        b = md(end) or (12, 15)
        return cls(a[0], a[1], b[0], b[1])

    def contains(self, day: date) -> bool:
        """end days included; a season that wraps the new year is handled"""
        v = day.month * 100 + day.day
        s = self.start_month * 100 + self.start_day
        e = self.end_month * 100 + self.end_day
        return (s <= v <= e) if s <= e else (v >= s or v <= e)


@dataclass(frozen=True)
class ServiceDone:
    date: date
    hours: Optional[float] = None


@dataclass(frozen=True)
class ServicePartSpec:
    name: str
    number: str = ""
    quantity: Optional[float] = None
    kit_number: str = ""
    only_if_worn: bool = False


@dataclass(frozen=True)
class ServiceTask:
    id: str
    name: str = "task"
    type: str = TaskType.SERVICE
    interval_hours: Optional[float] = None
    interval_days: Optional[int] = None
    first_due_hours: Optional[float] = None
    pause_off_season: bool = False
    sort_order: int = 0
    active: bool = True
    done_by: str = "us"
    how_to: str = ""
    parts: tuple = ()

    @property
    def is_baseline_only(self) -> bool:
        return self.type == TaskType.BASELINE_ONLY


def _num(value: Any) -> Optional[float]:
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def _int(value: Any) -> Optional[int]:
    return int(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def task_from_doc(doc: dict) -> ServiceTask:
    """ServiceTask.fromMap"""
    parts = tuple(
        ServicePartSpec(
            name=str(p.get("name") or "").strip(), number=str(p.get("number") or "").strip(),
            quantity=_num(p.get("quantity")), kit_number=str(p.get("kitNumber") or "").strip(),
            only_if_worn=bool(p.get("onlyIfWorn", False)))
        for p in (doc.get("parts") or []) if isinstance(p, dict))
    return ServiceTask(
        id=str(doc.get("id") or "").strip(),
        name=str(doc.get("name") or "").strip(),
        type=doc.get("type") if doc.get("type") in TaskType.ALL else TaskType.SERVICE,
        interval_hours=_num(doc.get("intervalHours")),
        interval_days=_int(doc.get("intervalDays")),
        first_due_hours=_num(doc.get("firstDueHours")),
        pause_off_season=bool(doc.get("pauseOffSeason", False)),
        sort_order=_int(doc.get("sortOrder")) or 0,
        active=doc.get("active") if isinstance(doc.get("active"), bool) else True,
        done_by="dealer" if doc.get("doneBy") == "dealer" else "us",
        how_to=str(doc.get("howTo") or "").strip(),
        parts=parts,
    )


@dataclass(frozen=True)
class TaskDue:
    status: str
    next_due_hours: Optional[float] = None
    next_due_date: Optional[date] = None
    last_done: Optional[ServiceDone] = None
    paused: bool = False
    reason: str = ""

    @property
    def is_due(self) -> bool:
        return self.status in (DueStatus.OVERDUE, DueStatus.DUE_SOON)


def last_service_done(task_id: str, records: Iterable[dict]) -> Optional[ServiceDone]:
    """the newest time task_id was marked done or inspected OK across a unit's
    records. Each record is {"date": date, "hours": float|None, "results":
    {taskId: result}}. needs_attention doesn't count: the task stays due."""
    best: Optional[ServiceDone] = None
    for r in records:
        result = (r.get("results") or {}).get(task_id)
        if result is None or result not in Result.RESETS:
            continue
        day = to_day(r["date"])
        hours = r.get("hours")
        if (best is None or day > best.date
                or (day == best.date and (hours if hours is not None else -1)
                    > (best.hours if best.hours is not None else -1))):
            best = ServiceDone(date=day, hours=hours)
    return best


def evaluate_task(task: ServiceTask, last_done: Optional[ServiceDone], current_hours: Optional[float],
                  today_: date, season: ServiceSeason) -> TaskDue:
    """one task's status (see service_due.dart for the rules)"""
    day = today_
    if task.is_baseline_only:
        return TaskDue(DueStatus.NOT_SCHEDULED, last_done=last_done, reason="Baseline only")

    next_hours: Optional[float] = None
    next_date: Optional[date] = None
    if last_done is None:
        if task.first_due_hours is None:
            return TaskDue(DueStatus.NEEDS_BASELINE, reason="Never logged")
        next_hours = task.first_due_hours
    else:
        if task.interval_hours is not None and last_done.hours is not None:
            next_hours = last_done.hours + task.interval_hours
        if task.interval_days is not None:
            next_date = last_done.date + timedelta(days=task.interval_days)
        if task.interval_hours is None and task.interval_days is None:
            return TaskDue(DueStatus.NOT_SCHEDULED, last_done=last_done, reason="No interval set")

    # an hours-only task last done with no hour reading has nothing to count
    # from: treat it like a fresh baseline so it doesn't sit "OK" forever
    if next_hours is None and next_date is None:
        return TaskDue(DueStatus.NEEDS_BASELINE, last_done=last_done, reason="Last done without hours")

    paused = task.pause_off_season and next_date is not None and not season.contains(day)
    date_counts = next_date is not None and not paused
    hours_count = next_hours is not None and current_hours is not None

    status = DueStatus.OK
    if (hours_count and current_hours >= next_hours) or (date_counts and not day < next_date):
        status = DueStatus.OVERDUE
    elif ((hours_count and next_hours - current_hours <= DUE_SOON_HOURS)
          or (date_counts and (next_date - day).days <= DUE_SOON_DAYS)):
        status = DueStatus.DUE_SOON

    if paused:
        reason = "Paused for winter"
    elif next_hours is not None and current_hours is None:
        reason = "Enter hours to check"
    else:
        reason = ""
    return TaskDue(status, next_hours, next_date, last_done, paused, reason)


@dataclass(frozen=True)
class UnitDue:
    status: str
    tasks: list  # [(ServiceTask, TaskDue)], most urgent first, then plan order
    next_task: Optional[tuple] = None
    hours_stale: bool = False
    # mirrors the unit's legacy nextServiceDueDate: the earliest date a task is
    # due by days, or today when something is overdue by hours
    next_service_due_date: Optional[date] = None
    # mirrors the unit's legacy lastServiceDate: the newest record date
    last_service_date: Optional[date] = None


def evaluate_unit(tasks: list, last_done_by_task: dict, has_hour_meter: bool,
                  current_hours: Optional[float], hours_updated_at: Optional[date],
                  today_: date, season: ServiceSeason,
                  last_record_date: Optional[date] = None) -> UnitDue:
    day = today_
    rows = [(t, evaluate_task(t, last_done_by_task.get(t.id), current_hours, day, season))
            for t in tasks if t.active]
    rows.sort(key=lambda r: (DueStatus.rank(r[1].status), r[0].sort_order))

    status = rows[0][1].status if rows else DueStatus.NOT_SCHEDULED

    next_date: Optional[date] = None
    for _, due in rows:
        if (due.status == DueStatus.OVERDUE and due.next_due_hours is not None
                and current_hours is not None and current_hours >= due.next_due_hours):
            next_date = day
            break
        d = None if due.paused else due.next_due_date
        if d is not None and (next_date is None or d < next_date):
            next_date = d

    updated = to_day(hours_updated_at)
    stale = has_hour_meter and season.contains(day) and (
        updated is None or (day - updated).days > HOURS_STALE_DAYS)

    nxt = [r for r in rows if r[1].status != DueStatus.NOT_SCHEDULED]
    return UnitDue(status=status, tasks=rows, next_task=nxt[0] if nxt else None, hours_stale=stale,
                   next_service_due_date=next_date, last_service_date=to_day(last_record_date))


def format_hours(hours: float) -> str:
    text = f"{hours:.0f}" if hours == round(hours) else f"{hours:.1f}"
    return f"{text} h"


def validate_meter_reading(previous_hours: Optional[float], new_hours: float, is_owner: bool,
                           correction: bool) -> Optional[str]:
    """an error message, or None if the reading is fine. A reading lower than
    the last is refused for crew, and needs the owner to confirm a correction."""
    if new_hours != new_hours or new_hours < 0:
        return "Enter the hours on the meter."
    if new_hours > 100000:
        return "That's more hours than a meter shows."
    if previous_hours is not None and new_hours < previous_hours:
        if not is_owner:
            return (f"Hours can't go below the last reading ({format_hours(previous_hours)}). "
                    "Ask the owner to correct it.")
        if not correction:
            return (f"That is lower than the last reading ({format_hours(previous_hours)}). "
                    "Confirm it is a correction.")
    return None


def validate_task(name: str, interval_hours: Optional[float], interval_days: Optional[int],
                  first_due_hours: Optional[float], parts: Iterable[ServicePartSpec]) -> Optional[str]:
    """EquipmentServiceTaskService.validate"""
    if not (name or "").strip():
        return "Give the task a name."
    if interval_hours is not None and interval_hours <= 0:
        return "The hour interval must be more than 0."
    if interval_days is not None and interval_days <= 0:
        return "The day interval must be more than 0."
    if first_due_hours is not None and first_due_hours <= 0:
        return "First-due hours must be more than 0."
    for p in parts:
        if not p.name.strip():
            return "Every part needs a name."
        if p.quantity is not None and p.quantity <= 0:
            return "Part quantities must be more than 0."
    return None
