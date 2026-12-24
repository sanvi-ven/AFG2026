"""Check the LIVE Firestore rules for equipment service tracking, as real roles.

Run this AFTER deploying firestore.rules. It mints custom tokens (the
CLAUDE.md recipe), exchanges them for real ID tokens, then calls the Firestore
REST API exactly like the client SDK would, and reports PASS/FAIL per case.

Everything it writes uses ids starting with `rulestest-` (fake equipment
`rulestest-eq`) and is removed with the Admin SDK at the end, pass or fail.
It touches no real equipment, meters or records.

Needs real credentials (backend/.env or service-account.json, like the other
scripts). If SSL fails on macOS, set SSL_CERT_FILE to certifi's bundle:
    export SSL_CERT_FILE=$(.venv/bin/python -c "import certifi;print(certifi.where())")

Run from backend/:
    .venv/bin/python scripts/test_equipment_service_rules.py
Exit code is non-zero if any case fails.
"""

from __future__ import annotations

import json
import re
import sys
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from firebase_admin import auth  # noqa: E402

from app.core.config import settings  # noqa: E402
from app.core.firebase import get_firestore_client, initialize_firebase_app  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
PROJECT = "afg2026a"
REFERER = "https://anchor-orpin.vercel.app/"
EQ = "rulestest-eq"
UNIT = 1
METER_ID = f"{EQ}_{UNIT}"
DOCS = f"projects/{PROJECT}/databases/(default)/documents"
BASE = f"https://firestore.googleapis.com/v1/{DOCS}"


def web_api_key() -> str:
    text = (REPO_ROOT / "frontend/lib/firebase_options.dart").read_text()
    m = re.search(r"static const FirebaseOptions web = FirebaseOptions\(.*?apiKey:\s*'([^']+)'", text, re.S)
    if not m:
        raise SystemExit("Could not find the web apiKey in firebase_options.dart")
    return m.group(1)


