"""One real Claude call on a made-up lead conversation: prints the decision
and cost. Sends nothing and writes nothing.

  ANTHROPIC_API_KEY=$(gcloud secrets versions access latest --secret=anthropic-api-key \
      --project project-d977b7e6-dcb5-4209-aa0) USE_MOCK_FIRESTORE=true \
      python scripts/try_lead_autoreply.py "How much would mulching my front beds cost?"
"""

import os
import sys
from datetime import timedelta

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from app.services import lead_autoreply_service as ar  # noqa: E402
from app.services.anchor_data_service import _now  # noqa: E402

text = sys.argv[1] if len(sys.argv) > 1 else "Hi, do you do spring cleanups? When could you come by?"
now = _now()
conversation = {
    "request": {"name": "Test Lead", "services": ["Spring Cleanup", "Mulching"], "preferredContact": "text",
                "source": "website", "address": "12 Main St, Holden MA"},
    "state": {"optedOutOfTexts": False},
    "messages": [
        {"at": now - timedelta(hours=3), "direction": "outbound", "from": "anchor", "channel": "text",
         "body": "Hi Test, this is RP Landscaping. Thanks for reaching out about spring cleanup and mulching! "
                 "We'll be in touch shortly. Reply STOP to opt out."},
        {"at": now - timedelta(minutes=1), "direction": "inbound", "from": "lead", "channel": "text", "body": text},
    ],
}
ar._service_names = lambda: ["Spring Cleanup", "Mulching", "Mowing", "Fall Cleanup"]
decision, meta = ar._ask_claude(ar._prompt(conversation, "Decide what to do with the lead's latest message, "
                                           "and write the reply if one is needed.", now))
print(decision)
print(meta)
