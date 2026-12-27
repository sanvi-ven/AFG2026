"""One-time Stripe setup for online invoice payments (payment_service.py):

  - two payment method configurations, "Anchor card" and "Anchor bank", so
    each Pay button opens a checkout that takes only that kind of payment
  - with --webhook, the live webhook pointing at the deployed backend

Safe to re-run: it finds what already exists. The key is read from
STRIPE_SECRET_KEY (backend/.env, or the environment) and never printed.

  backend/.venv/bin/python backend/scripts/setup_stripe.py
  ... setup_stripe.py --webhook --secret-file /path   # writes the signing secret there
"""

import argparse
import os
import sys
from pathlib import Path

import stripe

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
os.chdir(Path(__file__).resolve().parents[1])

from app.core.config import settings  # noqa: E402
from app.services.payment_service import WEBHOOK_EVENTS  # noqa: E402

ON, OFF = {"display_preference": {"preference": "on"}}, {"display_preference": {"preference": "off"}}
WANTED = {
    # Link can pay from a bank account, so it's off: a card checkout must charge a card
    "Anchor card": {"card": ON, "apple_pay": ON, "google_pay": ON, "us_bank_account": OFF, "link": OFF},
    "Anchor bank": {"us_bank_account": ON, "card": OFF, "apple_pay": OFF, "google_pay": OFF, "link": OFF},
}
ALLOWED = {"Anchor card": {"card", "apple_pay", "google_pay"}, "Anchor bank": {"us_bank_account"}}


def enabled(config) -> set[str]:
    data = config.to_dict() if hasattr(config, "to_dict") else dict(config)
    return {k for k, v in data.items() if isinstance(v, dict) and "display_preference" in v
            and (v["display_preference"] or {}).get("value") == "on"}


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--webhook", action="store_true", help="also register the webhook (live setup)")
    ap.add_argument("--secret-file", help="where to write the new webhook's signing secret")
    args = ap.parse_args()
    key = settings.stripe_secret_key.strip()
    if not key:
        print("STRIPE_SECRET_KEY isn't set in backend/.env.")
        return 1
    if args.webhook and not args.secret_file:
        ap.error("--webhook needs --secret-file (Stripe shows the signing secret only once)")
    client = stripe.StripeClient(key)
    print("Mode:", "LIVE" if "_live_" in key else "sandbox")

    existing = {c.name: c for c in client.v1.payment_method_configurations.list({"limit": 100}).data}
    ok = True
    for name, methods in WANTED.items():
        config = existing.get(name)
        if config is None:
            config = client.v1.payment_method_configurations.create({"name": name, **methods})
        extra = enabled(config) - ALLOWED[name]
        if extra:
            config = client.v1.payment_method_configurations.update(config.id, {**methods, **{m: OFF for m in extra}})
        on = enabled(config)
        needed = "card" if name == "Anchor card" else "us_bank_account"
        problem = "" if needed in on and on <= ALLOWED[name] else "   <-- PROBLEM"
        ok = ok and not problem
        print(f"{'STRIPE_PMC_CARD' if needed == 'card' else 'STRIPE_PMC_BANK'}={config.id}   on: {sorted(on)}{problem}")

    if args.webhook:
        url = settings.public_api_base_url.rstrip("/") + "/api/v1/integrations/stripe/webhook"
        hook = next((h for h in client.v1.webhook_endpoints.list({"limit": 100}).data if h.url == url), None)
        if hook:
            client.v1.webhook_endpoints.update(hook.id, {"enabled_events": WEBHOOK_EVENTS})
            print(f"Webhook already exists ({hook.id}); its secret can't be read again here.")
        else:
            hook = client.v1.webhook_endpoints.create({
                "url": url, "enabled_events": WEBHOOK_EVENTS, "api_version": stripe.api_version,
                "description": "Anchor: online invoice payments"})
            fd = os.open(args.secret_file, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                f.write(hook.secret)
            print(f"Webhook created ({hook.id}); signing secret written to {args.secret_file}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
