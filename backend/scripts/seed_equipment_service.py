"""Seed the two mowers' maintenance plans (equipment service tracking).

Data comes from equipment_service_seed.json next to this file: the Gravely
(existing item mcBayqt2KtFULHqWRMtJ) and the Hustler (found by serial
24051317, else by a name containing "Hustler" including archived, else
created with the fixed id hustler-24051317).

SAFE BY DEFAULT: a dry run. It reads the live data and prints every create,
update and no-op with the fields, and writes nothing. --apply writes, and
needs the exact meter readings:

    cd backend
    SSL_CERT_FILE=$(../.venv/bin/python -c "import certifi;print(certifi.where())") \
        ../.venv/bin/python scripts/seed_equipment_service.py                  # dry run
    ... scripts/seed_equipment_service.py --apply --hustler-hours 631.5 --gravely-hours 302

What it writes (same shapes as the app, via assistant_equipment_service):
- the unit details + meterType on each machine (Gravely: unit 1 only; name,
  photos and everything else are left alone);
- one equipment_service_tasks doc per task, fixed id <equipmentId>_u1_<slug>;
  a task that already exists is updated only if a field differs, so a second
  run is all no-ops (an in-app edit to a seeded task WOULD be reverted);
- a first meter reading + meter, only when the unit has no meter yet (an
  existing meter is never overwritten);
- parts_to_buy, one doc per part number, fixed id seed-<slug(number)>, created
  only if missing (status and price are the owner's to change afterwards).
It never writes service records: every task starts with no history.
"""

import argparse
import json
import math
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from app.core.config import settings  # noqa: E402
from app.core.firebase import initialize_firebase_app  # noqa: E402
from app.services import assistant_equipment_service as svc  # noqa: E402
from app.services.anchor_data_service import _all, _get, _now, _str, _where  # noqa: E402

SEED_FILE = Path(__file__).resolve().parent / "equipment_service_seed.json"
HUSTLER_SERIAL = "24051317"
HUSTLER_ID = "hustler-24051317"
UNIT = 1
DETAIL_KEYS = ("make", "modelName", "modelNumber", "serialNumber", "engineModel", "engineSpec", "engineSerial")
_TIMESTAMPS = ("createdAt", "updatedAt")


