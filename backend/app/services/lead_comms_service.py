"""Lead and client conversations: the log, the first reply, and follow-ups.

Every text, call and email with a lead or client is copied into the
owner-only `comms_log` collection. The actual conversation happens on the
real platform: texts and calls on the business's Quo line, email in the
info@ mailbox. Anchor never messages people in-app for this.

Where log entries come from:
- Anchor's own sends (first replies, and messages the assistant sends via
  send_lead_message): logged at send time.
- Quo webhooks (routes/lead_webhooks.py): every text in or out of the Quo
  line, and every call, including the owner's own from the Quo app.
- The info@ Gmail log script (integrations/gmail-log/): every email to or
  from a known lead or client, including the owner's own.
- The assistant's log_lead_message tool, for anything the above missed.

Entries are matched to a request (and/or client) by phone number or email.
Anything that matches neither is dropped, never stored.

The first reply follows the lead's preferred contact: text or call → a text
from the Quo line, email → an email from info@ (BCC'd to info@). After that,
the assistant follows up on day 2 and day 4 after the first reply, and stops
as soon as the lead replies, the request is declined, or an estimate or job
exists for them (lead_inbox computes all of this).
"""

from __future__ import annotations

import hashlib
import html
import logging
import re
import time
import uuid
from datetime import datetime, timedelta, timezone
from email.utils import parseaddr
from typing import Any, Optional

from app.core.config import settings
from app.repositories.firestore_repository import FirestoreRepository
from app.services import quo_service
from app.services.anchor_data_service import (
    BUSINESS_TZ,
    AnchorDataError,
    _all,
    _as_datetime,
    _clip,
    _get,
    _iso,
    _now,
    _str,
    _where,
)

logger = logging.getLogger(__name__)

LOG = "comms_log"
CHANNELS = {"text", "email", "call"}
FOLLOW_UP_DAYS = (2, 4)  # days after the first reply
NEW_LEAD_WINDOW = timedelta(days=14)  # older uncontacted leads aren't surfaced
FIRST_CONTACT_COOLDOWN = timedelta(hours=24)  # one first reply per phone/email
_STOP_WORDS = {"stop", "stopall", "unsubscribe", "cancel", "end", "quit", "stop all"}
_MAX_OUTBOUND_PER_DAY = 6
_MIN_GAP = timedelta(minutes=2)
_PLACEHOLDER_EMAIL = "@no-login.internal"


# ---------- keys and matching ----------

def phone_key(value: Any) -> str:
    digits = re.sub(r"\D", "", _str(value))
    return digits[-10:] if len(digits) >= 10 else ""


def email_key(value: Any) -> str:
    address = parseaddr(_str(value))[1].strip().lower()
    return "" if (not address or "@" not in address or address.endswith(_PLACEHOLDER_EMAIL)) else address


def to_e164(value: Any) -> Optional[str]:
    raw = _str(value)
    digits = re.sub(r"\D", "", raw)
    if raw.startswith("+") and 8 <= len(digits) <= 15:
        return f"+{digits}"
    if len(digits) == 10:
        return f"+1{digits}"
    if len(digits) == 11 and digits.startswith("1"):
        return f"+{digits}"
    return None


_index_cache: dict[str, Any] = {"at": 0.0, "value": None}
_INDEX_TTL = 600  # seconds; a miss tops up with anything new (see _index)


def _add_request(value: dict, r: dict) -> None:
    rid = _str(r.get("id"))
    if rid and rid in value["_ids"]:
        return
    value["_ids"].add(rid)
    for key, table in ((phone_key(r.get("phone")), value["phone"]), (email_key(r.get("email")), value["email"])):
        if key:
            table.setdefault(key, []).append(r)


def _add_client(value: dict, c: dict) -> None:
    cid = _str(c.get("id"))
    if pk := phone_key(c.get("phone_number") or c.get("phone")):
        value["client_phone"].setdefault(pk, cid)
    if ek := email_key(c.get("email")):
        value["client_email"].setdefault(ek, cid)


def _created_since(collection: str, fields: tuple[str, ...], since: datetime) -> list[dict]:
    """docs created after `since` (one cheap range query per field)"""
    db = FirestoreRepository(collection).db
    if db is None:
        return []
    from google.cloud.firestore_v1.base_query import FieldFilter

    rows = []
    for field in fields:
        for doc in db.collection(collection).where(filter=FieldFilter(field, ">", since)).stream():
            rows.append((doc.to_dict() or {}) | {"id": doc.id})
    return rows


