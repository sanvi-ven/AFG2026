"""Exercises the equipment-service MCP tools (app/services/assistant_equipment_service.py)
against the in-memory mock Firestore. Nothing touches a real database.

Run: backend/.venv/bin/python backend/tests/test_assistant_equipment.py
"""

import os
import sys
from pathlib import Path

os.environ["USE_MOCK_FIRESTORE"] = "true"
os.environ.pop("GOOGLE_SERVICE_ACCOUNT_JSON_BASE64", None)
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from app.repositories.firestore_repository import FirestoreRepository  # noqa: E402
from app.services import assistant_equipment_service as svc  # noqa: E402
from app.services import assistant_ops_service as ops  # noqa: E402
from app.services.anchor_data_service import AnchorDataError  # noqa: E402

store = FirestoreRepository._memory_store
failures = 0


def check(name: str, ok: bool, detail: str = "") -> None:
    global failures
    if ok:
        print(f"PASS {name}")
    else:
        failures += 1
        print(f"FAIL {name} {detail}")


def refused(fn, *args, contains: str = "", **kwargs) -> bool:
    try:
        fn(*args, **kwargs)
    except AnchorDataError as exc:
        return contains.lower() in str(exc).lower()
    return False


def doc(collection: str, doc_id: str) -> dict:
    return store.get(collection, {}).get(doc_id, {})


# an item as it exists today: units without any of the new fields
store["equipment"] = {"eq1": {
    "id": "eq1", "type": "equipment", "name": "Test Mower", "photoUrls": ["x"], "quantity": 1,
    "isArchived": False, "units": [{"unitNumber": 1, "status": "active", "currentBrokenReportId": None,
                                    "lastServiceDate": None, "nextServiceDueDate": None}],
}, "sup1": {"id": "sup1", "type": "supply", "name": "Gas", "quantity": 3, "units": []}}

# ---- details and meter
check("no hour meter yet", refused(svc.update_equipment_hours, "eq1", 1, 100.0, contains="no hour meter"))
out = svc.update_equipment_details("eq1", 1, serial_number=" 24051317 ", make="Hustler", meter_type="hours")
unit = doc("equipment", "eq1")["units"][0]
check("details saved and unit rewritten with every field",
      unit["serialNumber"] == "24051317" and unit["make"] == "Hustler" and unit["meterType"] == "hours"
      and unit["modelName"] == "" and "serviceDueNotifiedAt" in unit and out["meterType"] == "hours")
check("details keep the rest of the item", doc("equipment", "eq1")["photoUrls"] == ["x"])
check("bad meter type refused", refused(svc.update_equipment_details, "eq1", 1, meter_type="miles"))
check("nothing to change refused", refused(svc.update_equipment_details, "eq1", 1, contains="nothing"))
check("supply refused", refused(svc.update_equipment_details, "sup1", 1, make="x", contains="supply"))
check("unknown unit refused", refused(svc.update_equipment_details, "eq1", 2, make="x", contains="no unit"))

# ---- hours
r = svc.update_equipment_hours("eq1", 1, 100.0)
meter = doc("equipment_meters", "eq1_1")
reading = doc("meter_readings", r["readingId"])
check("first reading writes meter + reading in the app's shape",
      meter["hours"] == 100.0 and meter["updatedByRole"] == "owner" and meter["updatedByName"] == "Claude (assistant)"
      and meter["readingId"] == r["readingId"] and reading["previousHours"] is None
      and reading["correction"] is False and reading["recordedById"] == "owner" and reading["id"] == r["readingId"])
check("lower reading refused without correction", refused(svc.update_equipment_hours, "eq1", 1, 90.0, contains="correction"))
check("meter unchanged after refusal", doc("equipment_meters", "eq1_1")["hours"] == 100.0)
check("negative refused", refused(svc.update_equipment_hours, "eq1", 1, -5.0))
r = svc.update_equipment_hours("eq1", 1, 90.0, correction=True)
check("owner correction allowed and flagged",
      doc("meter_readings", r["readingId"])["correction"] is True and doc("equipment_meters", "eq1_1")["hours"] == 90.0)
svc.update_equipment_hours("eq1", 1, 100.0)

# ---- plan tasks
oil = svc.upsert_service_task("eq1", 1, name="Engine oil", interval_hours=50, interval_days=365, how_to="Drain warm.",
                              parts=[{"name": "Oil", "number": "99969", "qty": 3}, {"name": "Filter", "kit": "K-1"}])
