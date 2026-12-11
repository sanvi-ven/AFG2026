"""The lead send queue: messages the assistant writes, sent unless the owner cancels.

The assistant (Claude Duet) doesn't send to leads directly. It queues a
message with queue_lead_message; the owner gets a notification and sees it
under Requests → "Queued to send", where they can cancel it, edit it, or
send it now. Anything not cancelled goes out when its time comes: the
owner approves a message by leaving it alone.

  queue → `lead_outbox` doc, status 'queued', sendAt = now + the delay,
          pushed into the send window (8am–8pm business time)
  run_due() (Cloud Scheduler, every 5 minutes, routes/lead_webhooks.py)
        → claims each due message ('sending'), re-checks every rule in
          lead_comms_service.check_lead_message at send time, then sends
          through lead_comms_service.send_lead_message, which logs it.

Status: queued → sending → sent | cancelled | blocked | failed.
- cancelled: by the owner, by the assistant, or by Anchor when the lead
  wrote back after it was queued (the reply would be stale; the next
  check-in sees them waiting and writes a fresh one).
- blocked: a rule refused it at send time (declined, STOP, no follow-up
  due any more...). The owner is notified.
- failed: Quo/Resend errored three times. The owner is notified.
One queued message per request at a time.
"""

from __future__ import annotations

import logging
import uuid
from datetime import datetime, time as dtime, timedelta
from typing import Optional

from app.core.config import settings
from app.repositories.firestore_repository import FirestoreRepository
from app.services import lead_comms_service as comms
from app.services.anchor_data_service import (
    BUSINESS_TZ,
    OWNER_RECIPIENT_ID,
    AnchorDataError,
    _as_datetime,
    _clip,
    _get,
    _iso,
    _now,
    _str,
    _where,
)

logger = logging.getLogger(__name__)

OUTBOX = "lead_outbox"
NOTIFICATION_TYPE = "leadMessageQueued"
PROBLEM_NOTIFICATION_TYPE = "leadMessageProblem"
SEND_WINDOW = (dtime(8, 0), dtime(20, 0))  # business local time
_MAX_ATTEMPTS = 3


def delay() -> timedelta:
    return timedelta(minutes=max(5, int(settings.lead_outbox_delay_minutes or 30)))


def send_time(now: datetime) -> datetime:
    """now + the delay, moved into the send window if it lands outside it"""
    local = (now + delay()).astimezone(BUSINESS_TZ)
    start, end = SEND_WINDOW
    if local.time() < start:
        local = datetime.combine(local.date(), start, BUSINESS_TZ)
    elif local.time() >= end:
        local = datetime.combine(local.date() + timedelta(days=1), start, BUSINESS_TZ)
    return local


def _repo() -> FirestoreRepository:
    return FirestoreRepository(OUTBOX)


def out(doc: dict) -> dict:
    return {
        "id": _str(doc.get("id")), "requestId": _str(doc.get("requestId")), "leadName": _str(doc.get("leadName")),
        "channel": _str(doc.get("channel")), "kind": _str(doc.get("kind")), "subject": _str(doc.get("subject")) or None,
        "body": _str(doc.get("body")), "status": _str(doc.get("status")),
        "queuedAt": _iso(doc.get("queuedAt")), "sendAt": _iso(doc.get("sendAt")), "sentAt": _iso(doc.get("sentAt")),
        "queuedBy": _str(doc.get("queuedBy")), "note": _str(doc.get("note")) or None,
        "cancelledBy": _str(doc.get("cancelledBy")) or None, "problem": _str(doc.get("problem")) or None,
    }


def queued_for(request_id: str) -> Optional[dict]:
    rows = [r for r in _where(OUTBOX, "requestId", request_id) if r.get("status") in ("queued", "sending")]
    return rows[0] if rows else None


def all_queued() -> dict[str, dict]:
    """requestId → its queued message"""
    return {_str(r.get("requestId")): r for r in _where(OUTBOX, "status", "queued")}