def _index(fresh: bool = False) -> dict:
    """phone/email → requests and clients. Kept for 10 minutes; `fresh`
    (a lookup that found nothing) reads only what was created since, so an
    unknown caller or spam text doesn't reread every request and client.
    The project is on Firebase's free plan (50k reads a day)."""
    cached, age = _index_cache["value"], time.time() - _index_cache["at"]
    if cached is not None and age < _INDEX_TTL and FirestoreRepository("requests").db is not None:
        if fresh:
            since = datetime.fromtimestamp(_index_cache["at"], timezone.utc) - timedelta(minutes=10)
            for r in _created_since("requests", ("createdAt",), since):
                _add_request(cached, r)
            for c in _created_since("client_signups", ("created_at", "createdAt"), since):
                _add_client(cached, c)
        return cached
    if cached is not None and age < 60 and not fresh:
        return cached
    value: dict[str, Any] = {"phone": {}, "email": {}, "client_phone": {}, "client_email": {}, "_ids": set()}
    for r in _all("requests"):
        _add_request(value, r)
    for c in _all("client_signups"):
        _add_client(value, c)
    _index_cache.update(at=time.time(), value=value)
    return value


def _best_request(rows: list[dict]) -> Optional[dict]:
    if not rows:
        return None
    epoch = datetime.min.replace(tzinfo=timezone.utc)

    def rank(r: dict):
        # the open request the conversation is already happening on wins
        # over a later duplicate submission from the same person
        contact = r.get("contact") or {}
        active = _as_datetime(contact.get("lastInboundAt")) or _as_datetime(contact.get("lastOutboundAt")) \
            or _as_datetime(contact.get("firstContactAt"))
        return ((_str(r.get("status")) or "new") != "declined", active is not None, active or epoch,
                _as_datetime(r.get("createdAt")) or epoch)

    return max(rows, key=rank)


def _client_for_request(request: dict) -> Optional[str]:
    if _str(request.get("clientId")):
        return _str(request.get("clientId"))
    estimate_id = _str(request.get("convertedEstimateId"))
    if estimate_id:
        estimate = _get("estimates", estimate_id)
        if estimate and _str(estimate.get("clientId")):
            return _str(estimate.get("clientId"))
    return None


def match(phone: Any = None, email: Any = None, fresh: bool = False) -> tuple[Optional[dict], Optional[str]]:
    """(request, client id) for a phone number or email; (None, None) if neither knows it"""
    idx = _index(fresh)
    pk, ek = phone_key(phone), email_key(email)
    request = _best_request((idx["phone"].get(pk, []) if pk else []) + (idx["email"].get(ek, []) if ek else []))
    client_id = (_client_for_request(request) if request else None) or \
        (idx["client_phone"].get(pk) if pk else None) or (idx["client_email"].get(ek) if ek else None)
    if request is None and client_id is None and not fresh:
        return match(phone, email, fresh=True)  # something created in the last minute
    return request, client_id


EMAIL_INDEX_DOC = ("comms_index", "emails")
EMAIL_INDEX_REBUILD = timedelta(hours=6)


def known_emails() -> list[str]:
    """the Gmail log script asks for this every 5 minutes. Rereading every
    request and client each time cost ~288 x (requests + clients) reads a
    day, a big share of the free plan's 50k. So the list is saved in one doc
    (comms_index/emails), rebuilt in full every 6 hours, and in between only
    requests/clients created since that build are read (a few reads)."""
    repo = FirestoreRepository(EMAIL_INDEX_DOC[0])
    if repo.db is None:
        idx = _index(fresh=True)
        return sorted(set(idx["email"]) | set(idx["client_email"]))
    now = datetime.now(timezone.utc)
    ref = repo.db.collection(EMAIL_INDEX_DOC[0]).document(EMAIL_INDEX_DOC[1])
    snap = ref.get()
    saved = snap.to_dict() if snap.exists else {}
    built = _as_datetime((saved or {}).get("builtAt"))
    if not built or now - built > EMAIL_INDEX_REBUILD:
        idx = _index(fresh=True)
        emails = sorted(set(idx["email"]) | set(idx["client_email"]))
        ref.set({"emails": emails, "builtAt": now})
        return emails
    emails = set((saved or {}).get("emails") or [])
    since = built - timedelta(minutes=10)
    for row in _created_since("requests", ("createdAt",), since) + \
            _created_since("client_signups", ("created_at", "createdAt"), since):
        if key := email_key(row.get("email")):
            emails.add(key)
    return sorted(emails)


