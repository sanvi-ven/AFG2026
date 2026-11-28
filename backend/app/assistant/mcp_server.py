"""Anchor's MCP connector — lets a Claude assistant (Claude Duet / a claude.ai
custom connector) read the business's data and take a small set of safe
actions.

Mounted by main.py at /mcp/<ANCHOR_MCP_KEY>. The key in the URL path is the
only credential (Claude custom connectors take a URL, plus optional OAuth,
which this doesn't implement yet), so:
  * the key must be long and random, lives in Secret Manager, and an
    unset/short key disables the endpoint entirely;
  * a wrong key gets a plain 404 (indistinguishable from no route);
  * every tool is read-only or writes something the owner sees and can undo
    in the app — nothing here texts/emails a client, deletes, or touches
    money. Add OAuth before adding any tool that does.
Every call is recorded in the owner-only `assistant_audit_log` collection.
"""

from __future__ import annotations

import functools
import hmac
import logging
import time
from collections import deque
from typing import Any, Callable, Optional

from mcp.server.fastmcp import FastMCP

from app.core.config import settings
from app.services import anchor_data_service as data
from app.services.anchor_data_service import AnchorDataError

logger = logging.getLogger(__name__)

MIN_KEY_LENGTH = 32
_RATE_LIMIT = 120          # calls
_RATE_WINDOW_SECONDS = 60  # per minute, per Cloud Run instance

_INSTRUCTIONS = """\
Anchor is the CRM for a landscaping business (RP Landscaping): clients, quote
requests (leads), estimates, scheduled jobs, and invoices. You act on the
owner's behalf.

Start with get_daily_brief for "what's going on today". Dates are YYYY-MM-DD
in the business's local time (America/New_York).

What you can change: add internal notes (staff-only, never shown to clients),
log a new quote request you found elsewhere (e.g. an inquiry email), mark a
request declined or back to new, and flag something for the owner in their
in-app notifications. None of these contact the client. You cannot send texts
or emails to clients, create or send estimates/invoices, mark anything paid,
reschedule, or delete. When the owner needs to do one of those, say so plainly
and, if useful, leave them a notification. Never tell anyone a message was sent.
"""

mcp = FastMCP(
    "Anchor",
    instructions=_INSTRUCTIONS,
    # mounted behind our own path-key gate (see McpGate), so the MCP app
    # itself serves at its root
    streamable_http_path="/",
    # no per-client session state: any Cloud Run instance can answer any call
    stateless_http=True,
    json_response=True,
    # host isn't used for serving (uvicorn is); a non-localhost value keeps
    # FastMCP from switching on localhost-only Host-header checks, which
    # would reject the real Cloud Run hostname
    host="0.0.0.0",
)


def _audited(fn: Callable[..., Any]) -> Callable[..., Any]:
    """record each call, and turn AnchorDataError into a clean tool error"""

    @functools.wraps(fn)
    def wrapper(*args: Any, **kwargs: Any) -> Any:
        try:
            result = fn(*args, **kwargs)
        except AnchorDataError as exc:
            _audit(fn.__name__, kwargs, ok=False, detail=str(exc))
            raise
        except Exception:
            logger.exception("Assistant tool %s failed", fn.__name__)
            _audit(fn.__name__, kwargs, ok=False, detail="internal error")
            raise RuntimeError("Anchor hit an internal error running this tool.") from None
        _audit(fn.__name__, kwargs, ok=True)
        return result

    return wrapper


def _audit(tool: str, args: dict, ok: bool, detail: str = "") -> None:
    try:
        data.write_audit(tool, args, ok, detail)
    except Exception:  # auditing must never break the tool call itself
        logger.exception("Assistant audit write failed for %s", tool)


# ---------- read tools ----------

@mcp.tool()
@_audited
def get_daily_brief(date: Optional[str] = None) -> dict:
    """Everything that needs attention for one day (default: today): the day's
    jobs (client, address, services, team, route order), new quote requests not
    yet handled, estimates where the client asked for changes, estimates still
    waiting on the client, approved estimates not yet scheduled, overdue
    invoices, and the owner's unread in-app notifications.

    date: YYYY-MM-DD, business local time. Omit for today."""
    return data.daily_brief(date)


@mcp.tool()
@_audited
def list_requests(status: Optional[str] = None, since: Optional[str] = None, limit: int = 50) -> list[dict]:
    """Quote requests (leads) from the app's request form, the business website,
    or ones logged by the assistant — newest first.

    status: 'new', 'converted' (turned into an estimate) or 'declined'. Omit for all.
    since: YYYY-MM-DD; only requests created on or after that day."""
    return data.list_requests(status, since, limit)


@mcp.tool()
@_audited
def get_request(request_id: str) -> dict:
    """One quote request by id, with full contact details and description."""
    return data.get_request(request_id)


@mcp.tool()
@_audited
def search_clients(query: str, include_archived: bool = False) -> list[dict]:
    """Find clients by name, email, address, or phone digits (4+ digits)."""
    return data.search_clients(query, include_archived)


@mcp.tool()
@_audited
def get_client(client_id: str) -> dict:
    """One client's profile plus their 10 most recent jobs, estimates and invoices."""
    return data.get_client(client_id)