battery = svc.upsert_service_task("eq1", 1, name="Battery", interval_days=365, type="service")
final = svc.upsert_service_task("eq1", 1, name="Final run", type="baseline_only")
oil_id, battery_id = oil["task"]["taskId"], battery["task"]["taskId"]
t = doc("equipment_service_tasks", oil_id)
check("task written in ServiceTask.toMap shape",
      t["id"] == oil_id and t["equipmentId"] == "eq1" and t["unitNumber"] == 1 and t["intervalHours"] == 50
      and t["intervalDays"] == 365 and t["firstDueHours"] is None and t["doneBy"] == "us" and t["active"] is True
      and t["parts"][0] == {"name": "Oil", "number": "99969", "quantity": 3.0, "kitNumber": "", "onlyIfWorn": False}
      and t["parts"][1]["kitNumber"] == "K-1" and t["createdAt"] and t["updatedAt"])
check("sort orders count up by 10",
      [doc("equipment_service_tasks", x["task"]["taskId"])["sortOrder"] for x in (oil, battery, final)] == [10, 20, 30])
check("duplicate task name refused", refused(svc.upsert_service_task, "eq1", 1, name="battery", contains="already"))
check("name required for a new task", refused(svc.upsert_service_task, "eq1", 1, contains="name"))
check("bad type refused", refused(svc.upsert_service_task, "eq1", 1, name="x", type="fix"))
check("bad done_by refused", refused(svc.upsert_service_task, "eq1", 1, name="x", done_by="bob"))
check("negative interval refused", refused(svc.upsert_service_task, "eq1", 1, name="x", interval_hours=-1))
check("part without a name refused", refused(svc.upsert_service_task, "eq1", 1, name="x", parts=[{"number": "1"}]))
check("part quantity 0 refused", refused(svc.upsert_service_task, "eq1", 1, name="x", parts=[{"name": "p", "qty": 0}]))
check("task from another unit refused", refused(svc.upsert_service_task, "eq1", 2, task_id=oil_id))
up = svc.upsert_service_task("eq1", 1, task_id=battery_id, interval_days=0, interval_hours=200, first_due_hours=150)
t = doc("equipment_service_tasks", battery_id)
check("update changes only what's passed; 0 clears",
      t["intervalDays"] is None and t["intervalHours"] == 200 and t["firstDueHours"] == 150 and t["name"] == "Battery"
      and t["sortOrder"] == 20 and up["created"] is False)
svc.upsert_service_task("eq1", 1, task_id=battery_id, interval_hours=0, first_due_hours=0, interval_days=365)

# ---- due list
rows = svc.list_due_service()
check("one tracked unit, never-logged tasks need a baseline",
      len(rows) == 1 and rows[0]["status"] == "needs_baseline" and rows[0]["hours"] == 100.0
      and {x["taskId"] for x in rows[0]["tasks"]} == {oil_id, battery_id})
check("unit not tracked when it has no meter or plan", all(r["equipmentId"] != "sup1" for r in rows))

# ---- records
check("unknown task refused", refused(svc.create_service_record, "eq1", 1, [{"task_id": "nope", "result": "done"}], contains="plan"))
check("bad result refused", refused(svc.create_service_record, "eq1", 1, [{"task_id": oil_id, "result": "great"}], contains="result"))
check("duplicate task refused", refused(svc.create_service_record, "eq1", 1,
                                        [{"task_id": oil_id, "result": "done"}, {"task_id": oil_id, "result": "done"}], contains="twice"))
check("future date refused", refused(svc.create_service_record, "eq1", 1, [{"task_id": oil_id, "result": "done"}],
                                     serviced_date="2999-01-01", contains="future"))
check("hours below the meter refused", refused(svc.create_service_record, "eq1", 1, [{"task_id": oil_id, "result": "done"}],
                                               hours=50.0, contains="lower"))
store["service_sessions"] = {"eq1_1": {"equipmentId": "eq1", "unitNumber": 1, "id": "eq1_1"}}
check("refused while a session is open", refused(svc.create_service_record, "eq1", 1,
                                                 [{"task_id": oil_id, "result": "done"}], contains="in progress"))
del store["service_sessions"]

before = len(store.get("service_records", {}))
rec = svc.create_service_record("eq1", 1, [{"task_id": oil_id, "result": "done", "note": "5 qt"}], hours=100.0,
                                notes="  oil change ", parts_used=[{"name": "Oil", "number": "99969", "quantity": 3}], cost=42.5)
r = doc("service_records", rec["recordId"])
check("record written in finishSession shape",
      r["nextServiceMode"] == "plan" and r["meterHours"] == 100.0 and r["recordedByRole"] == "owner"
      and r["recordedByName"] == "Claude (assistant)" and r["note"] == "oil change" and r["cost"] == 42.5
      and r["taskResults"] == [{"taskId": oil_id, "taskName": "Engine oil", "result": "done", "note": "5 qt", "photoUrls": []}]
      and r["partsUsed"] == [{"name": "Oil", "number": "99969", "quantity": 3.0}] and r["brokenReportIds"] == []
      and r["sessionId"] == "" and r["photoUrls"] == [] and r["id"] == rec["recordId"]
      and len(store["service_records"]) == before + 1)
