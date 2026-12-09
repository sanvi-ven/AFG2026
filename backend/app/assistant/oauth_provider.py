"""OAuth 2.1 authorization server for the assistant MCP connector.

Anchor is its own authorization server: the MCP SDK serves the protocol
endpoints (/authorize, /token, /register, /revoke and the .well-known
metadata, wired up in main.py), and this module stores the state they need.
The one Anchor-specific step is who may approve: /authorize redirects to the
Flutter app's /assistant/authorize page, where the owner signs in with their
normal Anchor (Firebase) login and clicks Allow. routes/assistant_oauth.py
then checks the `role: owner` claim and issues the authorization code.

Storage (Admin SDK only; firestore.rules denies every client except the
owner's read of grants):
  mcp_oauth_clients/{client_id}   dynamically registered clients
  mcp_oauth_pending/{request_id}  /authorize requests waiting on the owner
  mcp_oauth_codes/{sha256(code)}  one-time authorization codes
  mcp_oauth_grants/{grant_id}     one per approval: the owner-visible
                                  "connected assistant", revocable
  mcp_oauth_tokens/{sha256(tok)}  access and refresh tokens

Codes and tokens are random and stored only as their SHA-256, like
password_reset_tokens. Client secrets are stored as-is, because the SDK's
client authenticator compares the raw value; PKCE plus the redirect-URI
allowlist is what actually protects the flow.
"""

from __future__ import annotations

import asyncio
import hashlib
import logging
import secrets
import time
from collections import deque
from datetime import datetime, timedelta, timezone
from typing import Any, Callable, Optional
from urllib.parse import urlparse

from google.cloud import firestore as gcf
from google.cloud.firestore_v1.base_query import FieldFilter
from mcp.server.auth.provider import (
    AccessToken,
    AuthorizationCode,
    AuthorizationParams,
    AuthorizeError,
    RefreshToken,
    RegistrationError,
    TokenError,
    construct_redirect_uri,
)
from mcp.shared.auth import OAuthClientInformationFull, OAuthToken

from app.core.config import settings
from app.repositories.firestore_repository import FirestoreRepository

logger = logging.getLogger(__name__)

SCOPE = "anchor.owner"
SCOPES = [SCOPE]

PENDING_TTL = timedelta(minutes=10)
CODE_TTL = timedelta(minutes=5)
ACCESS_TTL = timedelta(hours=1)
REFRESH_TTL = timedelta(days=30)
# the owner must have typed their password this recently to approve, so a
# long-lived browser session alone can't be walked through the consent page
MAX_LOGIN_AGE = timedelta(minutes=15)

_REGISTRATIONS_PER_HOUR = 30  # per Cloud Run instance

CLIENTS = "mcp_oauth_clients"
PENDING = "mcp_oauth_pending"
CODES = "mcp_oauth_codes"
GRANTS = "mcp_oauth_grants"
TOKENS = "mcp_oauth_tokens"


class OAuthFlowError(Exception):
    """a caller-facing problem with an approval request (unknown, expired,
    already answered). Shown to the owner on the consent page."""


class AnchorAuthorizationCode(AuthorizationCode):
    grant_id: str


class AnchorRefreshToken(RefreshToken):
    grant_id: str


class AnchorAccessToken(AccessToken):
    grant_id: str


# ---------- helpers ----------

def base_url() -> str:
    return settings.public_api_base_url.rstrip("/")


def resource_url() -> str:
    return f"{base_url()}/mcp"