# ---------- the log ----------

def _doc_id(external_id: Optional[str], source: str) -> str:
    if external_id:
        return f"{source}-{hashlib.sha256(external_id.strip().encode()).hexdigest()[:32]}"
    return f"{source}-{uuid.uuid4().hex}"


def strip_quoted(text: str) -> str:
    """drop the quoted history under an email reply"""
    lines = []
    for line in _str(text).replace("\r\n", "\n").split("\n"):
        stripped = line.strip()
        if stripped.startswith(">"):
            continue
        if re.match(r"^On .+ wrote:$", stripped) or stripped.startswith("-----Original Message-----") \
                or re.match(r"^From: .+", stripped) and lines and not lines[-1].strip():
            break
        lines.append(line)
    return "\n".join(lines).strip()


def _norm(text: str) -> str:
    return " ".join(_str(text).lower().split())[:300]


def log_message(*, channel: str, direction: str, body: str, request: Optional[dict] = None,
                client_id: Optional[str] = None, counterpart: str = "", sent_by: str = "",
                kind: str = "message", source: str = "assistant", external_id: Optional[str] = None,
                at: Optional[datetime] = None, subject: str = "", message_id_header: str = "",
                call: Optional[dict] = None) -> tuple[bool, dict]:
    """add one entry; (created, entry). Never stores an entry that matches
    neither a request nor a client. Dedupes on external_id, and on identical
    text in the same direction within 15 minutes (the same message seen by
    two sources)."""
    if channel not in CHANNELS or direction not in {"inbound", "outbound"}:
        raise AnchorDataError("Bad channel or direction.")
    request_id = _str((request or {}).get("id")) or None
    if request_id is None and not client_id:
        raise AnchorDataError("A log entry needs a request or a client.")
    at = at or _now()
    entry_id = _doc_id(external_id, source)
    repo = FirestoreRepository(LOG)
    if external_id and repo.get_by_id(entry_id) is not None:
        return False, repo.get_by_id(entry_id) | {"id": entry_id}
    if channel != "call" and body.strip():
        scope = _where(LOG, "requestId", request_id) if request_id else _where(LOG, "clientId", client_id)
        for e in scope:
            when = _as_datetime(e.get("at"))
            if (e.get("channel") == channel and e.get("direction") == direction and when
                    and abs((when - at).total_seconds()) < 900 and _norm(e.get("body")) == _norm(body)):
                return False, e
    entry = {
        "id": entry_id, "requestId": request_id, "clientId": client_id or None,
        "channel": channel, "direction": direction, "body": _clip(body, 10000), "subject": _clip(subject, 300),
        "counterpart": _clip(counterpart, 200), "sentBy": sent_by or ("lead" if direction == "inbound" else ""),
        "kind": kind, "source": source, "externalId": external_id, "messageIdHeader": message_id_header or None,
        "call": call, "at": at, "createdAt": _now(),
    }
    repo.create_with_id(entry_id, entry)
    if request_id:
        refresh_summary(request_id)
    try:  # a lead wrote in: schedule Claude's reply (lead_autoreply_service.py)
        from app.services import lead_autoreply_service

        lead_autoreply_service.inbound_logged(entry)
    except Exception:
        logger.exception("couldn't hand the message to auto-reply")
    return True, entry


def _logs_for(request_id: str) -> list[dict]:
    epoch = datetime.min.replace(tzinfo=timezone.utc)
    return sorted(_where(LOG, "requestId", request_id), key=lambda e: _as_datetime(e.get("at")) or epoch)


def _summary(logs: list[dict]) -> dict:
    outbound = [e for e in logs if e.get("direction") == "outbound"]
    inbound = [e for e in logs if e.get("direction") == "inbound"]
    first_out = _as_datetime(outbound[0].get("at")) if outbound else None
    replied = bool(first_out and any((_as_datetime(e.get("at")) or first_out) > first_out for e in inbound))
    last = logs[-1] if logs else {}
    return {
        "messageCount": len(logs),
        "firstContactAt": first_out,
        "lastOutboundAt": _as_datetime(outbound[-1].get("at")) if outbound else None,
        "lastInboundAt": _as_datetime(inbound[-1].get("at")) if inbound else None,
        "lastDirection": last.get("direction"),
        "lastChannel": last.get("channel"),
        "followUps": sum(1 for e in outbound if e.get("kind") == "follow_up"),
        "leadReplied": replied,
        "optedOutOfTexts": _opted_out(logs),
    }


