"""One-off: register Anchor's Quo webhook and print its signing secret.

    QUO_API_KEY=... python scripts/create_quo_webhook.py

Prints the PN... id of each Quo number (set QUO_PHONE_NUMBER_ID to the
business line) and creates a webhook for texts and calls pointing at this
API. Store the printed whsec_... key as QUO_WEBHOOK_SECRET (Secret Manager:
quo-webhook-secret). Run once; re-running creates a second webhook.
"""

import json
import os
import sys
import urllib.request

API = "https://api.quo.com"
URL = os.environ.get("ANCHOR_API", "https://anchor-backend-1001439279043.us-central1.run.app") + \
    "/api/v1/integrations/quo/webhook"
EVENTS = ["message.received", "message.delivered", "call.completed", "call.summary.completed",
          "call.voicemail.completed"]


def call(method, path, body=None):
    req = urllib.request.Request(API + path, method=method, data=json.dumps(body).encode() if body else None,
                                 headers={"Authorization": os.environ["QUO_API_KEY"],
                                          "Quo-Api-Version": "2026-03-30", "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.loads(resp.read())


numbers = call("GET", "/phone-numbers").get("data", [])
for n in numbers:
    print(f"{n.get('id')}  {n.get('formattedNumber') or n.get('phoneNumber')}  {n.get('name', '')}")
if "--create" not in sys.argv:
    print("\nRe-run with --create to register the webhook.")
    sys.exit(0)
hook = call("POST", "/webhooks", {"url": URL, "events": EVENTS, "label": "Anchor conversation log"}).get("data", {})
print(f"\nwebhook {hook.get('id')} -> {URL}")
print(f"QUO_WEBHOOK_SECRET={hook.get('key')}")
