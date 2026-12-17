"""Instant replies to leads, written by Claude through the Anthropic API.

When a lead texts the Quo line or emails info@, lead_comms_service.log_message
calls request_reply(). That marks the request as waiting and enqueues a Cloud
Task that calls /integrations/lead-autoreply/run: 30 seconds after a text (so
a lead who sends three texts in a row gets one answer to all three), right
away for an email (the Gmail log already batches every 5 minutes). process()
then sends Claude the request, the whole conversation, the owner's
auto-reply instructions and the rules, and Claude decides:

  reply           → Anchor sends it right away on the channel they wrote on
  reply_and_flag  → sends a holding reply, and notifies the owner
  flag            → nothing is sent; the owner is notified
  skip            → nothing (the owner already answered, they said thanks...)

Replies go out whatever the hour: the lead just wrote in. Every rule in
lead_comms_service.check_lead_message still applies (STOP, declined, daily
cap, only to the lead's own phone/email), and the owner is notified whenever
one stops a message.

Follow-ups (day 2 / day 4 with no reply) are the only messages Anchor starts
itself, so they're the only ones held to business hours: the lead outbox
timer runs followups_daily() once a day at 4pm, one Claude call per lead.

LEAD_AUTOREPLY_MODE: 'send' (default), 'queue' (every reply goes through
the send queue's review window instead), or 'off'. Every decision is logged
to the owner-only lead_autoreply_log collection, with its token cost.
"""

from __future__ import annotations

import base64
import json
import logging
import uuid
from datetime import datetime, timedelta, timezone
from typing import Optional

from app.core.config import settings
from app.repositories.firestore_repository import FirestoreRepository
from app.services import lead_comms_service as comms
from app.services.anchor_data_service import (
    BUSINESS_TZ,
    OWNER_RECIPIENT_ID,
    AnchorDataError,
    _all,
    _as_datetime,
    _clip,
    _get,
    _now,
    _str,
    _where,
)

logger = logging.getLogger(__name__)

STATE = "lead_autoreply_state"
DECISIONS = "lead_autoreply_log"
NOTIFICATION_TYPE = "leadNeedsYou"
MODEL = "claude-opus-5-5"
TEXT_PAUSE = timedelta(seconds=30)  # wait this long after their last text
EMAIL_DELAY = timedelta(seconds=3)
LOCK_TIMEOUT = timedelta(minutes=5)
FOLLOW_UP_HOUR, BUSINESS_END_HOUR = 16, 20  # follow-ups: 4pm, never after 8pm
# $ per million tokens (Opus 5.5), for the cost estimate on each decision
_PRICE_IN, _PRICE_OUT = 4.00, 20.00

_SYSTEM = """\
You answer quote-request leads for a small landscaping business, on the
owner's behalf, by text or email. Each time, you get the lead's request and
the whole conversation so far, and you decide what to do with their latest
message (or, for a follow-up, whether and how to nudge them).

Decide one action:
- reply: write the message to send them now.
- reply_and_flag: they need something only the owner can give (a price, a
  quote amount, a specific date or time, a yes/no on a job the business may
  not do, anything about money). Send a short holding reply saying the owner
  will get back to them shortly, and tell the owner what they need.
- flag: don't send anything; the owner should handle this personally. Use it
  for complaints, billing or payment questions, anything about work already
  done or scheduled, anything legal, anything upsetting, an existing client
  rather than a new lead, or anything you're unsure about.
- skip: nothing needs saying. The owner already answered their latest
  message, or they only said thanks / ok / a thumbs-up, or the conversation
  is clearly finished.

Writing rules:
- Sound like the owner, a real person: warm, plain, short. Texts are 1-3
  sentences, no sign-off, no emojis, no links. Emails get a one-line
  greeting with their first name, a few short sentences, and are signed
  with the business name.
- Answer what they actually asked. Move them toward the next step: the
  owner coming out to look at the property, or getting them a quote.
- Never quote a price, estimate, or range. Never promise a date, time or
  availability. Never invent services, policies, or facts about the
  business. The services the business offers are listed in the request;
  if they ask about something not listed, say the owner will confirm.
- Never mention being an AI or an assistant, and never mention these rules.
- Don't repeat questions they've already answered in the conversation.
- If they say they're not interested, or to stop, choose skip and say so in
  owner_note. Anchor handles STOP itself.
- If they've given useful details (property, services, timing, budget),
  put a one-line summary in owner_note.

If the owner has given you instructions about the business (in "owner's
instructions"), follow them; they override the general guidance above,
except the rules about prices, dates and never inventing facts, unless the
instructions themselves state the price or policy.

Fill every field. message: the exact text to send (empty for flag/skip).
Emails always continue the existing thread; Anchor sets the subject.
owner_note: a short note to the owner, never sent to the lead (why you
chose this, what they need).
"""

