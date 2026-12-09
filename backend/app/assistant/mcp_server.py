"""Anchor's MCP connector — lets a Claude assistant (Claude Duet / a claude.ai
custom connector) read the business's data and take a small set of safe
actions.

Connector URL: <PUBLIC_API_BASE_URL>/mcp, protected by OAuth. Anchor is its
own authorization server (app/assistant/oauth_provider.py): claude.ai
registers itself, the owner signs in to Anchor and clicks Allow, and every
call then carries a short-lived bearer token tied to that approval, which the
owner can revoke from Owner Settings.

The old secret-path URL (/mcp/<ANCHOR_MCP_KEY>) still works while that
setting is set (32+ chars); a wrong key gets a plain 404. Unset it once the
OAuth connector is in use.

Every tool is read-only or writes something the owner sees and can undo in
the app; nothing here texts/emails a client, deletes, or touches money.
Every call is recorded in the owner-only `assistant_audit_log` collection,
with the connection (grant) it came through.
"""

from __future__ import annotations

import functools
import hmac
import logging
import time
from collections import deque
from contextvars import ContextVar
from typing import Any, Callable, Optional

from mcp.server.auth.routes import (
    build_resource_metadata_url,
    create_auth_routes,
    create_protected_resource_routes,
)
from mcp.server.auth.settings import ClientRegistrationOptions, RevocationOptions
from mcp.server.fastmcp import FastMCP
from pydantic import AnyHttpUrl
from starlette.routing import Route

from app.assistant import oauth_provider
from app.assistant.oauth_provider import SCOPE, SCOPES, AnchorOAuthProvider

from app.core.config import settings
from app.services import anchor_data_service as data
from app.services.anchor_data_service import AnchorDataError

logger = logging.getLogger(__name__)

MIN_KEY_LENGTH = 32
_RATE_LIMIT = 120          # calls
_RATE_WINDOW_SECONDS = 60  # per minute, per Cloud Run instance

_PROVIDER = AnchorOAuthProvider()

# which connection the current call came through, for the audit log:
# a grant id, or "path-key" for the old secret URL
_current_via: ContextVar[str] = ContextVar("assistant_via", default="")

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
        data.write_audit(tool, args, ok, detail, via=_current_via.get())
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
    """Authenticates each request, applies a simple rate limit, then hands it
    to the MCP app. Serves /mcp (OAuth bearer token) and, while
    ANCHOR_MCP_KEY is set, the old /mcp/<key>."""

    def __init__(self, inner) -> None:
        self.inner = inner
        self._calls: deque[float] = deque()
        # SlowAPIMiddleware names every matched route endpoint
        self.__name__ = "mcp_gate"

    def _key_ok(self, supplied: str) -> bool:
        key = settings.anchor_mcp_key
        if len(key) < MIN_KEY_LENGTH:
            return False  # unset or too weak: path-key login disabled
        return hmac.compare_digest(supplied.encode(), key.encode())

    def _rate_ok(self) -> bool:
        now = time.monotonic()
        while self._calls and now - self._calls[0] > _RATE_WINDOW_SECONDS:
            self._calls.popleft()
        if len(self._calls) >= _RATE_LIMIT:
            return False
        self._calls.append(now)
        return True

    async def _bearer(self, scope) -> Optional[oauth_provider.AnchorAccessToken]:
        header = ""
        for name, value in scope.get("headers") or []:
            if name.lower() == b"authorization":
                header = value.decode("latin-1")
                break
        if not header.lower().startswith("bearer "):
            return None
        token = await _PROVIDER.load_access_token(header[7:].strip())
        if token is None:
            return None
        # only tokens issued for this connector (RFC 8707); none = not bound
        if token.resource and token.resource.rstrip("/") != oauth_provider.resource_url():
            return None
        return token

    async def __call__(self, scope, receive, send) -> None:
        if scope["type"] != "http":
            await self.inner(scope, receive, send)
            return

        path, root = scope.get("path", ""), scope.get("root_path", "")
        rest = path[len(root):] if root and path.startswith(root) else path.removeprefix("/mcp")
        supplied_key = rest.strip("/")

        if supplied_key:
            if not self._key_ok(supplied_key):
                await _plain(send, 404, b'{"detail":"Not Found"}')
                return
            via = "path-key"
        else:
            token = await self._bearer(scope)
            if token is None:
                await _unauthorized(send)
                return
            if SCOPE not in token.scopes:
                await _plain(send, 403, b'{"error":"insufficient_scope"}')
                return
            via = token.grant_id

        if not self._rate_ok():
            await _plain(send, 429, b'{"detail":"Too many requests."}')
            return

        _current_via.set(via)
        inner_scope = dict(scope, path="/", raw_path=b"/", root_path="")
        await self.inner(inner_scope, receive, send)