def refresh_summary(request_id: str) -> None:
    """denormalized onto the request so the Requests inbox can show status
    without reading the log"""
    summary = _summary(_logs_for(request_id))
    current = (_get("requests", request_id) or {}).get("contact") or {}
    summary["intakeAt"] = current.get("intakeAt")
    FirestoreRepository("requests").update(request_id, {"contact": summary})


def _opted_out(logs: list[dict]) -> bool:
    return any(e.get("direction") == "inbound" and e.get("channel") == "text"
               and _str(e.get("body")).strip().lower().rstrip(".!") in _STOP_WORDS for e in logs)


def entry_out(e: dict) -> dict:
    out = {
        "id": _str(e.get("id")), "at": _iso(e.get("at")), "channel": e.get("channel"),
        "direction": e.get("direction"), "from": "lead" if e.get("direction") == "inbound" else
        (_str(e.get("sentBy")) or "business"), "kind": e.get("kind"), "source": e.get("source"),
        "subject": _str(e.get("subject")) or None, "body": _str(e.get("body")),
    }
    if e.get("call"):
        out["call"] = e["call"]
    return out


# ---------- business details ----------

def _owner() -> dict:
    return FirestoreRepository("owner_settings").get_by_id("default") or {}


def business_name() -> str:
    return _str(_owner().get("company_name")) or "our team"


def sender_name() -> str:
    name, address = parseaddr(settings.client_from_email)
    return name or business_name()


def _first_name(name: str) -> str:
    parts = _str(name).split()
    return parts[0].capitalize() if parts else "there"


def _services_phrase(services: list) -> str:
    items = [s.strip().lower() for s in services or [] if isinstance(s, str) and s.strip()]
    if not items:
        return ""
    return items[0] if len(items) == 1 else ", ".join(items[:-1]) + " and " + items[-1]


def _html(text: str) -> str:
    paragraphs = [p.strip() for p in _str(text).replace("\r\n", "\n").split("\n\n") if p.strip()]
    return "".join(f"<p>{html.escape(p).replace(chr(10), '<br>')}</p>" for p in paragraphs)


# ---------- sending ----------

def _send_text(request: dict, body: str, kind: str, sent_by: str) -> dict:
    to = to_e164(request.get("phone"))
    if not to:
        raise AnchorDataError("This lead has no usable phone number.")
    message = quo_service.send_text(to, body)
    _, entry = log_message(channel="text", direction="outbound", body=body, request=request,
                           client_id=_client_for_request(request), counterpart=to, sent_by=sent_by, kind=kind,
                           source="quo", external_id=_str(message.get("id")) or None)
    return entry


class ClientTextHeld(RuntimeError):
    """a text to a client wasn't sent (no Quo yet, or they replied STOP)"""


def send_client_text(to: str, body: str, kind: str = "message", sent_by: str = "anchor") -> dict:
    """a text to a client or lead, from the Quo business line only. Raises
    ClientTextHeld while Quo isn't connected (never falls back to Twilio,
    which is for employees) or when they've texted STOP. Logged to their
    conversation when Anchor knows the number."""
    to = to_e164(to) or ""
    if not to:
        raise ClientTextHeld("No usable phone number.")
    if not quo_service.configured():
        raise ClientTextHeld("Waiting on Quo.")
    request, client_id = match(phone=to)
    logs = _logs_for(_str(request.get("id"))) if request else []
    if client_id:
        logs += _where(LOG, "clientId", client_id)
    if _opted_out(logs):
        raise ClientTextHeld("They replied STOP.")
    message = quo_service.send_text(to, body)
    if request or client_id:
        _, entry = log_message(channel="text", direction="outbound", body=body, request=request,
                               client_id=client_id, counterpart=to, sent_by=sent_by, kind=kind,
                               source="quo", external_id=_str(message.get("id")) or None)
        return entry
    return {"to": to, "externalId": _str(message.get("id"))}


def _thread_ids(request_id: str) -> list[str]:
    """Message-IDs of every email in this lead's conversation, oldest first"""
    ids: list[str] = []
    for e in _logs_for(request_id):
        mid = _str(e.get("messageIdHeader"))
        if e.get("channel") == "email" and mid and mid not in ids:
            ids.append(mid)
    return ids


