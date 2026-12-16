"""Inbound feeds for lead/client conversations (see lead_comms_service.py).

  POST /integrations/app/requests/{id}/intake   in-app "Request a Quote" form, pre-auth
  POST /integrations/quo/webhook                Quo texts and calls (signed by Quo)
  POST /integrations/gmail/addresses            Gmail log script: which addresses to copy
  POST /integrations/gmail/messages             Gmail log script: the emails (signed)
  GET  /integrations/meta/webhook               Meta webhook verification handshake
  POST /integrations/meta/webhook               Meta Lead Ads leads (signed by Meta)
  POST /integrations/lead-outbox/run            send queued lead messages that are due, and
                                                the auto-reply sweep + daily follow-ups
                                                (Cloud Scheduler, Google-signed OIDC token)
  POST /integrations/lead-autoreply/run         Claude's reply to one lead who wrote in
                                                (Cloud Tasks, same OIDC check)
"""

from __future__ import annotations

import hashlib
import hmac
import json
import logging
import re
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import timedelta, timezone
from email.utils import getaddresses, parseaddr, parsedate_to_datetime
from typing import Any

from fastapi import APIRouter, HTTPException, Request, status
from fastapi.responses import PlainTextResponse

from app.core.config import settings
from app.core.rate_limit import limiter
from app.services import lead_comms_service as comms
from app.services import lead_autoreply_service as autoreply
from app.services import lead_outbox_service as outbox
from app.services import quo_service
from app.services.anchor_data_service import AnchorDataError, _as_datetime, _get, _now, _str

router = APIRouter()
logger = logging.getLogger(__name__)

_MAX_SKEW = 300


# ---------- in-app request form ----------

@router.post("/app/requests/{request_id}/intake")
@limiter.limit("10/minute")
async def app_request_intake(request: Request, request_id: str) -> dict:
    """called by the public request form right after it creates the request.
    Pre-auth, so it only acts on a request created by the app form in the
    last 15 minutes, and only once (lead_comms_service.intake claims it)."""
    doc = _get("requests", request_id)
    if doc is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="No such request.")
    created = _as_datetime(doc.get("createdAt"))
    if (_str(doc.get("source")) or "app") != "app" or not created or _now() - created > timedelta(minutes=15):
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail="Too late for this request.")
    result = comms.intake(request_id)
    return {"ok": True, "handled": result["handled"]}


# ---------- Quo ----------

def _identifiers(value: Any) -> list[str]:
    """every phone-number-looking string in a Quo payload fragment"""
    found: list[str] = []
    if isinstance(value, str):
        if re.fullmatch(r"\+?\d[\d\s().-]{6,}", value.strip()):
            found.append(value.strip())
    elif isinstance(value, dict):
        for key in ("phoneNumber", "identifier", "number", "phone_number"):
            if isinstance(value.get(key), str):
                found += _identifiers(value[key])
        if not found:
            for item in value.values():
                found += _identifiers(item)
    elif isinstance(value, list):
        for item in value:
            found += _identifiers(item)
    return found