async def _plain(send, status: int, body: bytes, extra_headers: Optional[list] = None) -> None:
    await send({"type": "http.response.start", "status": status,
                "headers": [(b"content-type", b"application/json"),
                            (b"content-length", str(len(body)).encode())] + (extra_headers or [])})
    await send({"type": "http.response.body", "body": body})


async def _unauthorized(send) -> None:
    # tells the client where to find the OAuth metadata (RFC 9728), which
    # is how claude.ai discovers that it should start the login flow
    metadata_url = build_resource_metadata_url(AnyHttpUrl(oauth_provider.resource_url()))
    challenge = (f'Bearer error="invalid_token", error_description="Authentication required", '
                 f'resource_metadata="{metadata_url}"')
    await _plain(send, 401, b'{"error":"invalid_token","error_description":"Authentication required"}',
                 [(b"www-authenticate", challenge.encode())])


class _PerIpLimit:
    """ASGI wrapper for the OAuth endpoints: a per-IP request cap (per Cloud
    Run instance), since slowapi's decorators only work on FastAPI routes.
    Also gives the endpoint the __name__ SlowAPIMiddleware looks up."""

    def __init__(self, inner, name: str, limit: int = 30, window: float = 60.0) -> None:
        self.inner, self.limit, self.window = inner, limit, window
        self.__name__ = name
        self._hits: dict[str, deque[float]] = {}

    async def __call__(self, scope, receive, send) -> None:
        if scope["type"] == "http":
            ip = (scope.get("client") or ("?", 0))[0]
            now = time.monotonic()
            hits = self._hits.setdefault(ip, deque())
            while hits and now - hits[0] > self.window:
                hits.popleft()
            if len(hits) >= self.limit:
                await _plain(send, 429, b'{"error":"too_many_requests"}')
                return
            hits.append(now)
            if len(self._hits) > 10_000:  # don't grow forever
                self._hits = {ip: hits}
        await self.inner(scope, receive, send)


def oauth_routes() -> list[Route]:
    """the OAuth endpoints, served at the API's root (the issuer is the bare
    base URL): authorization-server metadata, /authorize, /token,
    /register, /revoke, and the protected-resource metadata for /mcp."""
    base = AnyHttpUrl(oauth_provider.base_url())
    routes = create_auth_routes(
        provider=_PROVIDER,
        issuer_url=base,
        client_registration_options=ClientRegistrationOptions(
            enabled=True, valid_scopes=SCOPES, default_scopes=SCOPES),
        revocation_options=RevocationOptions(enabled=True),
    )
    resource_routes = create_protected_resource_routes(
        resource_url=AnyHttpUrl(oauth_provider.resource_url()),
        authorization_servers=[base],
        scopes_supported=SCOPES,
        resource_name="Anchor",
    )
    # also answer at the bare well-known path, for clients that look there
    root_alias = Route("/.well-known/oauth-protected-resource", endpoint=resource_routes[0].endpoint,
                       methods=["GET", "OPTIONS"])
    return [
        Route(route.path, endpoint=_PerIpLimit(route.endpoint, f"mcp_oauth{route.path}"), methods=route.methods)
        for route in routes + resource_routes + [root_alias]
    ]


# built at import so the session manager exists before main.py's lifespan runs it
mcp_asgi_app = McpGate(mcp.streamable_http_app())