def _send_email(request: dict, body: str, subject: str, kind: str, sent_by: str) -> dict:
    """always continues the lead's existing thread: In-Reply-To the latest
    email, References the whole chain, and "Re:" the thread's subject. Our
    own Message-ID is set here and corrected by the Gmail log script if the
    mail provider changed it (lead_webhooks.gmail_messages)."""
    from app.services.email_service import EmailService

    to = email_key(request.get("email"))
    if not to:
        raise AnchorDataError("This lead has no usable email address.")
    entry_id = f"resend-{uuid.uuid4().hex}"
    domain = (parseaddr(settings.client_from_email)[1] or "anchor.local").split("@")[-1]
    message_id = f"<{entry_id}@{domain}>"
    headers = {"X-Anchor-Log-Id": entry_id, "Message-ID": message_id}
    chain = _thread_ids(_str(request.get("id")))
    if chain:
        headers["In-Reply-To"] = chain[-1]
        headers["References"] = " ".join(chain[-20:])
    EmailService().send_client_email(to, subject, _html(body), body, bcc=settings.lead_bcc_email, headers=headers)
    _, entry = log_message(channel="email", direction="outbound", body=body, request=request,
                           client_id=_client_for_request(request), counterpart=to, sent_by=sent_by, kind=kind,
                           source="resend", external_id=entry_id, subject=subject, message_id_header=message_id)
    return entry


def record_sent_message_id(anchor_log_id: str, message_id: str) -> bool:
    """the Gmail log saw one of Anchor's own emails: keep its real Message-ID
    so later replies thread onto it"""
    if not anchor_log_id or not message_id:
        return False
    for e in _where(LOG, "externalId", anchor_log_id):
        if _str(e.get("messageIdHeader")) != message_id:
            FirestoreRepository(LOG).update(_str(e.get("id")), {"messageIdHeader": message_id})
            return True
    return False


def _default_subject(request: dict) -> str:
    logs = _logs_for(_str(request.get("id")))
    last_subject = next((_str(e.get("subject")) for e in reversed(logs)
                         if e.get("channel") == "email" and _str(e.get("subject"))), "")
    if last_subject:
        return last_subject if last_subject.lower().startswith("re:") else f"Re: {last_subject}"
    return f"Your {business_name()} quote request"


def default_channel(request: dict, logs: Optional[list[dict]] = None) -> str:
    """the lead's own channel: whatever they last wrote on, else their preference"""
    logs = logs if logs is not None else _logs_for(_str(request.get("id")))
    last_in = next((e for e in reversed(logs) if e.get("direction") == "inbound" and e.get("channel") != "call"),
                   None)
    if last_in:
        return last_in["channel"]
    prefers_email = _str(request.get("preferredContact")) == "email"
    has_phone, has_email = bool(to_e164(request.get("phone"))), bool(email_key(request.get("email")))
    if prefers_email and has_email or not has_phone:
        return "email"
    return "text"


# ---------- first reply ----------

def _first_text(request: dict) -> str:
    services = _services_phrase(request.get("services"))
    about = f" about {services}" if services else ""
    follow = ("We'll give you a call shortly, or just reply here if texting is easier."
              if _str(request.get("preferredContact")) == "call"
              else "We'll follow up shortly to set up your quote. Feel free to reply here with any questions or photos.")
    return (f"Hi {_first_name(request.get('name'))}, this is {business_name()}. Thanks for reaching out{about}! "
            f"{follow} Reply STOP to opt out.")


def _first_email(request: dict) -> tuple[str, str]:
    services = _services_phrase(request.get("services"))
    about = f" about {services}" if services else ""
    body = (f"Hi {_first_name(request.get('name'))},\n\n"
            f"Thanks for reaching out to {business_name()}{about}! We got your request and will follow up "
            f"shortly to set up your quote.\n\n"
            f"If you have photos of the area or anything else to add, just reply to this email.\n\n"
            f"{sender_name()}")
    return f"Your {business_name()} quote request", body


