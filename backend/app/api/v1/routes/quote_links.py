"""Online quotes (services/quote_link_service.py).

Owner routes (bearer token with the owner claim) make, send and turn off an
estimate's link and download the signed copy. The public `/quote/{token}`
routes are what the client's no-login page calls: the token in the link is
the only credential, it's stored only as a hash, and every route is
rate-limited per IP."""


import logging
from typing import Any, Optional

from fastapi import APIRouter, Header, HTTPException, Request
from fastapi.responses import Response
from pydantic import BaseModel, Field

from app.core.auth_checks import require_owner
from app.core.rate_limit import limiter
from app.services import quote_link_service as quotes

logger = logging.getLogger(__name__)
router = APIRouter()


def _fail(exc: quotes.QuoteLinkError) -> HTTPException:
    return HTTPException(status_code=exc.status, detail=str(exc))


def _pdf(data: bytes, filename: str) -> Response:
    return Response(content=data, media_type="application/pdf",
                    headers={"Content-Disposition": f'attachment; filename="{filename}"',
                             "Cache-Control": "no-store"})


# ---------- owner ----------

class SendLinkBody(BaseModel):
    channel: str = Field(pattern="^(text|email)$")
    message: str = Field(default="", max_length=1200)
    subject: str = Field(default="", max_length=200)
    new_link: bool = False


@router.get("/estimate-links/{estimate_id}")
@limiter.limit("60/minute")
def owner_link_status(request: Request, estimate_id: str, authorization: Optional[str] = Header(default=None)):
    require_owner(authorization)
    try:
        return quotes.owner_status(estimate_id)
    except quotes.QuoteLinkError as exc:
        raise _fail(exc) from exc


@router.post("/estimate-links/{estimate_id}")
@limiter.limit("30/minute")
def owner_create_link(request: Request, estimate_id: str, authorization: Optional[str] = Header(default=None)):
    """a new link (replacing any older one), without sending it"""
    require_owner(authorization)
    try:
        return quotes.create_link(estimate_id)
    except quotes.QuoteLinkError as exc:
        raise _fail(exc) from exc


@router.post("/estimate-links/{estimate_id}/send")
@limiter.limit("20/minute")
def owner_send_link(request: Request, estimate_id: str, body: SendLinkBody,
                    authorization: Optional[str] = Header(default=None)):
    require_owner(authorization)
    try:
        return quotes.send_link(estimate_id, body.channel, body.message, body.subject, body.new_link)
    except quotes.QuoteLinkError as exc:
        raise _fail(exc) from exc


@router.post("/estimate-links/{estimate_id}/revoke")
@limiter.limit("30/minute")
def owner_revoke_link(request: Request, estimate_id: str, authorization: Optional[str] = Header(default=None)):
    require_owner(authorization)
    return quotes.revoke(estimate_id)


@router.get("/estimate-links/{estimate_id}/signed-pdf")
@limiter.limit("30/minute")
def owner_signed_pdf(request: Request, estimate_id: str, authorization: Optional[str] = Header(default=None)):
    require_owner(authorization)
    try:
        return _pdf(*quotes.signed_pdf_for_owner(estimate_id))
    except quotes.QuoteLinkError as exc:
        raise _fail(exc) from exc


# ---------- the client's page (no login) ----------

class QuoteAnswer(BaseModel):
    """one property's quote, on a link covering several"""
    id: str = Field(min_length=1, max_length=100)
    picks: dict[str, Any] = Field(default_factory=dict)
    shown_total: Optional[float] = None


class ApproveBody(BaseModel):
    typed_name: str = Field(default="", max_length=120)
    sign_method: str = Field(default="typed", pattern=r"^(typed|drawn)$")
    signature_png: Optional[str] = Field(default=None, max_length=210_000)
    agreed_to_policy: bool = False
    picks: dict[str, Any] = Field(default_factory=dict)
    shown_total: Optional[float] = None
    quotes: list[QuoteAnswer] = Field(default_factory=list, max_length=quotes.MAX_GROUP)


class ChangesBody(BaseModel):
    message: str = Field(max_length=2000)
    name: str = Field(default="", max_length=120)
    quote_id: str = Field(default="", max_length=100)


@router.get("/quote/{token}")
@limiter.limit("60/minute")
def public_quote(request: Request, token: str, preview: bool = False):
    return quotes.public_view(token, preview=preview)


@router.post("/quote/{token}/approve")
@limiter.limit("10/minute")
def public_approve(request: Request, token: str, body: ApproveBody):
    try:
        return quotes.approve(
            token, typed_name=body.typed_name, signature_png=body.signature_png,
            agreed_to_policy=body.agreed_to_policy, picks=body.picks, shown_total=body.shown_total,
            quotes=[q.model_dump() for q in body.quotes],
            ip=request.client.host if request.client else "", user_agent=request.headers.get("user-agent", ""),
            sign_method=body.sign_method)
    except quotes.QuoteLinkError as exc:
        raise _fail(exc) from exc


@router.post("/quote/{token}/changes")
@limiter.limit("10/minute")
def public_changes(request: Request, token: str, body: ChangesBody):
    try:
        return quotes.request_changes(token, body.message, body.name, body.quote_id)
    except quotes.QuoteLinkError as exc:
        raise _fail(exc) from exc


@router.get("/quote/{token}/pdf")
@limiter.limit("20/minute")
def public_pdf(request: Request, token: str, quote: str = ""):
    try:
        return _pdf(*quotes.signed_pdf_for_token(token, quote))
    except quotes.QuoteLinkError as exc:
        raise _fail(exc) from exc
