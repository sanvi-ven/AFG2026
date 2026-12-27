"""Try the pay page locally against the Stripe SANDBOX, with made-up data in
the in-memory mock Firestore (no real clients, nothing emailed).

  backend/.venv/bin/python backend/scripts/dev_payments.py [--no-stripe]

Serves the API on :8010 and frontend/web on :8011, and prints pay links. In
place of a webhook, it reads new events from Stripe every few seconds, signs
them, and posts them to the local webhook. Needs STRIPE_SECRET_KEY (sandbox),
STRIPE_PMC_CARD and STRIPE_PMC_BANK in backend/.env (setup_stripe.py).
--no-stripe just shows the page. POST /dev/charge-due runs autopay as if four
days had passed.
"""

import functools
import hashlib
import hmac
import http.server
import json
import os
import sys
import threading
import time
import urllib.request
from datetime import timedelta
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
os.chdir(ROOT)
sys.path.insert(0, str(ROOT))
NO_STRIPE = "--no-stripe" in sys.argv
os.environ.update(USE_MOCK_FIRESTORE="true", ALLOW_LOCALHOST_CORS="true", STRIPE_WEBHOOK_SECRET="whsec_local",
                  RESEND_API_KEY="", TWILIO_AUTH_TOKEN="", QUO_API_KEY="", ANTHROPIC_API_KEY="",
                  FRONTEND_BASE_URL="http://localhost:8011")
if NO_STRIPE:
    os.environ.update(STRIPE_SECRET_KEY="sk_test_none", STRIPE_PMC_CARD="x", STRIPE_PMC_BANK="x")

import uvicorn  # noqa: E402

from app.core.config import settings  # noqa: E402
from app.main import app  # noqa: E402
from app.repositories.firestore_repository import FirestoreRepository  # noqa: E402
from app.services import payment_service as pay  # noqa: E402
from app.services.anchor_data_service import BUSINESS_TZ, _now  # noqa: E402

if "_test_" not in settings.stripe_secret_key:
    sys.exit("Put the SANDBOX key (sk_test_...) in backend/.env as STRIPE_SECRET_KEY first.")

store = FirestoreRepository._memory_store
for c in ("invoices", "invoice_links", "invoice_payments", "client_autopay", "notifications", "scheduled_work",
          "estimates", "comms_log", "requests"):
    store[c] = {}
store["owner_settings"] = {"default": {"company_name": "RP Landscaping", "phone": "555-0100"}}
store["client_signups"] = {"c1": {"id": "c1", "first_name": "Test", "last_name": "Client",
                                  "email": "info+test_email@example.com"}}
for i, origin, items in (("std", None, [("Mulch", 180.0), ("Discount (10%)", -18.0)]),
                         ("mow1", "mowing", [("Weekly mow", 45.0)]), ("mow2", "mowing", [("Weekly mow", 45.0)]),
                         ("mow3", "mowing", [("Weekly mow", 45.0)])):
    store["invoices"][i] = {
        "id": i, "invoiceNumber": f"INV-TEST-{i}", "clientId": "c1", "status": "sent", "origin": origin,
        "services": [{"name": n, "price": p} for n, p in items], "total": sum(p for _, p in items),
        "createdAt": _now(), "cashDiscountPercent": 3.5, "archived": False, "terms": "Payment is due within 7 days."}


@app.get("/dev/state")
def dev_state():
    return {c: store[c] for c in ("invoices", "invoice_payments", "client_autopay", "notifications")}


@app.post("/dev/charge-due")
def dev_charge_due():
    for i in store["invoices"].values():  # as if each unpaid mow had been sent
        saved = pay.autopay_active("c1")
        if saved and i["origin"] == "mowing" and i["status"] == "sent" and not i.get("autopayStatus"):
            pay.schedule_autopay(i, saved, _now())
    return pay.charge_due(_now().astimezone(BUSINESS_TZ).replace(hour=12) + timedelta(days=4))


def forward_events():
    since, seen = int(time.time()), set()
    while True:
        time.sleep(4)
        try:
            events = pay._stripe().v1.events.list({"limit": 50, "created": {"gte": since}}).data
        except Exception as exc:
            print("events:", type(exc).__name__)
            continue
        for e in reversed(events):
            if e.id in seen or e.type not in pay.WEBHOOK_EVENTS:
                continue
            body = json.dumps(e.to_dict(), default=str).encode()
            t = int(time.time())
            sig = hmac.new(b"whsec_local", f"{t}.".encode() + body, hashlib.sha256).hexdigest()
            req = urllib.request.Request("http://localhost:8010/api/v1/integrations/stripe/webhook", body,
                                         {"stripe-signature": f"t={t},v1={sig}"})
            try:
                print("event", e.type, json.loads(urllib.request.urlopen(req).read()).get("result"), flush=True)
                seen.add(e.id)
            except Exception as exc:
                print("event", e.type, "failed:", exc, flush=True)


class Web(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/pay/"):  # vercel.json's rewrite
            self.path = "/pay.html"
        elif self.path == "/quote-config.js":
            self.send_response(200)
            self.send_header("Content-Type", "text/javascript")
            self.end_headers()
            self.wfile.write(b'window.ANCHOR_API_BASE = "http://localhost:8010";')
            return
        super().do_GET()

    def log_message(self, *a):
        pass


web = http.server.ThreadingHTTPServer(
    ("127.0.0.1", 8011), functools.partial(Web, directory=str(ROOT.parent / "frontend" / "web")))
threading.Thread(target=web.serve_forever, daemon=True).start()
if not NO_STRIPE:
    threading.Thread(target=forward_events, daemon=True).start()
for i in store["invoices"]:
    print(i, pay.pay_link(i), flush=True)
uvicorn.run(app, host="127.0.0.1", port=8010, log_level="warning")
