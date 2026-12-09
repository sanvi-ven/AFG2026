"""The owner's side of connecting an assistant (Claude) to Anchor over OAuth.

The MCP SDK's /authorize parks each request and sends the browser to the
Flutter page /assistant/authorize?request=<id>. That page signs the owner in
and calls these routes to show what's asking, then approve or deny it.
Approving needs a fresh owner Firebase ID token (see MAX_LOGIN_AGE). The
owner's Settings page lists connections from `mcp_oauth_grants` and revokes
them here. Token handling lives in app/assistant/oauth_provider.py."""

import logging
from typing import Optional

from fastapi import APIRouter, Header, HTTPException, Request, status
from pydantic import BaseModel

from app.assistant import oauth_provider
from app.assistant.oauth_provider import OAuthFlowError
from app.core.auth_checks import require_owner
from app.core.rate_limit import limiter

router = APIRouter()
logger = logging.getLogger(__name__)


class PendingRequestInfo(BaseModel):
    client_name: str
    redirect_host: str
    scopes: list[str]
    expires_at: str


class RedirectResult(BaseModel):
    redirect_url: str


class RevokeResult(BaseModel):
    revoked: bool


def _flow_error(exc: OAuthFlowError) -> HTTPException:
    return HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail=str(exc))


@router.get("/requests/{request_id}", response_model=PendingRequestInfo)
@limiter.limit("30/minute")
def get_request(request: Request, request_id: str) -> PendingRequestInfo:
    try:
        return PendingRequestInfo(**oauth_provider.describe_pending(request_id))
    except OAuthFlowError as exc:
        raise _flow_error(exc) from exc


@router.post("/requests/{request_id}/approve", response_model=RedirectResult)
@limiter.limit("10/minute")
def approve_request(
    request: Request,
    request_id: str,
    authorization: Optional[str] = Header(default=None),
) -> RedirectResult:
    claims = require_owner(authorization)
    try:
        url = oauth_provider.approve_pending(request_id, claims)
    except OAuthFlowError as exc:
        raise _flow_error(exc) from exc
    logger.info("Assistant OAuth connection approved by owner uid=%s", claims.get("uid"))
    return RedirectResult(redirect_url=url)


@router.post("/requests/{request_id}/deny", response_model=RedirectResult)
@limiter.limit("10/minute")
def deny_request(request: Request, request_id: str) -> RedirectResult:
    # no login needed to say no: the request id is unguessable and denying
    # only cancels the request
    try:
        return RedirectResult(redirect_url=oauth_provider.deny_pending(request_id))
    except OAuthFlowError as exc:
        raise _flow_error(exc) from exc


@router.post("/grants/{grant_id}/revoke", response_model=RevokeResult)
@limiter.limit("10/minute")
def revoke_grant(
    request: Request,
    grant_id: str,
    authorization: Optional[str] = Header(default=None),
) -> RevokeResult:
    claims = require_owner(authorization)
    if not oauth_provider.revoke_grant(grant_id, f"owner:{claims.get('uid', '')}"):
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Connection not found.")
    return RevokeResult(revoked=True)