def http(method: str, url: str, token: str | None = None, body: dict | None = None):
    headers = {"Referer": REFERER, "Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.status, json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw or b"{}")
        except ValueError:
            return e.code, {"raw": raw.decode(errors="replace")}


def to_value(v):
    if v is None:
        return {"nullValue": None}
    if isinstance(v, bool):
        return {"booleanValue": v}
    if isinstance(v, int):
        return {"integerValue": str(v)}
    if isinstance(v, float):
        return {"doubleValue": v}
    if isinstance(v, datetime):
        return {"timestampValue": v.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")}
    if isinstance(v, str):
        return {"stringValue": v}
    if isinstance(v, list):
        return {"arrayValue": {"values": [to_value(x) for x in v]}}
    if isinstance(v, dict):
        return {"mapValue": {"fields": {k: to_value(x) for k, x in v.items()}}}
    raise TypeError(type(v))


def fields(d: dict) -> dict:
    return {k: to_value(v) for k, v in d.items()}


def sign_in(uid: str, claims: dict, key: str) -> str:
    custom = auth.create_custom_token(uid, claims)
    if isinstance(custom, bytes):
        custom = custom.decode()
    status, out = http(
        "POST",
        f"https://identitytoolkit.googleapis.com/v1/accounts:signInWithCustomToken?key={key}",
        body={"token": custom, "returnSecureToken": True},
    )
    if status != 200:
        raise SystemExit(f"signInWithCustomToken failed: {status} {out}")
    return out["idToken"]


def set_doc(token: str, collection: str, doc_id: str, data: dict) -> int:
    """upsert one doc (a commit, so it's one write like the SDK's set())"""
    return commit(token, [write_set(collection, doc_id, data)])


def write_set(collection: str, doc_id: str, data: dict) -> dict:
    return {"update": {"name": f"{DOCS}/{collection}/{doc_id}", "fields": fields(data)}}


def write_update(collection: str, doc_id: str, data: dict) -> dict:
    """update an EXISTING doc, only the given fields (a real update())"""
    return {
        "update": {"name": f"{DOCS}/{collection}/{doc_id}", "fields": fields(data)},
        "updateMask": {"fieldPaths": list(data.keys())},
        "currentDocument": {"exists": True},
    }


def write_delete(collection: str, doc_id: str) -> dict:
    return {"delete": f"{DOCS}/{collection}/{doc_id}"}


def commit(token: str, writes: list[dict]) -> int:
    status, out = http("POST", f"{BASE}:commit", token, {"writes": writes})
    commit.last = out
    return status


commit.last = {}


def get_doc(token: str, collection: str, doc_id: str) -> int:
    status, _ = http("GET", f"{BASE}/{collection}/{doc_id}", token)
    return status


RESULTS: list[tuple[bool, str]] = []


def check(name: str, status: int, expect_allow: bool) -> None:
    allowed = status == 200
    ok = allowed == expect_allow
    # a deny must be a permission error, not some other failure
    if not expect_allow and not allowed and status != 403:
        ok = False
    RESULTS.append((ok, name))
    print(f"{'PASS' if ok else 'FAIL'}  {name}  (HTTP {status}, expected {'allow' if expect_allow else 'deny'})")
    if not ok:
        print(f"      {json.dumps(commit.last)[:300]}")


def reading(rid: str, hours: float, *, role: str, by: str, correction: bool = False) -> dict:
    now = datetime.now(timezone.utc)
    return write_set(
        "meter_readings",
        rid,
        {
            "id": rid,
            "equipmentId": EQ,
            "unitNumber": UNIT,
            "hours": hours,
            "previousHours": None,
            "correction": correction,
            "at": now,
            "recordedByRole": role,
            "recordedById": by,
            "recordedByName": "Rules Test",
        },
    )


def meter(rid: str, hours: float, *, role: str, by: str) -> dict:
    return write_set(
        "equipment_meters",
        METER_ID,
        {
            "equipmentId": EQ,
            "unitNumber": UNIT,
            "hours": hours,
            "updatedAt": datetime.now(timezone.utc),
            "updatedByRole": role,
            "updatedById": by,
            "updatedByName": "Rules Test",
            "readingId": rid,
        },
    )


def record(rid: str, *, role: str, by: str, cost=None, with_cost_key: bool = True,
           when=None, task_results=None, extra=None) -> dict:
    now = datetime.now(timezone.utc)
    when = when or now
    data = {
        "id": rid,
        "equipmentId": EQ,
        "unitNumber": UNIT,
        "servicedDate": when,
        "note": "rules test",
        "nextServiceMode": "plan",
        "recordedByRole": role,
        "recordedById": by,
        "recordedByName": "Rules Test",
        "createdAt": now,
        "taskResults": task_results or [],
        "partsUsed": [],
        "photoUrls": [],
    }
    data.update(extra or {})
    if with_cost_key:
        data["cost"] = cost
    return write_set("service_records", rid, data)


def main() -> int:
    initialize_firebase_app()
    db = get_firestore_client()
    key = web_api_key()

    # a real, active employee (their doc id is the profile_id claim) and the owner
    emp = None
    for doc in db.collection("employee_signups").where("active", "==", True).limit(10).stream():
        d = doc.to_dict() or {}
        if d.get("uid") and not d.get("archived"):
            emp = (doc.id, d["uid"])
            break
    if not emp:
        raise SystemExit("No active employee_signups doc with a uid found.")
    profile_id, emp_uid = emp
    owner_email = settings.owner_emails[0]
    owner_uid = auth.get_user_by_email(owner_email).uid
    print(f"employee profile_id={profile_id}  owner={owner_email}\n")

    crew = sign_in(emp_uid, {"role": "employee", "profile_id": profile_id}, key)
    owner = sign_in(owner_uid, {"role": "owner"}, key)

    try:
        # seed with the Admin SDK (bypasses rules): a task and a part to poke at
        now = datetime.now(timezone.utc)
        db.collection("equipment_service_tasks").document("rulestest-task").set(
            {"id": "rulestest-task", "equipmentId": EQ, "unitNumber": UNIT, "name": "Oil", "createdAt": now}
        )
        db.collection("parts_to_buy").document("rulestest-part").set(
            {"id": "rulestest-part", "name": "Filter", "createdAt": now}
        )

        print("--- crew (employee) ---")
        task = {"id": "rulestest-task2", "equipmentId": EQ, "unitNumber": UNIT, "name": "Grease", "createdAt": now}
        check("crew: create task -> deny", set_doc(crew, "equipment_service_tasks", "rulestest-task2", task), False)
        check(
            "crew: update task -> deny",
            commit(crew, [write_update("equipment_service_tasks", "rulestest-task", {"name": "Hacked"})]),
            False,
        )
        check("crew: read tasks -> allow", get_doc(crew, "equipment_service_tasks", "rulestest-task"), True)

        me0 = dict(role="employee", by=profile_id)
        done = [{"taskId": "rulestest-task", "taskName": "Oil", "result": "done", "note": "", "photoUrls": []}]
        old_day = datetime.now(timezone.utc) - timedelta(days=30)
        check("crew: plan record dated now -> allow",
              commit(crew, [record("rulestest-rec-now", task_results=done, **me0)]), True)
        check("crew: plan record backdated 30 days -> deny",
              commit(crew, [record("rulestest-rec-old", task_results=done, when=old_day, **me0)]), False)
        check("crew: one-line log with a past date (no task results) -> allow",
              commit(crew, [record("rulestest-rec-legacy", when=old_day, with_cost_key=False, **me0)]), True)
        check("crew: record with an extra field -> deny",
              commit(crew, [record("rulestest-rec-x", extra={"approved": True}, **me0)]), False)

        me = dict(role="employee", by=profile_id)
        check(
            "crew: first reading + meter (no meter yet) at 10 h -> allow",
            commit(crew, [reading("rulestest-r1", 10.0, **me), meter("rulestest-r1", 10.0, **me)]),
            True,
        )
        check(
            "crew: reading + meter at 12 h -> allow",
            commit(crew, [reading("rulestest-r2", 12.0, **me), meter("rulestest-r2", 12.0, **me)]),
            True,
        )
        check(
            "crew: reading + meter at 5 h (lower) -> deny",
            commit(crew, [reading("rulestest-r3", 5.0, **me), meter("rulestest-r3", 5.0, **me)]),
            False,
        )
        check(
            "crew: lower reading alone (5 h) -> deny",
            commit(crew, [reading("rulestest-r4", 5.0, **me)]),
            False,
        )
        check(
            "crew: lower meter alone, paired with an old-hours reading -> deny",
            commit(crew, [meter("rulestest-r2", 5.0, **me)]),
            False,
        )
        check(
            "crew: meter update with no paired reading (15 h) -> deny",
            commit(crew, [meter("rulestest-missing", 15.0, **me)]),
            False,
        )
        check(
            "crew: reading flagged correction -> deny",
            commit(crew, [reading("rulestest-r5", 20.0, correction=True, **me), meter("rulestest-r5", 20.0, **me)]),
            False,
        )
        other = dict(role="employee", by="someone-else")
        check(
            "crew: reading as another profile id -> deny",
            commit(crew, [reading("rulestest-r6", 20.0, **other), meter("rulestest-r6", 20.0, **other)]),
            False,
        )
        check(
            "crew: reading claiming role owner -> deny",
            commit(crew, [reading("rulestest-r7", 20.0, role="owner", by="owner")]),
            False,
        )
        check(
            "crew: update an existing reading -> deny",
            commit(crew, [write_update("meter_readings", "rulestest-r1", {"hours": 1.0})]),
            False,
        )
        check("crew: delete a reading -> deny", commit(crew, [write_delete("meter_readings", "rulestest-r1")]), False)
        check("crew: delete the meter -> deny", commit(crew, [write_delete("equipment_meters", METER_ID)]), False)
        check("crew: read the meter -> allow", get_doc(crew, "equipment_meters", METER_ID), True)

        check(
            "crew: service record as self, no cost -> allow",
            commit(crew, [record("rulestest-s1", **me)]),
            True,
        )
        check(
            "crew: service record as self, cost key absent (legacy log) -> allow",
            commit(crew, [record("rulestest-s1b", with_cost_key=False, **me)]),
            True,
        )
        check(
            "crew: service record with cost 50 -> deny",
            commit(crew, [record("rulestest-s2", cost=50.0, **me)]),
            False,
        )
        check(
            "crew: service record as another profile id -> deny",
            commit(crew, [record("rulestest-s3", **other)]),
            False,
        )
        check(
            "crew: update that record -> deny",
            commit(crew, [write_update("service_records", "rulestest-s1", {"note": "changed"})]),
            False,
        )
        check("crew: delete that record -> deny", commit(crew, [write_delete("service_records", "rulestest-s1")]), False)
        check("crew: read service records -> allow", get_doc(crew, "service_records", "rulestest-s1"), True)

        session = {
            "equipmentId": EQ,
            "unitNumber": UNIT,
            "mode": "due",
            "hours": 12.0,
            "tasks": [{"taskId": "rulestest-task", "taskName": "Oil", "result": None, "note": "", "photoUrls": []}],
            "notes": "",
            "startedAt": now,
            "updatedAt": now,
            "startedByRole": "employee",
            "startedById": profile_id,
            "startedByName": "Rules Test",
            "recordId": "rulestest-s1",
        }
        check("crew: create a service session -> allow", set_doc(crew, "service_sessions", METER_ID, session), True)
        check(
            "crew: update the session -> allow",
            commit(crew, [write_update("service_sessions", METER_ID, {"notes": "hi"})]),
            True,
        )
        check("crew: delete the session -> allow", commit(crew, [write_delete("service_sessions", METER_ID)]), True)

        check("crew: read parts_to_buy -> deny", get_doc(crew, "parts_to_buy", "rulestest-part"), False)
        check(
            "crew: create parts_to_buy -> deny",
            set_doc(crew, "parts_to_buy", "rulestest-part2", {"id": "rulestest-part2", "name": "x"}),
            False,
        )

        print("\n--- owner ---")
        ow = dict(role="owner", by="owner")
        check(
            "owner: lower the meter (3 h) with a correction -> allow",
            commit(owner, [reading("rulestest-r8", 3.0, correction=True, **ow), meter("rulestest-r8", 3.0, **ow)]),
            True,
        )
        check(
            "owner: update a service record -> allow",
            commit(owner, [write_update("service_records", "rulestest-s1", {"note": "owner edit"})]),
            True,
        )
        check("owner: delete a service record -> allow", commit(owner, [write_delete("service_records", "rulestest-s1")]), True)
        check(
            "owner: service record with a cost -> allow",
            commit(owner, [record("rulestest-s4", cost=75.0, **ow)]),
            True,
        )
        check(
            "owner: create parts_to_buy -> allow",
            set_doc(owner, "parts_to_buy", "rulestest-part3", {"id": "rulestest-part3", "name": "Belt", "price": 12.5}),
            True,
        )
        check("owner: read parts_to_buy -> allow", get_doc(owner, "parts_to_buy", "rulestest-part3"), True)
        check("owner: create task -> allow", set_doc(owner, "equipment_service_tasks", "rulestest-task3", task | {"id": "rulestest-task3"}), True)
        check(
            "owner: update a task -> allow",
            commit(owner, [write_update("equipment_service_tasks", "rulestest-task3", {"name": "Grease 2"})]),
            True,
        )
        check("owner: update a reading -> deny (immutable)", commit(owner, [write_update("meter_readings", "rulestest-r1", {"hours": 1.0})]), False)
    finally:
        # remove everything this run could have created
        try:
            for col, f in [
                ("meter_readings", "equipmentId"),
                ("service_records", "equipmentId"),
                ("equipment_service_tasks", "equipmentId"),
                ("service_sessions", "equipmentId"),
                ("equipment_meters", "equipmentId"),
            ]:
                for d in db.collection(col).where(f, "==", EQ).stream():
                    d.reference.delete()
            for col, ids in [
                ("equipment_meters", [METER_ID]),
                ("service_sessions", [METER_ID]),
                ("parts_to_buy", ["rulestest-part", "rulestest-part2", "rulestest-part3"]),
                ("equipment_service_tasks", ["rulestest-task", "rulestest-task2", "rulestest-task3"]),
            ]:
                for i in ids:
                    db.collection(col).document(i).delete()
            print("\ncleaned up rulestest-* docs")
        except Exception as e:  # noqa: BLE001
            print(f"\nCLEANUP FAILED, remove rulestest-* docs by hand: {e}")

    failed = [n for ok, n in RESULTS if not ok]
    print(f"\n{len(RESULTS) - len(failed)}/{len(RESULTS)} passed")
    for n in failed:
        print(f"  FAILED: {n}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