def _claim_intake(request_id: str) -> bool:
    """mark the request's first reply as handled, exactly once"""
    repo = FirestoreRepository("requests")
    if repo.db is None:
        doc = repo.get_by_id(request_id) or {}
        if (doc.get("contact") or {}).get("intakeAt"):
            return False
        repo.update(request_id, {"contact": (doc.get("contact") or {}) | {"intakeAt": _now()}})
        return True
    from google.cloud import firestore

    ref = repo.db.collection("requests").document(request_id)

    @firestore.transactional
    def claim(tx) -> bool:
        snap = ref.get(transaction=tx)
        contact = (snap.to_dict() or {}).get("contact") or {}
        if not snap.exists or contact.get("intakeAt"):
            return False
        tx.set(ref, {"contact": contact | {"intakeAt": _now()}}, merge=True)
        return True

    return claim(repo.db.transaction())


def _recently_contacted(request: dict) -> bool:
    """another request from the same phone/email already got a first reply
    in the last day (a double submission, or someone abusing the public form)"""
    pk, ek = phone_key(request.get("phone")), email_key(request.get("email"))
    cutoff = _now() - FIRST_CONTACT_COOLDOWN
    for r in _all("requests"):
        if _str(r.get("id")) == _str(request.get("id")):
            continue
        if (pk and phone_key(r.get("phone")) == pk) or (ek and email_key(r.get("email")) == ek):
            first = _as_datetime(((r.get("contact") or {}).get("firstContactAt")))
            if first and first > cutoff:
                return True
    return False


def send_first_contact(request: dict) -> Optional[dict]:
    """the automatic first reply; None when skipped. Never raises."""
    if _recently_contacted(request):
        logger.info("First contact skipped for %s: same person contacted recently", request.get("id"))
        return None
    channel = default_channel(request, [])
    try:
        if channel == "text":
            if quo_service.configured():
                return _send_text(request, _first_text(request), "first_contact", "anchor")
            # no Quo yet: hold. The Twilio number is for employees only
            # (owner's rule, 2026-12-14); the owner still gets the new-lead alert.
            logger.info("First text for %s held: waiting on Quo", request.get("id"))
            return None
        subject, body = _first_email(request)
        return _send_email(request, body, subject, "first_contact", "anchor")
    except Exception as exc:
        logger.warning("First contact for %s not sent (%s)", request.get("id"), type(exc).__name__)
        return None


def notify_owner_new_lead(record: dict) -> None:
    """the owner's new-lead text and email (best effort)"""
    from app.services.email_service import EmailService
    from app.services.sms_service import SmsService

    owner = _owner()
    services = [s for s in record.get("services") or [] if isinstance(s, str)]
    summary = (f"Services: {', '.join(services)}. " if services else "") + _str(record.get("description"))
    source = {"website": "website", "meta": "Meta ad", "assistant": "email/other", "app": "app"}.get(
        _str(record.get("source")) or "app", _str(record.get("source")))
    pref = {"call": "Call", "text": "Text", "email": "Email"}.get(_str(record.get("preferredContact")), "Any")
    if owner_phone := to_e164(owner.get("phone")):
        try:
            SmsService().send_templated_sms(owner_phone, "owner-new-lead", {
                "name": _str(record.get("name")), "preferred_contact": f"{pref}, via {source}",
                "phone": _str(record.get("phone")) or "none", "email": _str(record.get("email")) or "none",
                "address": _str(record.get("address")) or "none",
                "description": _clip(" ".join(summary.split()), 160), "link": settings.frontend_base_url})
        except Exception as exc:
            logger.warning("Owner new-lead SMS not sent (%s)", type(exc).__name__)
    if owner_email := _str(owner.get("email")):
        try:
            EmailService().send_templated_email(owner_email, "owner-new-lead", {
                "name": _str(record.get("name")), "client_email": _str(record.get("email")) or "no email given",
                "description": f"[{source}] {summary}"})
        except Exception as exc:
            logger.warning("Owner new-lead email not sent (%s)", type(exc).__name__)


def intake(request_id: str, first_contact: bool = True) -> dict:
    """a new lead arrived: alert the owner and send the first reply, once"""
    if not _claim_intake(request_id):
        return {"handled": False}
    request = _get("requests", request_id)
    if request is None:
        return {"handled": False}
    request = request | {"id": request_id}
    _index_cache["value"] = None
    notify_owner_new_lead(request)
    entry = send_first_contact(request) if first_contact else None
    return {"handled": True, "firstContact": entry_out(entry) if entry else None}


# ---------- the assistant's view ----------