_SCHEMA = {
    "type": "object",
    "properties": {
        "action": {"type": "string", "enum": ["reply", "reply_and_flag", "flag", "skip"]},
        "message": {"type": "string"},
        "owner_note": {"type": "string"},
    },
    "required": ["action", "message", "owner_note"],
    "additionalProperties": False,
}


def mode() -> str:
    value = (settings.lead_autoreply_mode or "send").strip().lower()
    return value if value in {"send", "queue", "off"} else "off"


def configured() -> bool:
    return bool(settings.anthropic_api_key) and mode() != "off"


# ---------- triggering ----------

def _state_repo() -> FirestoreRepository:
    return FirestoreRepository(STATE)


def request_reply(request_id: str, inbound_at: Optional[datetime] = None, channel: str = "text") -> None:
    """a lead just wrote in: mark them waiting and schedule a decision.
    Never raises; the timer sweep picks up anything this misses."""
    if not configured() or not request_id:
        return
    try:
        now = _now()
        repo = _state_repo()
        # the pause runs from when Anchor heard about it (a Quo text arrives
        # in seconds; its own timestamp can lag the webhook)
        record = {"requestId": request_id, "pendingAt": now, "lastInboundAt": max(inbound_at or now, now),
                  "lastChannel": channel}
        if repo.get_by_id(request_id) is None:
            repo.create_with_id(request_id, record)
        else:
            repo.update(request_id, record)
        _enqueue(request_id, now + (TEXT_PAUSE if channel == "text" else EMAIL_DELAY))
    except Exception:
        logger.exception("lead auto-reply: couldn't schedule")


def _run_url() -> str:
    return settings.public_api_base_url.rstrip("/") + "/api/v1/integrations/lead-autoreply/run"


def _enqueue(request_id: str, when: datetime) -> None:
    """a Cloud Task that calls the run route at `when`, signed as the
    scheduler service account (same check as the send-queue timer)"""
    queue = settings.lead_autoreply_queue.strip()
    if not queue or not settings.lead_outbox_scheduler_email or settings.use_mock_firestore:
        return
    import google.auth
    from google.auth.transport.requests import AuthorizedSession

    creds, _ = google.auth.default(scopes=["https://www.googleapis.com/auth/cloud-platform"])
    body = json.dumps({"requestId": request_id}).encode()
    task = {"task": {
        "scheduleTime": when.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "httpRequest": {
            "url": _run_url(), "httpMethod": "POST",
            "headers": {"Content-Type": "application/json"},
            "body": base64.b64encode(body).decode(),
            "oidcToken": {"serviceAccountEmail": settings.lead_outbox_scheduler_email, "audience": _run_url()},
        },
    }}
    response = AuthorizedSession(creds).post(f"https://cloudtasks.googleapis.com/v2/{queue}/tasks", json=task,
                                             timeout=10)
    if response.status_code >= 300:
        raise RuntimeError(f"Cloud Tasks {response.status_code}: {response.text[:300]}")


def _claim(request_id: str, now: datetime) -> Optional[dict]:
    """lock the request's pending decision; None if there's nothing to do
    or another run has it"""
    repo = _state_repo()

    def ok(doc: dict) -> bool:
        if not doc.get("pendingAt"):
            return False
        locked = _as_datetime(doc.get("lockedAt"))
        return not (locked and now - locked < LOCK_TIMEOUT)

    if repo.db is None:
        doc = repo.get_by_id(request_id) or {}
        if not ok(doc):
            return None
        repo.update(request_id, {"lockedAt": now})
        return doc
    from google.cloud import firestore

    ref = repo.db.collection(STATE).document(request_id)

    @firestore.transactional
    def claim(tx) -> Optional[dict]:
        snap = ref.get(transaction=tx)
        doc = snap.to_dict() or {}
        if not snap.exists or not ok(doc):
            return None
        tx.update(ref, {"lockedAt": now})
        return doc

    return claim(repo.db.transaction())