def _handle_quo_event(event: dict) -> str:
    kind = _str(event.get("type"))
    data = event.get("data") or {}
    resource, context = data.get("resource") or {}, data.get("context") or {}
    phone_number_id = _str(context.get("phoneNumberId"))
    if settings.quo_phone_number_id and phone_number_id and phone_number_id != settings.quo_phone_number_id:
        return "other line"
    at = _as_datetime(resource.get("createdAt")) or _now()

    if kind in {"message.received", "message.delivered"}:
        inbound = kind == "message.received"
        party = _identifiers(context.get("senderIdentifier") if inbound else context.get("recipientIdentifiers"))
        if not party:
            return "no party"
        request, client_id = comms.match(phone=party[0])
        if request is None and client_id is None:
            return "unmatched"
        media = len(resource.get("media") or [])
        body = _str(resource.get("text")) + (f" [{media} attachment{'s' if media != 1 else ''}]" if media else "")
        created, _ = comms.log_message(
            channel="text", direction="inbound" if inbound else "outbound", body=body, request=request,
            client_id=client_id, counterpart=comms.to_e164(party[0]) or party[0],
            sent_by="lead" if inbound else "owner", kind="message", source="quo",
            external_id=_str(resource.get("id")) or None, at=at)
        return "logged" if created else "duplicate"

    if kind == "call.completed":
        participants = context.get("participants") or {}
        party = _identifiers(participants.get("external")) or _identifiers(context.get("senderIdentifier"))
        if not party:
            return "no party"
        request, client_id = comms.match(phone=party[0])
        if request is None and client_id is None:
            return "unmatched"
        inbound = _str(resource.get("direction")) in {"incoming", "inbound"}
        call_status = _str(resource.get("status"))
        duration = resource.get("duration")
        minutes = f"{int(duration) // 60}m {int(duration) % 60}s" if isinstance(duration, (int, float)) else ""
        body = f"{'Incoming' if inbound else 'Outgoing'} call, {call_status or 'completed'}" + \
               (f", {minutes}" if minutes and call_status == "answered" else "") + \
               (", left a voicemail" if resource.get("hasVoicemail") else "")
        created, _ = comms.log_message(
            channel="call", direction="inbound" if inbound else "outbound", body=body, request=request,
            client_id=client_id, counterpart=comms.to_e164(party[0]) or party[0],
            sent_by="lead" if inbound else "owner", kind="call", source="quo",
            external_id=_str(resource.get("id")) or None, at=at,
            call={"status": call_status, "durationSeconds": duration, "voicemail": bool(resource.get("hasVoicemail"))})
        return "logged" if created else "duplicate"

    if kind in {"call.summary.completed", "call.voicemail.completed"}:
        call_id = _str(resource.get("callId"))
        entry = _get(comms.LOG, comms._doc_id(call_id, "quo")) if call_id else None
        if entry is None:
            return "no call"
        extra = (" Summary: " + " ".join(_str(s) for s in resource.get("summary") or [])
                 if kind == "call.summary.completed" else
                 " Voicemail: " + _str(resource.get("transcript")))
        from app.repositories.firestore_repository import FirestoreRepository

        FirestoreRepository(comms.LOG).update(entry["id"], {"body": _str(entry.get("body")) + extra.rstrip()})
        return "updated"
    return "ignored"


@router.post("/quo/webhook")
@limiter.limit("300/minute")
async def quo_webhook(request: Request) -> dict:
    body = await request.body()
    if not settings.quo_webhook_secret:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE, detail="Not configured.")
    if not quo_service.verify_webhook({k.lower(): v for k, v in request.headers.items()}, body):
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Invalid signature.")
    try:
        outcome = _handle_quo_event(json.loads(body))
    except (ValueError, AnchorDataError) as exc:
        logger.warning("Quo webhook not logged (%s)", type(exc).__name__)
        outcome = "error"
    return {"ok": True, "result": outcome}


# ---------- Gmail log script ----------

async def _signed_by_script(request: Request) -> bytes:
    secret = settings.gmail_log_secret
    if not secret:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE, detail="Not configured.")
    timestamp = request.headers.get("x-anchor-timestamp", "")
    signature = request.headers.get("x-anchor-signature", "")
    if not timestamp.isdigit() or abs(time.time() - int(timestamp)) > _MAX_SKEW:
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Signature expired.")
    body = await request.body()
    expected = hmac.new(secret.encode(), timestamp.encode() + b"." + body, hashlib.sha256).hexdigest()
    if not hmac.compare_digest(expected, signature.removeprefix("sha256=")):
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Invalid signature.")
    return body


def _own_addresses() -> set[str]:
    own = {parseaddr(settings.client_from_email)[1].lower(), settings.lead_bcc_email.strip().lower()}
    own |= set(settings.owner_emails)
    return {a for a in own if a}


@router.post("/gmail/addresses")
@limiter.limit("30/minute")
async def gmail_addresses(request: Request) -> dict:
    """the lead and client addresses whose emails the script should copy"""
    await _signed_by_script(request)
    return {"addresses": comms.known_emails()}