oil_row = next(x for x in svc.list_due_service(include_ok=True)[0]["tasks"] if x["taskId"] == oil_id)
check("oil is now ok, next due at last hours + interval",
      oil_row["status"] == "ok" and oil_row["nextDueHours"] == 150 and oil_row["lastDone"]["hours"] == 100.0)
check("unchecked task stays needing baseline",
      next(x for x in svc.list_due_service()[0]["tasks"] if x["taskId"] == battery_id)["status"] == "needs_baseline")
svc.update_equipment_hours("eq1", 1, 145.0)
check("within 10 hours is due soon",
      next(x for x in svc.list_due_service()[0]["tasks"] if x["taskId"] == oil_id)["status"] == "due_soon")
unit = doc("equipment", "eq1")["units"][0]
check("unit's legacy dates are synced",
      unit["lastServiceDate"] is not None and unit["nextServiceDueDate"] is not None)

# ---- problems become broken reports
rec = svc.create_service_record("eq1", 1, [{"task_id": battery_id, "result": "needs_attention", "note": "weak"}], hours=146.0)
report_id = rec["brokenReportIds"][0]
rep = doc("broken_reports", report_id)
check("needs_attention files a linked broken report and marks the unit broken",
      rep["status"] == "open" and rep["serviceRecordId"] == rec["recordId"] and rep["serviceTaskId"] == battery_id
      and rep["note"] == "Found in service: Battery. weak" and rep["repairAttempts"] == []
      and doc("equipment", "eq1")["units"][0]["status"] == "broken"
      and doc("equipment", "eq1")["units"][0]["currentBrokenReportId"] == report_id)
check("needs_attention doesn't reset the task",
      next(x for x in svc.list_due_service()[0]["tasks"] if x["taskId"] == battery_id)["status"] == "needs_baseline")
check("meter followed the record's higher hours", doc("equipment_meters", "eq1_1")["hours"] == 146.0)
rec2 = svc.create_service_record("eq1", 1, [{"task_id": oil_id, "result": "needs_attention"}])
rep = doc("broken_reports", report_id)
check("a second problem joins the open report",
      rec2["brokenReportIds"] == [report_id] and "Found in service: Engine oil" in rep["note"]
      and rep["serviceFlags"] == [f"{rec2['recordId']}/{oil_id}"]
      and len([b for b in store["broken_reports"].values()]) == 1)

# ---- create_equipment
made = svc.create_equipment("New Trimmer", quantity=1, make="Stihl", serial_number="123", meter_type="hours")
e = doc("equipment", made["id"])
check("create_equipment writes the EquipmentItem shape",
      e["type"] == "equipment" and e["photoUrls"] == [] and e["isArchived"] is False and e["lowStockManualFlag"] is False
      and e["units"][0]["make"] == "Stihl" and e["units"][0]["meterType"] == "hours"
      and e["units"][0]["status"] == "active" and e["createdAt"] == e["updatedAt"] and e["id"] == made["id"])
multi = svc.create_equipment("Blowers", quantity=3)
check("units are numbered 1..quantity", [u["unitNumber"] for u in doc("equipment", multi["id"])["units"]] == [1, 2, 3])
check("duplicate name refused", refused(svc.create_equipment, "new trimmer", contains="already"))
check("details on a multi-unit item refused", refused(svc.create_equipment, "Edgers", quantity=2, make="x"))
check("details on a supply refused", refused(svc.create_equipment, "Oil", type="supply", quantity=3, make="x"))
check("bad type refused", refused(svc.create_equipment, "Thing", type="vehicle"))
check("quantity out of range refused", refused(svc.create_equipment, "Many", quantity=500))
supply = svc.create_equipment("Mix", type="supply", quantity=4, unit_of_measure="gal", low_stock_threshold=2)
check("supply has no units", doc("equipment", supply["id"])["units"] == [] and doc("equipment", supply["id"])["lowStockThreshold"] == 2)

# ---- shapers
out = ops._equipment_out(doc("equipment", "eq1") | {"id": "eq1"})
check("equipment shaper drops item-level fields and adds unit details",
      "status" not in out and "lastServiceDate" not in out and "serviceIntervalDays" not in out
      and out["units"][0]["details"]["serialNumber"] == "24051317" and out["units"][0]["meterType"] == "hours"
      and out["units"][0]["status"] == "broken")
ro = ops._service_record_out(doc("service_records", rec["recordId"]))
check("record shaper has hours, task results, cost and broken report ids",
      ro["meterHours"] == 146.0 and ro["taskResults"][0]["result"] == "needs_attention"
      and ro["brokenReportIds"] == [report_id] and ro["cost"] is None)
full = ops.get_equipment("eq1")
check("get_equipment includes the service plan and due rows",
      full["service"][0]["plan"][0]["howTo"] == "Drain warm." and full["service"][0]["status"] in ("overdue", "due_soon", "needs_baseline"))

if failures:
    print(f"{failures} FAILED")
    sys.exit(1)
print("all passed")