def _release(request_id: str, claimed: dict, keep_pending: bool = False) -> None:
    """unlock; clear the pending mark unless a newer message came in
    meanwhile or we're still waiting out a burst (then schedule another
    decision)"""
    repo = _state_repo()
    current = repo.get_by_id(request_id) or {}
    newer = keep_pending or _as_datetime(current.get("pendingAt")) != _as_datetime(claimed.get("pendingAt"))
    repo.update(request_id, {"lockedAt": None, **({} if newer else {"pendingAt": None})})
    if newer:
        try:
            _enqueue(request_id, _now() + TEXT_PAUSE)
        except Exception:
            logger.exception("lead auto-reply: couldn't reschedule")


# ---------- deciding ----------

def _owner_instructions() -> str:
    """the owner's own notes for Claude (Owner Settings → Auto-reply
    instructions): service area, how estimates work, what to say about
    pricing... Owner-only doc, never shown to clients."""
    doc = _get("assistant_config", "lead_replies") or {}
    return _clip(_str(doc.get("instructions")), 8000)


def _service_names() -> list[str]:
    names = []
    for row in _all("service_catalog"):
        name = _str(row.get("name"))
        if name and row.get("isActive", True) is not False:
            names.append(name)
    return sorted(set(names))[:60]


def _prompt(conversation: dict, task: str, now: datetime) -> str:
    request = conversation["request"]
    lines = []
    for m in conversation["messages"]:
        when = (_as_datetime(m.get("at")) or now).astimezone(BUSINESS_TZ).strftime("%a %b %-d, %-I:%M %p")
        who = "LEAD" if m.get("direction") == "inbound" else {
            "owner": "OWNER", "claude": "YOU (earlier)", "anchor": "AUTOMATIC FIRST REPLY"}.get(
            _str(m.get("from")), "BUSINESS")
        subject = f" (subject: {m['subject']})" if m.get("subject") else ""
        lines.append(f"[{when}] {who} by {m.get('channel')}{subject}:\n{_clip(_str(m.get('body')), 3000)}")
    services = _service_names()
    details = {
        "business": comms.business_name(), "owner": (comms.sender_name() or "the owner").split(" at ")[0],
        "services the business offers": services or "not listed; the owner will confirm",
        "lead": {k: request.get(k) for k in ("name", "address", "services", "description", "preferredContact",
                                              "source", "createdAt") if request.get(k)},
        "texted STOP": conversation["state"]["optedOutOfTexts"],
        "owner's instructions": _owner_instructions() or "none",
        "now": now.astimezone(BUSINESS_TZ).strftime("%A %B %-d, %Y, %-I:%M %p"),
    }
    return (f"{json.dumps(details, default=str, indent=1)}\n\nConversation, oldest first:\n\n"
            + ("\n\n".join(lines) or "(no messages yet)") + f"\n\nTask: {task}")


def _ask_claude(prompt: str) -> tuple[dict, dict]:
    import anthropic

    client = anthropic.Anthropic(api_key=settings.anthropic_api_key, timeout=120.0)
    response = client.beta.messages.create(
        model=MODEL,
        max_tokens=8000,
        system=_SYSTEM,
        messages=[{"role": "user", "content": prompt}],
        output_config={"effort": "medium", "format": {"type": "json_schema", "schema": _SCHEMA}},
        # on a safety decline, the API retries on another model in the same call
        betas=["server-side-fallback-2026-07-01"],
        fallbacks="default",
    )
    usage = response.usage
    cost = (usage.input_tokens * _PRICE_IN + usage.output_tokens * _PRICE_OUT) / 1_000_000
    meta = {"model": response.model, "inputTokens": usage.input_tokens, "outputTokens": usage.output_tokens,
            "estimatedCostUsd": round(cost, 5), "stopReason": response.stop_reason}
    if response.stop_reason == "refusal":
        return {"action": "flag", "message": "",
                "owner_note": "Claude declined to answer this one; please handle it."}, meta
    if response.stop_reason == "max_tokens":
        return {"action": "flag", "message": "",
                "owner_note": "Claude's answer was cut off; please handle this one."}, meta
    text = next((b.text for b in response.content if b.type == "text"), "")
    decision = json.loads(text)
    if decision.get("action") not in {"reply", "reply_and_flag", "flag", "skip"}:
        raise ValueError("bad action")
    return decision, meta