@router.post("/gmail/messages")
@limiter.limit("60/minute")
async def gmail_messages(request: Request) -> dict:
    payload = json.loads(await _signed_by_script(request) or b"{}")
    own = _own_addresses()
    results = {"logged": 0, "duplicate": 0, "skipped": 0}
    for m in (payload.get("messages") or [])[:200]:
        if not isinstance(m, dict):
            results["skipped"] += 1
            continue
        if _str(m.get("anchorLogId")):  # Anchor sent it and already logged it
            comms.record_sent_message_id(_str(m.get("anchorLogId")), _str(m.get("messageId")))
            results["skipped"] += 1
            continue
        sender = parseaddr(_str(m.get("from")))[1].lower()
        recipients = [a.lower() for _, a in getaddresses([_str(m.get("to")), _str(m.get("cc"))]) if a]
        outbound = sender in own
        others = [a for a in recipients if a not in own] if outbound else [sender]
        request_doc, client_id = None, None
        counterpart = ""
        for address in others:
            request_doc, client_id = comms.match(email=address)
            if request_doc or client_id:
                counterpart = address
                break
        if not counterpart:
            results["skipped"] += 1
            continue
        try:
            at = parsedate_to_datetime(_str(m.get("date"))) if m.get("date") else _now()
        except (TypeError, ValueError):
            at = _now()
        if at.tzinfo is None:
            at = at.replace(tzinfo=timezone.utc)
        message_id = _str(m.get("messageId"))
        created, _ = comms.log_message(
            channel="email", direction="outbound" if outbound else "inbound",
            body=comms.strip_quoted(_str(m.get("body"))), request=request_doc, client_id=client_id,
            counterpart=counterpart, sent_by="owner" if outbound else "lead", kind="message", source="email",
            external_id=message_id or None, at=at, subject=_str(m.get("subject")),
            message_id_header=message_id)
        results["logged" if created else "duplicate"] += 1
    return {"ok": True, **results}


# ---------- Meta Lead Ads ----------

@router.get("/meta/webhook", response_class=PlainTextResponse)
async def meta_verify(request: Request) -> str:
    params = request.query_params
    token = settings.meta_verify_token
    if not token or params.get("hub.mode") != "subscribe" or not hmac.compare_digest(
            params.get("hub.verify_token", ""), token):
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="Verification failed.")
    return params.get("hub.challenge", "")


def _meta_lead(leadgen_id: str) -> dict:
    query = urllib.parse.urlencode({"access_token": settings.meta_page_access_token})
    url = f"https://graph.facebook.com/{settings.meta_graph_version}/{urllib.parse.quote(leadgen_id)}?{query}"
    try:
        with urllib.request.urlopen(url, timeout=15) as resp:
            return json.loads(resp.read())
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"Graph API returned {exc.code}") from None


def lead_record_from_meta(lead: dict) -> dict:
    """map a Lead Ads form's answers onto a Request. Standard questions use
    Meta's keys (full_name, email, phone_number, street_address...); custom
    questions are matched by keywords in their field id."""
    answers: dict[str, list[str]] = {}
    for field in lead.get("field_data") or []:
        if isinstance(field, dict):
            answers[_str(field.get("name")).lower()] = [_str(v) for v in field.get("values") or [] if _str(v)]

    def first(*keys: str) -> str:
        for key in keys:
            if answers.get(key):
                return answers[key][0]
        return ""

    used: set[str] = set()
    name = first("full_name") or " ".join(p for p in (first("first_name"), first("last_name")) if p)
    used |= {"full_name", "first_name", "last_name", "email", "phone_number", "phone"}
    address_keys = ("street_address", "city", "state", "province", "zip_code", "post_code", "postal_code")
    address = ", ".join(first(k) for k in address_keys if first(k))
    used |= set(address_keys)
    preferred = None
    services: list[str] = []
    notes = []
    for key, values in answers.items():
        if key in used or not values:
            continue
        joined = ", ".join(values)
        if preferred is None and ("contact" in key or "prefer" in key or "reach" in key):
            low = joined.lower()
            preferred = "email" if "email" in low else "call" if "call" in low or "phone" in low else \
                "text" if "text" in low or "sms" in low else None
            if preferred:
                continue
        if "service" in key or "interest" in key or "need" in key:
            services += [v for value in values for v in re.split(r"\s*[,;]\s*", value) if v]
            continue
        notes.append(f"{key.replace('_', ' ').strip().capitalize()}: {joined}")
    phone, email = first("phone_number", "phone"), first("email")
    return {
        "name": name or "Meta lead", "email": email, "phone": phone, "address": address,
        "description": "\n".join(notes), "services": services[:20],
        "preferredContact": preferred or ("text" if phone else "email"),
    }