def _hash(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def _now() -> datetime:
    return datetime.now(timezone.utc)


def _aware(value: Any) -> Optional[datetime]:
    if not isinstance(value, datetime):
        return None
    return value if value.tzinfo else value.replace(tzinfo=timezone.utc)


def _expired(record: dict, now: Optional[datetime] = None) -> bool:
    expires_at = _aware(record.get("expiresAt"))
    return expires_at is None or (now or _now()) >= expires_at


def _repo(collection: str) -> FirestoreRepository:
    return FirestoreRepository(collection)


def _delete(collection: str, doc_id: str) -> None:
    repo = _repo(collection)
    if repo.db is None:
        FirestoreRepository._memory_store[collection].pop(doc_id, None)
    else:
        repo.db.collection(collection).document(doc_id).delete()


def _rows_where(collection: str, field: str, equals: str) -> list[dict]:
    """matching docs, each carrying its doc id as `_docId`"""
    repo = _repo(collection)
    if repo.db is None:
        return [row | {"_docId": doc_id}
                for doc_id, row in FirestoreRepository._memory_store[collection].items()
                if row.get(field) == equals]
    query = repo.db.collection(collection).where(filter=FieldFilter(field, "==", equals))
    return [doc.to_dict() | {"_docId": doc.id} for doc in query.stream()]


def _take_once(collection: str, doc_id: str) -> Optional[dict]:
    """read and delete a doc atomically; None if it was already gone. This is
    what makes codes and refresh tokens single-use across instances."""
    repo = _repo(collection)
    if repo.db is None:
        return FirestoreRepository._memory_store[collection].pop(doc_id, None)

    ref = repo.db.collection(collection).document(doc_id)

    @gcf.transactional
    def _claim(transaction) -> Optional[dict]:
        snapshot = ref.get(transaction=transaction)
        if not snapshot.exists:
            return None
        transaction.delete(ref)
        return snapshot.to_dict()

    return _claim(repo.db.transaction())


def redirect_uri_allowed(uri: str) -> bool:
    """claude.ai's callback (and any other exact URI in settings), plus
    localhost on any port when MCP_OAUTH_ALLOW_LOCALHOST_REDIRECTS=true (MCP
    Inspector). Anything else could hand a code to an attacker's server."""
    if uri in settings.mcp_oauth_redirect_uris:
        return True
    if settings.mcp_oauth_allow_localhost_redirects:
        parsed = urlparse(uri)
        return parsed.scheme == "http" and parsed.hostname in {"localhost", "127.0.0.1"}
    return False


async def _run(fn: Callable[..., Any], *args: Any) -> Any:
    # the Firestore client is synchronous; keep it off the event loop
    return await asyncio.to_thread(fn, *args)


# ---------- the provider the MCP SDK calls ----------

class AnchorOAuthProvider:
    """implements mcp.server.auth.provider.OAuthAuthorizationServerProvider"""

    def __init__(self) -> None:
        self._registrations: deque[float] = deque()

    # --- clients ---

    async def get_client(self, client_id: str) -> OAuthClientInformationFull | None:
        if not client_id or "/" in client_id:
            return None
        record = await _run(_repo(CLIENTS).get_by_id, client_id)
        if not record or not record.get("client"):
            return None
        return OAuthClientInformationFull.model_validate(record["client"])

    async def register_client(self, client_info: OAuthClientInformationFull) -> None:
        for uri in client_info.redirect_uris or []:
            if not redirect_uri_allowed(str(uri)):
                raise RegistrationError("invalid_redirect_uri",
                                        "This redirect URI isn't allowed to connect to Anchor.")
        now = time.monotonic()
        while self._registrations and now - self._registrations[0] > 3600:
            self._registrations.popleft()
        if len(self._registrations) >= _REGISTRATIONS_PER_HOUR:
            raise RegistrationError("invalid_client_metadata", "Too many registrations; try again later.")
        self._registrations.append(now)

        await _run(_repo(CLIENTS).create_with_id, client_info.client_id, {
            "client": client_info.model_dump(mode="json", exclude_none=True),
            "clientName": (client_info.client_name or "")[:120],
            "createdAt": _now(),
        })

    # --- /authorize: park the request until the owner answers it ---

    async def authorize(self, client: OAuthClientInformationFull, params: AuthorizationParams) -> str:
        scopes = params.scopes or SCOPES
        if not set(scopes) <= set(SCOPES):
            raise AuthorizeError("invalid_scope", f"Only '{SCOPE}' is available.")
        if params.resource and params.resource.rstrip("/") != resource_url():
            raise AuthorizeError("invalid_request", "Unknown resource.")
        if not redirect_uri_allowed(str(params.redirect_uri)):
            raise AuthorizeError("invalid_request", "This redirect URI isn't allowed.")

        request_id = secrets.token_urlsafe(24)
        now = _now()
        await _run(_repo(PENDING).create_with_id, request_id, {
            "clientId": client.client_id,
            "clientName": (client.client_name or "")[:120],
            "redirectUri": str(params.redirect_uri),
            "redirectUriProvidedExplicitly": params.redirect_uri_provided_explicitly,
            "codeChallenge": params.code_challenge,
            "state": params.state,
            "scopes": scopes,
            "resource": params.resource,
            "createdAt": now,
            "expiresAt": now + PENDING_TTL,
        })
        return f"{settings.frontend_base_url.rstrip('/')}/assistant/authorize?request={request_id}"

    # --- codes ---

    async def load_authorization_code(self, client: OAuthClientInformationFull,
                                      authorization_code: str) -> AnchorAuthorizationCode | None:
        record = await _run(_repo(CODES).get_by_id, _hash(authorization_code))
        if not record or record.get("clientId") != client.client_id:
            return None
        return AnchorAuthorizationCode(
            code=authorization_code,
            scopes=record["scopes"],
            expires_at=_aware(record["expiresAt"]).timestamp(),
            client_id=record["clientId"],
            code_challenge=record["codeChallenge"],
            redirect_uri=record["redirectUri"],
            redirect_uri_provided_explicitly=record["redirectUriProvidedExplicitly"],
            resource=record.get("resource"),
            subject=record.get("ownerUid"),
            grant_id=record["grantId"],
        )

    async def exchange_authorization_code(self, client: OAuthClientInformationFull,
                                          authorization_code: AnchorAuthorizationCode) -> OAuthToken:
        record = await _run(_take_once, CODES, _hash(authorization_code.code))
        if record is None:
            raise TokenError("invalid_grant", "Authorization code already used.")
        return await _run(_issue_tokens, authorization_code.grant_id, client.client_id,
                          authorization_code.scopes, authorization_code.resource,
                          authorization_code.subject)

    # --- refresh tokens ---

    async def load_refresh_token(self, client: OAuthClientInformationFull,
                                 refresh_token: str) -> AnchorRefreshToken | None:
        record = await _run(_repo(TOKENS).get_by_id, _hash(refresh_token))
        if (not record or record.get("kind") != "refresh"
                or record.get("clientId") != client.client_id or _expired(record)):
            return None
        return AnchorRefreshToken(
            token=refresh_token,
            client_id=record["clientId"],
            scopes=record["scopes"],
            expires_at=int(_aware(record["expiresAt"]).timestamp()),
            resource=record.get("resource"),
            subject=record.get("subject"),
            grant_id=record["grantId"],
        )

    async def exchange_refresh_token(self, client: OAuthClientInformationFull,
                                     refresh_token: AnchorRefreshToken, scopes: list[str]) -> OAuthToken:
        record = await _run(_take_once, TOKENS, _hash(refresh_token.token))
        if record is None:
            raise TokenError("invalid_grant", "Refresh token already used.")
        return await _run(_issue_tokens, refresh_token.grant_id, client.client_id,
                          scopes or refresh_token.scopes, refresh_token.resource, refresh_token.subject)

    # --- access tokens (checked on every MCP call) ---

    async def load_access_token(self, token: str) -> AnchorAccessToken | None:
        return await _run(load_access_token_sync, token)

    async def revoke_token(self, token: AnchorAccessToken | AnchorRefreshToken) -> None:
        await _run(revoke_grant, token.grant_id, "client")


def load_access_token_sync(token: str) -> Optional[AnchorAccessToken]:
    if not token or len(token) > 512:
        return None
    record = _repo(TOKENS).get_by_id(_hash(token))
    if not record or record.get("kind") != "access" or _expired(record):
        return None
    return AnchorAccessToken(
        token=token,
        client_id=record["clientId"],
        scopes=record["scopes"],
        expires_at=int(_aware(record["expiresAt"]).timestamp()),
        resource=record.get("resource"),
        subject=record.get("subject"),
        grant_id=record["grantId"],
    )


def _issue_tokens(grant_id: str, client_id: str, scopes: list[str], resource: Optional[str],
                  subject: Optional[str]) -> OAuthToken:
    grant = _repo(GRANTS).get_by_id(grant_id)
    if not grant or grant.get("revokedAt") is not None:
        raise TokenError("invalid_grant", "This connection was revoked.")

    now = _now()
    access, refresh = secrets.token_urlsafe(32), secrets.token_urlsafe(32)
    common = {"grantId": grant_id, "clientId": client_id, "scopes": scopes,
              "resource": resource, "subject": subject, "createdAt": now}
    tokens = _repo(TOKENS)
    tokens.create_with_id(_hash(access), common | {"kind": "access", "expiresAt": now + ACCESS_TTL})
    tokens.create_with_id(_hash(refresh), common | {"kind": "refresh", "expiresAt": now + REFRESH_TTL})
    _repo(GRANTS).update(grant_id, {"lastActiveAt": now})
    return OAuthToken(access_token=access, expires_in=int(ACCESS_TTL.total_seconds()),
                      scope=" ".join(scopes), refresh_token=refresh)


def revoke_grant(grant_id: str, revoked_by: str) -> bool:
    """end a connection: mark the grant revoked and delete every token and
    unused code it issued. False if there's no such grant."""
    if not grant_id or "/" in grant_id:
        return False
    grant = _repo(GRANTS).get_by_id(grant_id)
    if not grant:
        return False
    if grant.get("revokedAt") is None:
        _repo(GRANTS).update(grant_id, {"revokedAt": _now(), "revokedBy": revoked_by})
    for collection in (TOKENS, CODES):
        for row in _rows_where(collection, "grantId", grant_id):
            _delete(collection, row["_docId"])
    return True


# ---------- the owner's approve / deny step (routes/assistant_oauth.py) ----------

def _pending_or_error(request_id: str) -> dict:
    if not request_id or "/" in request_id or len(request_id) > 100:
        raise OAuthFlowError("This connection request is invalid. Start again from Claude.")
    record = _repo(PENDING).get_by_id(request_id)
    if not record:
        raise OAuthFlowError("This connection request was already answered or doesn't exist. "
                             "Start again from Claude.")
    if _expired(record):
        _delete(PENDING, request_id)
        raise OAuthFlowError("This connection request expired. Start again from Claude.")
    return record


def describe_pending(request_id: str) -> dict:
    record = _pending_or_error(request_id)
    return {
        "client_name": record.get("clientName") or "An MCP client",
        "redirect_host": urlparse(record["redirectUri"]).netloc,
        "scopes": record.get("scopes") or SCOPES,
        "expires_at": _aware(record["expiresAt"]).isoformat(),
    }


def approve_pending(request_id: str, owner_claims: dict) -> str:
    """the owner said yes: create the grant and a one-time code, and return
    the URL to send the browser back to the client with."""
    auth_time = owner_claims.get("auth_time")
    if not isinstance(auth_time, (int, float)) or time.time() - auth_time > MAX_LOGIN_AGE.total_seconds():
        raise OAuthFlowError("Please sign in again to approve this connection.")

    record = _take_once(PENDING, request_id) if request_id and "/" not in request_id else None
    if not record:
        raise OAuthFlowError("This connection request was already answered or doesn't exist. "
                             "Start again from Claude.")
    if _expired(record):
        raise OAuthFlowError("This connection request expired. Start again from Claude.")

    now = _now()
    grant_id = secrets.token_urlsafe(16)
    _repo(GRANTS).create_with_id(grant_id, {
        "clientId": record["clientId"],
        "clientName": record.get("clientName") or "An MCP client",
        "redirectHost": urlparse(record["redirectUri"]).netloc,
        "scopes": record["scopes"],
        "ownerUid": owner_claims.get("uid") or owner_claims.get("sub"),
        "ownerEmail": owner_claims.get("email", ""),
        "createdAt": now,
        "lastActiveAt": None,
        "revokedAt": None,
    })
    code = secrets.token_urlsafe(32)
    _repo(CODES).create_with_id(_hash(code), {
        "grantId": grant_id,
        "clientId": record["clientId"],
        "redirectUri": record["redirectUri"],
        "redirectUriProvidedExplicitly": record["redirectUriProvidedExplicitly"],
        "codeChallenge": record["codeChallenge"],
        "scopes": record["scopes"],
        "resource": record.get("resource"),
        "ownerUid": owner_claims.get("uid") or owner_claims.get("sub"),
        "createdAt": now,
        "expiresAt": now + CODE_TTL,
    })
    return construct_redirect_uri(record["redirectUri"], code=code, state=record.get("state"))


def deny_pending(request_id: str) -> str:
    record = _take_once(PENDING, request_id) if request_id and "/" not in request_id else None
    if not record:
        raise OAuthFlowError("This connection request was already answered or doesn't exist.")
    return construct_redirect_uri(record["redirectUri"], error="access_denied",
                                  error_description="The owner declined the connection.",
                                  state=record.get("state"))