def _has_work(request: dict, estimates: list[dict], jobs: list[dict]) -> bool:
    """an estimate or job exists for this lead (so follow-ups stop)"""
    if _str(request.get("status")) == "converted" or _str(request.get("convertedEstimateId")):
        return True
    rid = _str(request.get("id"))
    if any(_str(e.get("sourceRequestId")) == rid for e in estimates):
        return True
    _, client_id = match(request.get("phone"), request.get("email"))
    client_ids = {c for c in (client_id, _client_for_request(request)) if c}
    if not client_ids:
        return False
    since = (_as_datetime(request.get("createdAt")) or _now()) - timedelta(days=1)
    for row in estimates + jobs:
        if _str(row.get("clientId")) in client_ids and (_as_datetime(row.get("createdAt")) or since) >= since:
            return True
    return False


def lead_state(request: dict, logs: list[dict], estimates: list[dict], jobs: list[dict],
               now: Optional[datetime] = None) -> dict:
    now = now or _now()
    summary = _summary(logs)
    status = _str(request.get("status")) or "new"
    has_work = _has_work(request, estimates, jobs)
    first = summary["firstContactAt"]
    messages = [e for e in logs if e.get("channel") != "call"]
    last = messages[-1] if messages else None
    awaiting = bool(last and last.get("direction") == "inbound")
    stop_reason = ("declined" if status == "declined" else "estimate or job exists" if has_work
                   else "lead replied" if summary["leadReplied"] else None)
    next_follow_up = None
    if first and not stop_reason and summary["followUps"] < len(FOLLOW_UP_DAYS):
        due_day = first.astimezone(BUSINESS_TZ).date() + timedelta(days=FOLLOW_UP_DAYS[summary["followUps"]])
        next_follow_up = {"number": summary["followUps"] + 1, "dueOn": due_day.isoformat(),
                          "due": now.astimezone(BUSINESS_TZ).date() >= due_day}
    return {
        "status": status, "hasEstimateOrJob": has_work, "stopFollowUps": stop_reason,
        "firstContactAt": _iso(first), "followUpsSent": summary["followUps"], "leadReplied": summary["leadReplied"],
        "awaitingReply": awaiting and status != "declined",
        "lastMessageAt": _iso(last.get("at")) if last else None,
        "nextFollowUp": next_follow_up, "defaultChannel": default_channel(request, logs),
        "optedOutOfTexts": summary["optedOutOfTexts"],
    }


def _lead_row(request: dict, state: dict, logs: list[dict]) -> dict:
    last = next((e for e in reversed(logs) if e.get("channel") != "call"), None)
    return {"requestId": _str(request.get("id")), "name": _str(request.get("name")),
            "source": _str(request.get("source")) or "app", "services": request.get("services") or [],
            "preferredContact": _str(request.get("preferredContact")) or None,
            "createdAt": _iso(request.get("createdAt")), "lastMessage": entry_out(last) if last else None,
            **{k: state[k] for k in ("defaultChannel", "followUpsSent", "nextFollowUp", "hasEstimateOrJob")}}


def lead_inbox(now: Optional[datetime] = None) -> dict:
    from app.services import lead_outbox_service as outbox

    now = now or _now()
    estimates = [e for e in _all("estimates") if _str(e.get("status")) != "denied"]
    jobs = _all("scheduled_work")
    queued_by_request = outbox.all_queued()
    awaiting, follow_ups, uncontacted, queued = [], [], [], []
    for request in _all("requests"):
        status = _str(request.get("status")) or "new"
        if status == "declined":
            continue
        logs = _logs_for(_str(request.get("id")))
        created = _as_datetime(request.get("createdAt")) or now
        if not logs and (status != "new" or now - created > NEW_LEAD_WINDOW):
            continue
        state = lead_state(request, logs, estimates, jobs, now)
        pending = queued_by_request.get(_str(request.get("id")))
        if pending:  # already handled until it sends or is cancelled
            queued.append(_lead_row(request, state, logs) | {"queuedMessage": outbox.out(pending)})
        elif state["awaitingReply"]:
            awaiting.append(_lead_row(request, state, logs))
        elif state["nextFollowUp"] and state["nextFollowUp"]["due"]:
            follow_ups.append(_lead_row(request, state, logs))
        elif not state["firstContactAt"] and status == "new" and not state["hasEstimateOrJob"]:
            uncontacted.append(_lead_row(request, state, logs))
    return {"awaitingReply": awaiting, "followUpsDue": follow_ups, "notYetContacted": uncontacted,
            "queued": queued, "today": now.astimezone(BUSINESS_TZ).date().isoformat()}