@router.post("/meta/webhook")
@limiter.limit("300/minute")
async def meta_webhook(request: Request) -> dict:
    from app.api.v1.routes.integrations import _create_once

    body = await request.body()
    secret = settings.meta_app_secret
    if not secret or not settings.meta_page_access_token:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE, detail="Not configured.")
    expected = hmac.new(secret.encode(), body, hashlib.sha256).hexdigest()
    signature = request.headers.get("x-hub-signature-256", "")
    if not hmac.compare_digest(expected, signature.removeprefix("sha256=")):
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Invalid signature.")
    payload = json.loads(body or b"{}")
    created_ids = []
    for entry in payload.get("entry") or []:
        for change in entry.get("changes") or []:
            if change.get("field") != "leadgen":
                continue
            leadgen_id = _str((change.get("value") or {}).get("leadgen_id"))
            if not leadgen_id or not re.fullmatch(r"\d{1,40}", leadgen_id):
                continue
            doc_id = f"meta-{leadgen_id}"
            if _get("requests", doc_id) is not None:
                continue  # Meta retries deliveries
            try:
                lead = _meta_lead(leadgen_id)
            except Exception as exc:
                logger.warning("Meta lead %s not fetched (%s)", leadgen_id, exc)
                raise HTTPException(status_code=status.HTTP_502_BAD_GATEWAY, detail="Lead fetch failed.") from None
            mapped = lead_record_from_meta(lead)
            created_at = _as_datetime(lead.get("created_time")) or _now()
            record = {
                # same shape as the Flutter Request model (models/request.dart)
                "id": doc_id, "clientId": None, **mapped, "photoUrls": [], "status": "new",
                "createdAt": created_at, "convertedEstimateId": None, "declineReason": "",
                "smsOptIn": False, "source": "meta", "sourceId": leadgen_id,
                "sourceDetail": {"formId": _str(lead.get("form_id")), "adId": _str(lead.get("ad_id"))},
            }
            if _create_once("requests", doc_id, record):
                created_ids.append(doc_id)
                # replay of an old lead (e.g. Meta's 36h retries): save quietly
                comms.intake(doc_id, first_contact=_now() - created_at < timedelta(hours=48))
    return {"ok": True, "created": created_ids}


# ---------- lead send queue ----------

def _from_scheduler(request: Request, path: str = "lead-outbox/run") -> bool:
    """a Google-signed OIDC token for this exact URL, from the scheduler's
    service account (Cloud Scheduler adds it; nobody else can mint one)"""
    expected = settings.lead_outbox_scheduler_email.strip().lower()
    auth = request.headers.get("authorization", "")
    if not expected or not auth.lower().startswith("bearer "):
        return False
    from google.auth.transport import requests as google_requests
    from google.oauth2 import id_token

    audience = settings.public_api_base_url.rstrip("/") + "/api/v1/integrations/" + path
    try:
        claims = id_token.verify_oauth2_token(auth[7:].strip(), google_requests.Request(), audience)
    except Exception:
        return False
    return claims.get("email_verified") is True and _str(claims.get("email")).lower() == expected


@router.post("/lead-outbox/run")
@limiter.limit("30/minute")
async def run_lead_outbox(request: Request) -> dict:
    if not settings.lead_outbox_scheduler_email:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE, detail="Not configured.")
    if not _from_scheduler(request):
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Not allowed.")
    result: dict = {"ok": True, **outbox.run_due()}
    for label, job in (("autoReplySweep", autoreply.sweep), ("followUps", autoreply.followups_daily)):
        try:
            result[label] = job()
        except Exception:
            logger.exception("lead auto-reply %s failed", label)
    try:  # online quote approvals still not scheduled the next day
        from app.services import quote_link_service

        result["quoteScheduleReminders"] = quote_link_service.remind_unscheduled()
    except Exception:
        logger.exception("quote schedule reminders failed")
    try:  # mowing: bill finished mows, seasonal-interest reminders
        from app.services import mowing_service

        result["mowing"] = mowing_service.run_due()
    except Exception:
        logger.exception("mowing jobs failed")
    return result


@router.post("/lead-autoreply/run")
@limiter.limit("120/minute")
async def run_lead_autoreply(request: Request) -> dict:
    if not settings.lead_outbox_scheduler_email:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE, detail="Not configured.")
    if not _from_scheduler(request, "lead-autoreply/run"):
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Not allowed.")
    request_id = _str((json.loads(await request.body() or b"{}") or {}).get("requestId"))
    if not request_id:
        raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="requestId required.")
    return {"ok": True, "result": autoreply.process(request_id)}
