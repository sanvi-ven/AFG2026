"""Check the LIVE Firestore rules for invoices, online payments and client
billing, as real roles. Run after deploying firestore.rules, from backend/:
    .venv/bin/python scripts/test_payment_rules.py
Everything it writes has an id starting with `rulestest-` and is removed at
the end, pass or fail, along with the test sign-ins. See
test_equipment_service_rules.py for how it works.
"""

from __future__ import annotations

import sys
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import test_equipment_service_rules as t  # noqa: E402
from firebase_admin import auth  # noqa: E402

UIDS = {r: f"rulestest-{r}" for r in ("owner", "employee", "client")}
PRIVATE = ("invoice_payments", "client_autopay", "autopay_consents")
ID = "rulestest-1"


def main() -> int:
    t.initialize_firebase_app()
    db = t.get_firestore_client()
    key = t.web_api_key()
    now = datetime.now(timezone.utc)
    invoice = {"id": ID, "invoiceNumber": "RULESTEST", "clientId": "rulestest-client", "services": [], "total": 1.0,
               "status": "paid", "archived": True, "createdAt": now, "updatedAt": now}
    try:
        for name in (*PRIVATE, "invoice_links"):
            db.collection(name).document(ID).set({"id": ID, "clientId": "rulestest-client"})
        db.collection("invoices").document(ID).set(invoice)
        db.collection("client_signups").document("rulestest-client").set({
            "id": "rulestest-client", "uid": UIDS["client"], "email": "rulestest@example.com", "first_name": "Rules",
            "last_name": "Test", "phone_number": "", "address": "1 Test St", "archived": True,
            "properties": [{"id": "main", "address": "1 Test St"}], "billing_address": ""})
        tok = {r: t.sign_in(uid, {"role": r} | ({} if r == "owner" else {"profile_id": f"rulestest-{r}"}), key)
               for r, uid in UIDS.items()}

        def change(role: str, collection: str, doc_id: str, data: dict) -> int:
            return t.commit(tok[role], [t.write_update(collection, doc_id, data)])

        for role in ("employee", "client"):
            t.check(f"{role} reads an invoice (client: their own)", t.get_doc(tok[role], "invoices", ID), True)
            t.check(f"{role} can't change an invoice's total", change(role, "invoices", ID, {"total": 0.5}), False)
            t.check(f"{role} can't mark an invoice paid", change(role, "invoices", ID, {"status": "sent"}), False)
            t.check(f"{role} can't create an invoice",
                    t.set_doc(tok[role], "invoices", f"rulestest-{role}", invoice), False)
            t.check(f"{role} can't delete an invoice", t.commit(tok[role], [t.write_delete("invoices", ID)]), False)
            for name in PRIVATE:
                t.check(f"{role} can't read {name}", t.get_doc(tok[role], name, ID), False)
        for role in UIDS:
            t.check(f"{role} can't read pay links", t.get_doc(tok[role], "invoice_links", ID), False)
            for name in (*PRIVATE, "invoice_links"):
                t.check(f"{role} can't write {name}", change(role, name, ID, {"x": 1}), False)
        for name in PRIVATE:
            t.check(f"owner reads {name}", t.get_doc(tok["owner"], name, ID), True)
        t.check("owner changes an invoice", change("owner", "invoices", ID, {"total": 2.0}), True)
        t.check("client updates their own address",
                change("client", "client_signups", "rulestest-client", {"address": "2 Test St"}), True)
        t.check("client can't change their billing address",
                change("client", "client_signups", "rulestest-client", {"billing_address": "x"}), False)
        t.check("client can't change their property list",
                change("client", "client_signups", "rulestest-client", {"properties": []}), False)
        t.check("owner changes a client's properties and billing",
                change("owner", "client_signups", "rulestest-client",
                       {"billing_address": "9 Office Pl", "properties": [{"id": "main", "address": "2 Test St"}]}), True)
    finally:
        for name in (*PRIVATE, "invoice_links", "invoices"):
            for doc_id in (ID, "rulestest-employee", "rulestest-client"):
                db.collection(name).document(doc_id).delete()
        db.collection("client_signups").document("rulestest-client").delete()
        for uid in UIDS.values():
            try:
                auth.delete_user(uid)
            except auth.UserNotFoundError:
                pass
    bad = [name for ok, name in t.RESULTS if not ok]
    print(f"\n{len(t.RESULTS) - len(bad)}/{len(t.RESULTS)} passed")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