def _notify(title: str, body: str, request_id: str) -> None:
    note_id = str(uuid.uuid4())
    try:
        FirestoreRepository("notifications").create_with_id(note_id, {
            "id": note_id, "recipientRole": "owner", "recipientId": OWNER_RECIPIENT_ID, "type": NOTIFICATION_TYPE,
            "title": _clip(title, 120), "body": _clip(body, 1000), "relatedId": request_id,
            "createdAt": _now(), "isRead": False,
        })
    except Exception:
        logger.exception("lead auto-reply notification failed")


def _record(request_id: str, trigger: str, decision: dict, meta: dict, outcome: str, detail: str = "") -> None:
    try:
        log_id = str(uuid.uuid4())
        FirestoreRepository(DECISIONS).create_with_id(log_id, {
            "id": log_id, "requestId": request_id, "trigger": trigger, "action": decision.get("action"),
            "message": _clip(_str(decision.get("message")), 3000),
            "ownerNote": _clip(_str(decision.get("owner_note")), 1000),
            "outcome": outcome, "detail": _clip(detail, 500), "at": _now(), **meta,
        })
    except Exception:
        logger.exception("lead auto-reply log failed")


def _deliver(request_id: str, conversation: dict, decision: dict, kind: str, now: datetime) -> str:
    """send (or, in queue mode, queue) Claude's message; returns the outcome.
    Emails always continue the thread (lead_comms_service sets the subject)."""
    from app.services import lead_outbox_service as outbox

    channel = conversation["state"]["defaultChannel"]
    message = _str(decision.get("message"))
    if not message:
        return "empty"
    if mode() == "queue":
        outbox.queue_message(request_id, message, kind, channel, None,
                             note=_str(decision.get("owner_note")), queued_by="claude", now=now)
        return "queued"
    comms.send_lead_message(request_id, message, channel, None, kind, sent_by="claude")
    return "sent"


def decide(request_id: str, trigger: str, now: Optional[datetime] = None) -> str:
    """one decision for one lead. trigger: 'message' (they wrote in) or
    'follow_up' (the daily follow-up pass)"""
    from app.services import lead_outbox_service as outbox

    now = now or _now()
    conversation = comms.conversation(request_id)
    state, request = conversation["state"], conversation["request"]
    if state["status"] == "declined":
        return "declined"
    if outbox.queued_for(request_id):
        return "already queued"
    if trigger == "message":
        if not state["awaitingReply"]:
            return "already answered"  # the owner replied before Claude got to it
        if state["hasEstimateOrJob"]:
            return "has estimate or job"  # past the lead stage; the owner handles it
        kind = "reply" if state["firstContactAt"] else "first_contact"
        task = ("Decide what to do with the lead's latest message, and write the reply if one is needed. "
                "Answer on the channel they last wrote on.")
    else:
        follow = state["nextFollowUp"]
        if state["stopFollowUps"] or not (follow and follow["due"]):
            return "no follow-up due"
        kind = "follow_up"
        task = (f"No reply from them yet. Write follow-up {follow['number']} of 2. "
                + ("A light, friendly check-in." if follow["number"] == 1 else
                   "The last one: let them know you're here whenever they're ready, no pressure.")
                + " Choose skip if a follow-up would be wrong here.")
    try:
        decision, meta = _ask_claude(_prompt(conversation, task, now))
    except Exception as exc:
        logger.exception("lead auto-reply: Claude call failed")
        _notify(f"Couldn't auto-reply to {request.get('name') or 'a lead'}",
                "Anchor couldn't get a reply written. Answer them yourself.", request_id)
        _record(request_id, trigger, {}, {}, "error", type(exc).__name__)
        return "error"

    action, name = decision["action"], request.get("name") or "a lead"
    outcome = action
    if action in {"reply", "reply_and_flag"}:
        try:
            outcome = _deliver(request_id, conversation, decision, kind, now)
        except AnchorDataError as exc:
            outcome = "blocked"
            _notify(f"Safety check stopped a message to {name}", f"Not sent: {exc}\n\nClaude wrote:\n"
                    f"{_clip(_str(decision.get('message')), 300)}", request_id)
            _record(request_id, trigger, decision, meta, outcome, str(exc))
            return outcome
        except Exception as exc:
            logger.exception("lead auto-reply: send failed")
            outcome = "send failed"
            _notify(f"Reply to {name} failed to send", "Answer them yourself.\n\n"
                    f"{_clip(_str(decision.get('message')), 300)}", request_id)
            _record(request_id, trigger, decision, meta, outcome, type(exc).__name__)
            return outcome
    if action in {"reply_and_flag", "flag"}:
        sent = " (a holding reply went out)" if action == "reply_and_flag" and outcome == "sent" else ""
        _notify(f"{name} needs you{sent}", _str(decision.get("owner_note")) or "Check the conversation.",
                request_id)
    _record(request_id, trigger, decision, meta, outcome)
    return outcome


