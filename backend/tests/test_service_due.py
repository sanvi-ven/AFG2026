"""Runs the shared table backend/tests/service_due_cases.json against the
Python mirror (app/services/equipment_service_due.py). The Dart test,
frontend/test/service_due_test.dart, runs the same table.

Run: backend/.venv/bin/python backend/tests/test_service_due.py
"""

import json
import sys
from datetime import date
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from app.services import equipment_service_due as due  # noqa: E402

TABLE = json.loads((Path(__file__).parent / "service_due_cases.json").read_text())
SEASON = due.ServiceSeason.parse(*TABLE["season"])
failures = 0


def day(value):
    return date.fromisoformat(value) if value else None


def check(name: str, ok: bool, detail: str = "") -> None:
    global failures
    if ok:
        print(f"PASS {name}")
    else:
        failures += 1
        print(f"FAIL {name} {detail}")


for c in TABLE["tasks"]:
    t = c["task"]
    task = due.ServiceTask(
        id="t", name="task", type=t.get("type", "service"),
        interval_hours=t.get("intervalHours"), interval_days=t.get("intervalDays"),
        first_due_hours=t.get("firstDueHours"), pause_off_season=t.get("pauseOffSeason", False))
    last = c["lastDone"]
    got = due.evaluate_task(
        task, due.ServiceDone(day(last["date"]), last["hours"]) if last else None,
        c["currentHours"], day(c["today"]), SEASON)
    e = c["expect"]
    ok = (got.status == e["status"] and got.next_due_hours == e["nextDueHours"]
          and got.next_due_date == day(e["nextDueDate"]) and got.paused == e["paused"])
    check(f"task: {c['name']}", ok, f"got {got} expected {e}")

for c in TABLE["lastDone"]:
    records = [{"date": day(r["date"]), "hours": r["hours"], "results": r["results"]} for r in c["records"]]
    got = due.last_service_done(c["taskId"], records)
    e = c["expect"]
    ok = got is None if e is None else (got is not None and got.date == day(e["date"]) and got.hours == e["hours"])
    check(f"lastDone: {c['name']}", ok, f"got {got} expected {e}")

for c in TABLE["readings"]:
    error = due.validate_meter_reading(c["previous"], c["new"], c["isOwner"], c["correction"])
    check(f"reading: {c['name']}", (error is None) == c["ok"], f"error={error!r}")

for c in TABLE["stale"]:
    got = due.evaluate_unit([], {}, c["hasMeter"], 100, day(c["updatedAt"]), day(c["today"]), SEASON)
    check(f"stale: {c['name']}", got.hours_stale == c["expect"])


# the unit-level cases from frontend/test/service_due_test.dart
def task(id_, order, hours=None, days=None, type_="service", active=True):
    return due.ServiceTask(id=id_, name=id_, sort_order=order, type=type_, interval_hours=hours,
                           interval_days=days, active=active)


u = due.evaluate_unit(
    [task("oil", 10, hours=50), task("battery", 20, days=365), task("baseline", 30, type_="baseline_only"),
     task("never", 40, hours=100)],
    {"oil": due.ServiceDone(date(2027, 4, 1), 600), "battery": due.ServiceDone(date(2027, 4, 1))},
    True, 660, date(2027, 5, 1), date(2027, 5, 1), SEASON)
check("unit: worst status first, legacy next date is today when overdue by hours",
      u.status == "overdue" and [r[0].id for r in u.tasks] == ["oil", "never", "battery", "baseline"]
      and u.next_task[0].id == "oil" and u.next_service_due_date == date(2027, 5, 1))

u = due.evaluate_unit(
    [task("battery", 10, days=365), task("belt", 20, days=30), task("off", 0, days=1, active=False)],
    {"battery": due.ServiceDone(date(2027, 4, 1)), "belt": due.ServiceDone(date(2027, 4, 1)),
     "off": due.ServiceDone(date(2020, 1, 1))},
    False, None, None, date(2027, 4, 2), SEASON)
check("unit: inactive left out, next date is the earliest by days",
      u.status == "ok" and len(u.tasks) == 2 and u.next_service_due_date == date(2027, 5, 1))

check("season: contains ends and wraps",
      SEASON.contains(date(2027, 3, 15)) and SEASON.contains(date(2027, 12, 15))
      and not SEASON.contains(date(2027, 12, 16)) and not SEASON.contains(date(2027, 3, 14))
      and due.ServiceSeason.parse("11-01", "02-01").contains(date(2027, 1, 15))
      and due.ServiceSeason.parse("bad", None).start_month == 3)

check("validate_task", due.validate_task("", None, None, None, []) == "Give the task a name."
      and due.validate_task("x", 0, None, None, []) == "The hour interval must be more than 0."
      and due.validate_task("x", 50, 30, None, []) is None)

if failures:
    print(f"{failures} FAILED")
    sys.exit(1)
print("all passed")