def _notify(kind: str, title: str, body: str, request_id: str) -> None:
    note_id = str(uuid.uuid4())
    try:
        FirestoreRepository("notifications").create_with_id(note_id, {
            # AppNotification.toMap(); tapping it opens Requests
            "id": note_id, "recipientRole": "owner", "recipientId": OWNER_RECIPIENT_ID, "type": kind,
            "title": _clip(title, 120), "body": _clip(body, 1000), "relatedId": request_id,
            "createdAt": _now(), "isRead": False,
        })
    except Exception:
        logger.exception("lead outbox notification failed")


def _when(dt: datetime) -> str:
    local = dt.astimezone(BUSINESS_TZ)
    today = _now().astimezone(BUSINESS_TZ).date()
    day = "" if local.date() == today else ("tomorrow " if local.date() == today + timedelta(days=1)
                                             else local.strftime("%a %b %-d "))
    return f"{day}{local.strftime('%-I:%M %p')}"


def queue_message(request_id: str, body: str, kind: str = "reply", channel: Optional[str] = None,
                  subject: Optional[str] = None, note: str = "", queued_by: str = "claude",
                  now: Optional[datetime] = None) -> dict:
    now = now or _now()
    request, _, channel, text = comms.check_lead_message(request_id, body, channel, kind, now)
    existing = queued_for(request["id"])
    if existing:
        raise AnchorDataError(
            f"A message to this lead is already queued (id {existing.get('id')}, sends {_iso(existing.get('sendAt'))}). "
            "Cancel it with cancel_queued_message first if this one should replace it.")
    send_at = send_time(now)
    doc_id = str(uuid.uuid4())
    doc = {
        "id": doc_id, "requestId": request["id"], "leadName": _str(request.get("name")),
        "channel": channel, "kind": kind, "body": text,
        "subject": _clip(_str(subject), 200) if channel == "email" else "",
        "note": _clip(_str(note), 500), "status": "queued", "queuedBy": queued_by,
        "queuedAt": now, "sendAt": send_at, "attempts": 0,
    }
    _repo().create_with_id(doc_id, doc)
    what = "text" if channel == "text" else "email"
    _notify(NOTIFICATION_TYPE, f"Claude queued a {what} to {doc['leadName'] or 'a lead'}",
            f"Sends {_when(send_at)} unless you cancel it (Requests → Queued to send).\n\n{_clip(text, 300)}",
            request["id"])
    return out(doc)


def list_messages(status: Optional[str] = "queued", limit: int = 50) -> list[dict]:
    rows = _where(OUTBOX, "status", status) if status else _where(OUTBOX)
    rows.sort(key=lambda r: _as_datetime(r.get("queuedAt")) or _now(), reverse=True)
    return [out(r) for r in rows[:max(1, min(int(limit or 50), 200))]]


def cancel(message_id: str, by: str = "claude", reason: str = "") -> dict:
    doc = _get(OUTBOX, message_id)
    if doc is None:
        raise AnchorDataError(f"No queued message with id {message_id!r}.")
    if doc.get("status") != "queued":
        raise AnchorDataError(f"That message is already {doc.get('status')}.")
    if not _claim(message_id, "queued", {"status": "cancelled", "cancelledBy": by, "cancelledAt": _now(),
                                        "problem": _clip(_str(reason), 300)}):
        raise AnchorDataError("That message just changed; check it again.")
    return out(_get(OUTBOX, message_id) or doc)


def _claim(message_id: str, expect: str, changes: dict) -> bool:
    """set `changes` only if the doc's status is still `expect`"""
    repo = _repo()
    if repo.db is None:
        doc = repo.get_by_id(message_id) or {}
        if doc.get("status") != expect:
            return False
        repo.update(message_id, changes)
        return True
    from google.cloud import firestore

    ref = repo.db.collection(OUTBOX).document(message_id)

    @firestore.transactional
    def claim(tx) -> bool:
        snap = ref.get(transaction=tx)
        if not snap.exists or (snap.to_dict() or {}).get("status") != expect:
            return False
        tx.update(ref, changes)
        return True

    return claim(repo.db.transaction())