def conversation(request_id: str) -> dict:
    from app.services.anchor_data_service import _request_out

    request = _get("requests", request_id)
    if request is None:
        raise AnchorDataError(f"No request with id {request_id!r}.")
    request = request | {"id": request_id.strip()}
    logs = _logs_for(request["id"])
    state = lead_state(request, logs, [e for e in _all("estimates") if _str(e.get("status")) != "denied"],
                       _all("scheduled_work"))
    from app.services import lead_outbox_service as outbox

    pending = outbox.queued_for(request["id"])
    return {"request": _request_out(request), "state": state, "messages": [entry_out(e) for e in logs],
            "queuedMessage": outbox.out(pending) if pending else None}


def check_lead_message(request_id: str, body: str, channel: Optional[str] = None,
                       kind: str = "reply", now: Optional[datetime] = None) -> tuple[dict, dict, str, str]:
    """every rule a message to a lead must pass, without sending anything.
    Returns (request, state, channel, text); raises AnchorDataError."""
    request = _get("requests", request_id)
    if request is None:
        raise AnchorDataError(f"No request with id {request_id!r}.")
    request = request | {"id": request_id.strip()}
    if (_str(request.get("status")) or "new") == "declined":
        raise AnchorDataError("That request is declined; nothing goes out to it.")
    if kind not in {"reply", "follow_up", "first_contact"}:
        raise AnchorDataError("kind must be 'reply', 'follow_up' or 'first_contact'.")
    text = _str(body)
    if not text:
        raise AnchorDataError("The message is empty.")
    now = now or _now()
    logs = _logs_for(request["id"])
    state = lead_state(request, logs, [e for e in _all("estimates") if _str(e.get("status")) != "denied"],
                       _all("scheduled_work"), now)
    if kind == "follow_up":
        if state["stopFollowUps"]:
            raise AnchorDataError(f"No follow-ups: {state['stopFollowUps']}.")
        if not (state["nextFollowUp"] and state["nextFollowUp"]["due"]):
            raise AnchorDataError("No follow-up is due for this lead yet.")
    if kind == "first_contact" and state["firstContactAt"]:
        raise AnchorDataError("This lead already got a first reply; use kind 'reply'.")
    outbound = [e for e in logs if e.get("direction") == "outbound"]
    # a quick second message is only blocked when they haven't written back
    if logs and logs[-1].get("direction") == "outbound" and \
            now - (_as_datetime(logs[-1].get("at")) or now - _MIN_GAP) < _MIN_GAP:
        raise AnchorDataError("A message just went to this lead; wait a couple of minutes.")
    if sum(1 for e in outbound if now - (_as_datetime(e.get("at")) or now) < timedelta(days=1)) >= _MAX_OUTBOUND_PER_DAY:
        raise AnchorDataError("That's enough messages to this lead for one day.")

    channel = channel or state["defaultChannel"]
    if channel == "text":
        if state["optedOutOfTexts"]:
            raise AnchorDataError("This lead texted STOP; don't text them. Use email if they have one.")
        if not quo_service.configured():
            raise AnchorDataError("Texting isn't set up (Quo not configured); use email.")
        if not to_e164(request.get("phone")):
            raise AnchorDataError("This lead has no usable phone number; use email.")
        if len(text) > 1600:
            raise AnchorDataError("A text can be at most 1600 characters.")
    elif channel == "email":
        if not email_key(request.get("email")):
            raise AnchorDataError("This lead has no email address; use text.")
    else:
        raise AnchorDataError("channel must be 'text' or 'email'.")
    return request, state, channel, text


def send_lead_message(request_id: str, body: str, channel: Optional[str] = None,
                      subject: Optional[str] = None, kind: str = "reply", sent_by: str = "claude") -> dict:
    request, _, channel, text = check_lead_message(request_id, body, channel, kind)
    if channel == "text":
        entry = _send_text(request, text, kind, sent_by)
    else:
        has_thread = bool(_thread_ids(request["id"]))
        chosen = _default_subject(request) if has_thread else (_clip(_str(subject), 200) or _default_subject(request))
        entry = _send_email(request, text, chosen, kind, sent_by)
    return {"sent": entry_out(entry), "state": conversation(request["id"])["state"]}