@mcp.tool()
@_audited
def list_jobs(start: Optional[str] = None, end: Optional[str] = None, status: Optional[str] = None,
              include_archived: bool = False) -> list[dict]:
    """Scheduled jobs between two dates, inclusive, ordered by day then route order.

    start/end: YYYY-MM-DD, business local time. Omit both for today; omit end
    for a single day. At most ~2 months per call.
    status: 'scheduled', 'completed' or 'invoiced'. Omit for all."""
    return data.list_jobs(start, end, status, include_archived)


@mcp.tool()
@_audited
def get_job(job_id: str) -> dict:
    """One scheduled job by id, including its staff-only internal notes."""
    return data.get_job(job_id)


@mcp.tool()
@_audited
def list_estimates(status: Optional[str] = None, include_archived: bool = False, limit: int = 50) -> list[dict]:
    """Estimates, newest first.

    status: 'pending' (sent, waiting on the client), 'approved',
    'changes_requested' (client asked for changes — owner needs to revise),
    or 'denied'. Omit for all."""
    return data.list_estimates(status, include_archived, limit)


@mcp.tool()
@_audited
def get_estimate(estimate_id: str) -> dict:
    """One estimate by id, with line items, client-visible notes and staff-only internal notes."""
    return data.get_estimate(estimate_id)


@mcp.tool()
@_audited
def list_invoices(status: Optional[str] = None, overdue_only: bool = False, include_archived: bool = False,
                  limit: int = 50) -> list[dict]:
    """Invoices, newest first. An invoice is overdue once it's been sent and
    gone 7 days unpaid since it was created or last reminded.

    status: 'pending', 'sent', 'paid' (older invoices may say 'approved' for sent)."""
    return data.list_invoices(status, overdue_only, include_archived, limit)


# ---------- write tools (visible in the app, undoable, never contact a client) ----------

@mcp.tool()
@_audited
def add_internal_note(entity_type: str, entity_id: str, text: str) -> dict:
    """Add a staff-only note to an estimate or a job. Clients never see these.
    Shows in the app as written by "Claude (assistant)"; the owner can delete it.

    entity_type: 'estimate' or 'scheduledWork' (a job)."""
    return data.add_internal_note(entity_type, entity_id, text)


@mcp.tool()
@_audited
def create_request(name: str, description: str, phone: str = "", email: str = "", address: str = "",
                   services: Optional[list[str]] = None, preferred_contact: Optional[str] = None,
                   external_id: Optional[str] = None) -> dict:
    """Log a new quote request (lead) in Anchor's Requests inbox — e.g. an
    inquiry that arrived by email. Sends nothing to anyone. Needs a phone or
    an email. Text-message consent is always recorded as NOT given.

    preferred_contact: 'call', 'text' or 'email'.
    external_id: a stable id for the source (e.g. the email's message id).
    Pass it whenever you have one — a repeat call with the same external_id
    won't create a duplicate (returns created: false)."""
    return data.create_request(name, description, phone, email, address, services, preferred_contact,
                               external_id)


@mcp.tool()
@_audited
def update_request_status(request_id: str, status: str, reason: str = "") -> dict:
    """Mark a quote request 'declined' (with an optional internal reason) or
    back to 'new'. Does NOT send the requester a decline message — the owner
    does that from the app if wanted. Converted requests can't be changed here."""
    return data.update_request_status(request_id, status, reason)


@mcp.tool()
@_audited
def create_owner_notification(title: str, body: str) -> dict:
    """Put a flag in the owner's in-app notifications — use for anything that
    needs their decision or action in the app."""
    return data.create_owner_notification(title, body)


# ---------- ASGI gate ----------

class McpGate:
    """Checks the secret path key and a simple rate limit, then hands the
    request to the MCP app with the key stripped from the path. Mounted at
    /mcp, so the full connector URL is /mcp/<key>."""

    def __init__(self, inner) -> None:
        self.inner = inner
        self._calls: deque[float] = deque()

    def _key_ok(self, supplied: str) -> bool:
        key = settings.anchor_mcp_key
        if len(key) < MIN_KEY_LENGTH:
            return False  # unset or too weak: endpoint disabled
        return hmac.compare_digest(supplied.encode(), key.encode())

    def _rate_ok(self) -> bool:
        now = time.monotonic()
        while self._calls and now - self._calls[0] > _RATE_WINDOW_SECONDS:
            self._calls.popleft()
        if len(self._calls) >= _RATE_LIMIT:
            return False
        self._calls.append(now)
        return True

    async def __call__(self, scope, receive, send) -> None:
        if scope["type"] != "http":
            await self.inner(scope, receive, send)
            return

        path, root = scope.get("path", ""), scope.get("root_path", "")
        rest = path[len(root):] if root and path.startswith(root) else path.removeprefix("/mcp")
        if not self._key_ok(rest.strip("/")):
            await _plain(send, 404, b'{"detail":"Not Found"}')
            return
        if not self._rate_ok():
            await _plain(send, 429, b'{"detail":"Too many requests."}')
            return

        inner_scope = dict(scope, path="/", raw_path=b"/", root_path="")
        await self.inner(inner_scope, receive, send)


async def _plain(send, status: int, body: bytes) -> None:
    await send({"type": "http.response.start", "status": status,
                "headers": [(b"content-type", b"application/json"),
                            (b"content-length", str(len(body)).encode())]})
    await send({"type": "http.response.body", "body": body})


# built at import so the session manager exists before main.py's lifespan runs it
mcp_asgi_app = McpGate(mcp.streamable_http_app())