def process(request_id: str, now: Optional[datetime] = None) -> str:
    """the Cloud Task / sweep entry point for one lead who wrote in"""
    if not configured():
        return "off"
    now = now or _now()
    claimed = _claim(request_id, now)
    if claimed is None:
        return "nothing to do"
    waiting = False
    try:
        last_in = _as_datetime(claimed.get("lastInboundAt"))
        if claimed.get("lastChannel", "text") == "text" and last_in and now - last_in < TEXT_PAUSE - timedelta(seconds=2):
            waiting = True  # they're mid-burst; decide once they pause
            return "waiting for more"
        return decide(request_id, "message", now)
    except AnchorDataError as exc:
        return f"skipped: {exc}"
    finally:
        _release(request_id, claimed, keep_pending=waiting)


def sweep(now: Optional[datetime] = None) -> dict:
    """backup for a Cloud Task that never ran: anything pending 2+ minutes"""
    counts: dict[str, int] = {}
    if not configured():
        return counts
    now = now or _now()
    # runs every 5 minutes: read only leads still waiting on a reply (a range
    # filter skips docs whose pendingAt is null), never the whole collection
    repo = _state_repo()
    if repo.db is None:
        waiting = [d for d in _where(STATE) if d.get("pendingAt")]
    else:
        from google.cloud.firestore_v1.base_query import FieldFilter
        epoch = datetime(2000, 1, 1, tzinfo=timezone.utc)
        waiting = [d.to_dict() | {"id": d.id} for d in
                   repo.db.collection(STATE).where(filter=FieldFilter("pendingAt", ">", epoch)).stream()]
    for doc in waiting:
        pending = _as_datetime(doc.get("pendingAt"))
        if pending and now - pending > timedelta(minutes=2):
            result = process(_str(doc.get("requestId") or doc.get("id")), now)
            counts[result] = counts.get(result, 0) + 1
    return counts


def followups_daily(now: Optional[datetime] = None) -> dict:
    """once a day after 9am: write each due day-2 / day-4 follow-up"""
    counts: dict[str, int] = {}
    if not configured():
        return counts
    now = now or _now()
    local = now.astimezone(BUSINESS_TZ)
    if local.hour < FOLLOW_UP_HOUR or local.hour >= BUSINESS_END_HOUR:
        return counts
    repo, today = _state_repo(), local.date().isoformat()
    stored = repo.get_by_id("_followups")
    if (stored or {}).get("date") == today:
        return counts
    if stored is None:
        repo.create_with_id("_followups", {"date": today, "at": now})
    else:
        repo.update("_followups", {"date": today, "at": now})
    for row in comms.lead_inbox(now)["followUpsDue"]:
        try:
            result = decide(row["requestId"], "follow_up", now)
        except AnchorDataError as exc:
            result = f"skipped: {exc}"
        counts[result] = counts.get(result, 0) + 1
    return counts


def inbound_logged(entry: dict) -> None:
    """lead_comms_service.log_message calls this for each new entry"""
    if (entry.get("direction") == "inbound" and entry.get("channel") in {"text", "email"}
            and entry.get("requestId") and entry.get("source") in {"quo", "email"}):
        request = _get("requests", entry["requestId"]) or {}
        if (_str(request.get("status")) or "new") == "new":
            request_reply(entry["requestId"], _as_datetime(entry.get("at")), entry["channel"])