def slug(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")


def task_doc(equipment_id: str, position: int, t: dict) -> dict:
    """one JSON task -> the equipment_service_tasks doc (timestamps added later)"""
    parts = [{
        "name": p["name"], "number": p.get("number") or "",
        "quantity": float(p["qty"]) if p.get("qty") is not None else None,
        "kitNumber": p.get("kit") or "", "onlyIfWorn": bool(p.get("onlyIfWorn", False)),
    } for p in t.get("parts", [])]
    return svc.build_task_doc(
        f"{equipment_id}_u{UNIT}_{slug(t['name'])}", equipment_id, UNIT, t["name"], t.get("howTo", ""),
        (position + 1) * 10, True, t.get("type", "service"),
        float(t["hours"]) if t.get("hours") is not None else None,
        int(t["days"]) if t.get("days") is not None else None,
        float(t["firstDueHours"]) if t.get("firstDueHours") is not None else None,
        t.get("doneBy", "us"), bool(t.get("pauseOffSeason", False)), parts, None, None)


def differences(existing: dict, wanted: dict) -> dict:
    return {k: (existing.get(k), v) for k, v in wanted.items()
            if k not in _TIMESTAMPS and existing.get(k) != v}


def describe_task(doc: dict) -> str:
    bits = [doc["type"]]
    if doc["intervalHours"] is not None:
        bits.append(f"every {doc['intervalHours']:g} h")
    if doc["intervalDays"] is not None:
        bits.append(f"every {doc['intervalDays']} d")
    if doc["firstDueHours"] is not None:
        bits.append(f"first due {doc['firstDueHours']:g} h")
    if doc["doneBy"] != "us":
        bits.append(f"by {doc['doneBy']}")
    if doc["pauseOffSeason"]:
        bits.append("pauses off-season")
    if doc["parts"]:
        bits.append(f"{len(doc['parts'])} part(s)")
    return ", ".join(bits)


def find_hustler(items: list[dict]):
    for item in items:
        for unit in item.get("units") or []:
            if isinstance(unit, dict) and _str(unit.get("serialNumber")) == HUSTLER_SERIAL:
                return item, "serial number"
    for item in items:
        if "hustler" in _str(item.get("name")).lower():
            return item, "name"
    return None, ""


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--apply", action="store_true", help="write (default is a dry run)")
    ap.add_argument("--hustler-hours", type=float)
    ap.add_argument("--gravely-hours", type=float)
    args = ap.parse_args()
    if args.apply:
        for label, value in (("--hustler-hours", args.hustler_hours), ("--gravely-hours", args.gravely_hours)):
            if value is None or not math.isfinite(value) or value < 0:
                ap.error(f"--apply needs {label} N (the exact meter reading)")

    if not settings.use_mock_firestore:
        initialize_firebase_app()
    seed = json.loads(SEED_FILE.read_text(encoding="utf-8"))["equipment"]
    items = _all("equipment")
    by_id = {_str(i.get("id")): i for i in items}
    now = _now()
    batch = svc._Batch()
    counts = {"create": 0, "update": 0, "no-op": 0}
    notes: list[str] = []

    def say(kind: str, text: str) -> None:
        counts[kind] += 1
        print(f"  [{kind}] {text}")

    print(f"{'APPLY' if args.apply else 'DRY RUN (nothing is written)'}: "
          f"{'mock' if settings.use_mock_firestore else 'live'} Firestore\n")

    machines = []  # (seed entry, equipment id, hours)
    for entry in seed:
        print(f"== {entry['name']}")
        details = {k: entry[k] for k in DETAIL_KEYS if k in entry} | {"meterType": entry.get("meterType", "none")}
        hours = args.gravely_hours if entry.get("existingId") else args.hustler_hours
        if entry.get("existingId"):
            eq_id = entry["existingId"]
            item = by_id.get(eq_id)
            if item is None:
                print(f"  ERROR: existing item {eq_id} not found. Not seeding {entry['name']}.\n")
                counts["no-op"] += 0
                continue
            print(f"  found by id: {_str(item.get('name'))!r} (archived={bool(item.get('isArchived'))})")
        else:
            item, how = find_hustler(items)
            if item is None:
                eq_id = HUSTLER_ID
                doc = svc.build_equipment_doc(eq_id, entry["name"], "equipment", 1, unit_details=details, now=now)
                say("create", f"equipment {eq_id} {entry['name']!r} (type equipment, 1 unit): "
                              + ", ".join(f"{k}={v!r}" for k, v in details.items()))
                batch.set("equipment", eq_id, doc)
                item = doc
            else:
                eq_id = _str(item.get("id"))
                print(f"  found by {how}: {_str(item.get('name'))!r} id {eq_id} "
                      f"(archived={bool(item.get('isArchived'))})")
        machines.append((entry, eq_id, hours))

        if item.get("units") is not None and eq_id in by_id:
            units = [u for u in item.get("units") or [] if isinstance(u, dict)]
            unit = next((u for u in units if u.get("unitNumber") == UNIT), None)
            if unit is None:
                print(f"  ERROR: {eq_id} has no unit #{UNIT}; skipping its details and plan.\n")
                machines.pop()
                continue
            # Only fill blanks: details someone already typed in the app are kept.
            wanted = {k: _str(v) for k, v in details.items() if k != "meterType" and not _str(unit.get(k))}
            if (unit.get("meterType") or "none") == "none":
                wanted["meterType"] = details["meterType"]
            diff = {k: (_str(unit.get(k)) if k != "meterType" else unit.get("meterType") or "none", v)
                    for k, v in wanted.items()
                    if (_str(unit.get(k)) if k != "meterType" else (unit.get("meterType") or "none")) != v}
            if diff:
                say("update", f"unit {UNIT} details of {eq_id}: " + ", ".join(
                    f"{k}: {old!r} -> {new!r}" for k, (old, new) in diff.items()))
                new_units = [({**svc._full_unit(u), **wanted} if u is unit else u) for u in units]
                batch.set("equipment", eq_id, {"units": new_units, "updatedAt": now}, merge=True)
            else:
                say("no-op", f"unit {UNIT} details of {eq_id}")

        # plan
        existing_tasks = {_str(t.get("id")): t for t in _where("equipment_service_tasks", "equipmentId", eq_id)}
        ids = [f"{eq_id}_u{UNIT}_{slug(t['name'])}" for t in entry["tasks"]]
        assert len(set(ids)) == len(ids), "two tasks slug to the same id"
        for position, t in enumerate(entry["tasks"]):
            wanted_doc = task_doc(eq_id, position, t)
            current = existing_tasks.get(wanted_doc["id"])
            if current is None:
                say("create", f"task {wanted_doc['id']}: {describe_task(wanted_doc)}")
                batch.set("equipment_service_tasks", wanted_doc["id"], wanted_doc | {"createdAt": now, "updatedAt": now})
                continue
            diff = differences(current, wanted_doc)
            if diff:
                say("update", f"task {wanted_doc['id']}: " + ", ".join(
                    f"{k}: {old!r} -> {new!r}" for k, (old, new) in diff.items()))
                batch.set("equipment_service_tasks", wanted_doc["id"],
                          wanted_doc | {"createdAt": current.get("createdAt") or now, "updatedAt": now})
            else:
                say("no-op", f"task {wanted_doc['id']}")

        # meter
        meter_id = f"{eq_id}_{UNIT}"
        if _get("equipment_meters", meter_id) is not None:
            say("no-op", f"meter {meter_id} already exists (never overwritten)")
        else:
            shown = hours if hours is not None else entry.get("approxHours")
            say("create", f"first reading + meter {meter_id}: {shown:g} h as owner 'Seed'"
                          + ("" if hours is not None else " (approximate; --apply needs the exact reading)"))
            if hours is not None:
                reading_id = f"seed-{meter_id}"
                reading, meter = svc.build_meter_docs(eq_id, UNIT, float(hours), None, False, "owner", "owner",
                                                      "Seed", reading_id, now)
                batch.set("meter_readings", reading_id, reading).set("equipment_meters", meter_id, meter)
        print()

    # parts list: one doc per part number
    print("== Parts to buy")
    uses: dict[str, list[dict]] = {}
    for entry, eq_id, _ in machines:
        for t in entry["tasks"]:
            for p in t.get("parts", []):
                uses.setdefault(p["number"], []).append(p | {"equipmentId": eq_id, "task": t["name"]})
    kits: dict[str, list[str]] = {}
    for number, rows in uses.items():
        for row in rows:
            if row.get("kit"):
                kits.setdefault(row["kit"], []).append(f"{row['name']} {number}")
    wanted_parts = []
    for number, rows in uses.items():
        qtys = [r["qty"] for r in rows if r.get("qty") is not None]
        note_bits = []
        in_kit = sorted({r["kit"] for r in rows if r.get("kit")})
        if in_kit:
            note_bits.append("Comes in kit " + ", ".join(in_kit))
        if number in kits:
            note_bits.append("Kit includes: " + "; ".join(kits[number]))
        wanted_parts.append({
            "number": number, "name": rows[0]["name"], "quantity": float(sum(qtys)) if qtys else None,
            "equipmentIds": sorted({r["equipmentId"] for r in rows}),
            "status": "buy" if any(not r.get("onlyIfWorn") for r in rows) else "only_if_worn",
            "note": ". ".join(note_bits),
        })
    for kit, contents in kits.items():
        if kit not in uses:  # a kit with no entry of its own (Hustler's 99969-6665)
            users = sorted({r["equipmentId"] for rows in uses.values() for r in rows if r.get("kit") == kit})
            wanted_parts.append({"number": kit, "name": f"Service kit {kit}", "quantity": 1.0,
                                 "equipmentIds": users, "status": "buy",
                                 "note": "Kit includes: " + "; ".join(contents)})
    existing_parts = {_str(p.get("id")): p for p in _all("parts_to_buy")}
    for p in sorted(wanted_parts, key=lambda p: p["name"].lower()):
        part_id = f"seed-{slug(p['number'])}"
        if part_id in existing_parts:
            say("no-op", f"part {part_id} exists (status/price are yours; not touched)")
            continue
        qty = "?" if p["quantity"] is None else f"{p['quantity']:g}"
        say("create", f"part {part_id}: {p['name']} #{p['number']} x{qty} [{p['status']}]"
                      + (f" ({p['note']})" if p["note"] else ""))
        batch.set("parts_to_buy", part_id, {
            "id": part_id, "name": p["name"], "number": p["number"], "quantity": p["quantity"], "price": None,
            "vendor": "", "equipmentIds": p["equipmentIds"], "status": p["status"], "note": p["note"],
            "createdAt": now, "updatedAt": now})

    print(f"\nTotals: {counts['create']} create, {counts['update']} update, {counts['no-op']} no-op")
    print("\nData notes to confirm:")
    for text in (
        "Gravely blade (04769800) has no quantity in the data (null); it's listed with quantity unknown.",
        "Hustler 'Valve clearance' has no interval on purpose: it shows 'Never logged' until logged, then "
        "'No interval set'.",
        "Hustler engine oil is every 50 h in the plan, but its how-to quotes Hustler's 40 h and Kawasaki's 100 h.",
        "The seed writes no service records: every task starts as 'needs baseline' (except the Gravely valve lash, "
        "first due at 500 h).",
        "Updating an existing seeded task overwrites any in-app edit to it; parts-list rows are never overwritten.",
    ):
        print(f"  - {text}")

    if not args.apply:
        print("\nDry run only. Re-run with --apply --hustler-hours N --gravely-hours N to write.")
        return 0
    ops = batch._ops
    for i in range(0, len(ops), 400):
        chunk = svc._Batch()
        chunk._ops = ops[i:i + 400]
        chunk.commit()
    print(f"\nApplied {len(ops)} writes.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
