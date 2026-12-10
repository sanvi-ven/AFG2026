"""Quo (formerly OpenPhone) API: send texts from the business line, and
verify Quo's webhooks. Docs: https://www.quo.com/docs (API version 2026-03-30).

Texts sent here come from the business's own Quo number, the one the owner
texts customers from by hand, not the Twilio number Anchor uses for its
automated notifications."""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import time
import urllib.error
import urllib.request
from typing import Optional

from app.core.config import settings

API_BASE = "https://api.quo.com"
API_VERSION = "2026-03-30"
_MAX_SKEW_SECONDS = 300


class QuoError(RuntimeError):
    pass


def configured() -> bool:
    return bool(settings.quo_api_key and settings.quo_phone_number_id)


def _request(method: str, path: str, body: Optional[dict] = None) -> dict:
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(API_BASE + path, data=data, method=method, headers={
        "Authorization": settings.quo_api_key,
        "Quo-Api-Version": API_VERSION,
        "Content-Type": "application/json",
        "Accept": "application/json",
    })
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            return json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as exc:
        raise QuoError(f"Quo API returned {exc.code}") from None
    except (urllib.error.URLError, TimeoutError) as exc:
        raise QuoError("Quo API unreachable") from exc


def send_text(to_e164: str, content: str) -> dict:
    """returns Quo's message (data.id is the AC... message id)"""
    if not configured():
        raise QuoError("Quo is not configured")
    result = _request("POST", "/messages", {
        "content": content[:1600],
        "from": settings.quo_phone_number_id,
        "to": [to_e164],
    })
    return result.get("data") or {}


def verify_webhook(headers: dict[str, str], body: bytes) -> bool:
    """Standard Webhooks signature: HMAC-SHA256 over
    "{webhook-id}.{webhook-timestamp}.{raw body}" with the base64-decoded
    whsec_ secret; the header may carry several "v1,<base64>" signatures."""
    secret = settings.quo_webhook_secret
    if not secret:
        return False
    msg_id = headers.get("webhook-id", "")
    timestamp = headers.get("webhook-timestamp", "")
    signatures = headers.get("webhook-signature", "")
    if not (msg_id and timestamp.isdigit() and signatures):
        return False
    if abs(time.time() - int(timestamp)) > _MAX_SKEW_SECONDS:
        return False
    try:
        key = base64.b64decode(secret.removeprefix("whsec_"))
    except ValueError:
        return False
    expected = base64.b64encode(
        hmac.new(key, f"{msg_id}.{timestamp}.".encode() + body, hashlib.sha256).digest()).decode()
    for part in signatures.split():
        version, _, sig = part.partition(",")
        if version == "v1" and hmac.compare_digest(sig, expected):
            return True
    return False