def _lead_wrote_since(request_id: str, since: datetime) -> bool:
    return any(e.get("direction") == "inbound" and e.get("channel") != "call"
               and (_as_datetime(e.get("at")) or since) > since
               for e in comms._logs_for(request_id))


def _send_one(doc: dict) -> str:
    message_id = _str(doc.get("id"))
    if not _claim(message_id, "queued", {"status": "sending", "claimedAt": _now()}):
        return "skipped"
    request_id = _str(doc.get("requestId"))
    queued_at = _as_datetime(doc.get("queuedAt")) or _now()
    name = _str(doc.get("leadName")) or "a lead"
    if _lead_wrote_since(request_id, queued_at):
        _repo().update(message_id, {"status": "cancelled", "cancelledBy": "anchor", "cancelledAt": _now(),
                                    "problem": "They wrote back after this was queued, so it was out of date."})
        return "cancelled"
    try:
        result = comms.send_lead_message(request_id, _str(doc.get("body")), _str(doc.get("channel")) or None,
                                         _str(doc.get("subject")) or None, _str(doc.get("kind")) or "reply",
                                         sent_by="owner" if doc.get("editedByOwner")
                                         else _str(doc.get("queuedBy")) or "claude")
    except AnchorDataError as exc:
        _repo().update(message_id, {"status": "blocked", "problem": str(exc), "blockedAt": _now()})
        _notify(PROBLEM_NOTIFICATION_TYPE, f"Queued message to {name} not sent",
                f"Anchor held it back: {exc}\n\n{_clip(_str(doc.get('body')), 300)}", request_id)
        return "blocked"
    except Exception as exc:  # Quo / Resend trouble: try again next run
        logger.exception("lead outbox send failed")
        attempts = int(doc.get("attempts") or 0) + 1
        if attempts >= _MAX_ATTEMPTS:
            _repo().update(message_id, {"status": "failed", "attempts": attempts, "problem": _clip(str(exc), 300)})
            _notify(PROBLEM_NOTIFICATION_TYPE, f"Queued message to {name} failed to send",
                    f"Tried {attempts} times. Send it yourself if it still matters.\n\n"
                    f"{_clip(_str(doc.get('body')), 300)}", request_id)
            return "failed"
        _repo().update(message_id, {"status": "queued", "attempts": attempts, "problem": _clip(str(exc), 300)})
        return "retry"
    _repo().update(message_id, {"status": "sent", "sentAt": _now(), "logId": _str(result["sent"].get("id"))})
    return "sent"


def run_due(now: Optional[datetime] = None) -> dict:
    now = now or _now()
    counts: dict[str, int] = {}
    local = now.astimezone(BUSINESS_TZ).time()
    if not (SEND_WINDOW[0] <= local < SEND_WINDOW[1]):
        return {"outsideSendWindow": True, **counts}
    # also recovers anything stuck in 'sending' for 10+ minutes (a crash mid-send)
    for doc in _where(OUTBOX, "status", "sending"):
        if now - (_as_datetime(doc.get("claimedAt")) or now) > timedelta(minutes=10):
            _repo().update(_str(doc.get("id")), {"status": "failed", "problem": "Interrupted while sending; "
                                                 "check the conversation before resending."})
            _notify(PROBLEM_NOTIFICATION_TYPE, f"Queued message to {_str(doc.get('leadName')) or 'a lead'} "
                    "may not have sent", "It was interrupted mid-send. Check the conversation.",
                    _str(doc.get("requestId")))
    for doc in _where(OUTBOX, "status", "queued"):
        if (_as_datetime(doc.get("sendAt")) or now) <= now:
            result = _send_one(doc | {"id": _str(doc.get("id"))})
            counts[result] = counts.get(result, 0) + 1
    return counts
