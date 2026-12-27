"""Paying invoices online (services/payment_service.py).

  GET  /payments/status                  is online payment set up? (any signed-in user)
  POST /invoice-links/{invoiceId}        the invoice's pay link (owner, or the client it's for)
  POST /invoice-links/{invoiceId}/send   text/email it to the client (owner)
  POST /autopay/{clientId}/off           stop autopay (owner, or that client)
  GET  /pay/{token}                      the no-login pay page's data
  POST /pay/{token}/checkout             open Stripe's payment page
  POST /pay/{token}/return               back from Stripe: record the result
  POST /pay/{token}/autopay-off
  POST /integrations/stripe/webhook      Stripe's signed events

The token in a pay link is its only credential; it's stored only as a hash."""

import logging
from typing import Optional

from fastapi import APIRouter, Header, HTTPException, Request
from fastapi.concurrency import run_in_threadpool
from pydantic import BaseModel, Field

from app.core.auth_checks import require_owner, verify_bearer
from app.core.rate_limit import limiter
from app.services import payment_service as payments

logger = logging.getLogger(__name__)
router = APIRouter()


def _fail(exc: payments.PaymentError) -> HTTPException:
    return HTTPException(status_code=exc.status, detail=str(exc))


def _owner_or_client(authorization: Optional[str]) -> Optional[str]:
    """None for the owner, else the signed-in client's own id"""
    claims = verify_bearer(authorization)
    if claims.get("role") == "owner":
        return None
    if claims.get("role") == "client" and claims.get("profile_id"):
        return str(claims["profile_id"])
    raise HTTPException(status_code=403, detail="Not allowed.")


class SendBody(BaseModel):
    kind: str = Field(default="invoice", pattern="^(invoice|reminder)$")
    channel: Optional[str] = Field(default=None, pattern="^(text|email)$")
    automatic: bool = True


class CheckoutBody(BaseModel):
    method: str = Field(pattern="^(bank|card)$")
    autopay: bool = False


class ReturnBody(BaseModel):
    session_id: str = Field(pattern=r"^cs_[A-Za-z0-9_]{10,200}$")


@router.get("/payments/status")
@limiter.limit("60/minute")
def payment_status(request: Request, authorization: Optional[str] = Header(default=None)):
    verify_bearer(authorization)
    return {"configured": payments.configured()}


@router.post("/invoice-links/{invoice_id}")
@limiter.limit("60/minute")
def invoice_link(request: Request, invoice_id: str, authorization: Optional[str] = Header(default=None)):
    client_id = _owner_or_client(authorization)
    try:
        return payments.link_for(invoice_id, client_id)
    except payments.PaymentError as exc:
        raise _fail(exc) from exc


@router.post("/invoice-links/{invoice_id}/send")
@limiter.limit("60/minute")
def send_invoice(request: Request, invoice_id: str, body: SendBody,
                 authorization: Optional[str] = Header(default=None)):
    require_owner(authorization)
    try:
        return payments.send_invoice(invoice_id, body.kind, body.channel, body.automatic)
    except payments.PaymentError as exc:
        raise _fail(exc) from exc


@router.post("/autopay/{client_id}/off")
@limiter.limit("20/minute")
def autopay_off(request: Request, client_id: str, authorization: Optional[str] = Header(default=None)):
    own_id = _owner_or_client(authorization)
    if own_id is not None and own_id != client_id:
        raise HTTPException(status_code=403, detail="Not allowed.")
    return {"off": payments.turn_off_autopay(client_id, "owner" if own_id is None else "client")}


@router.get("/pay/{token}")
@limiter.limit("60/minute")
def pay_view(request: Request, token: str):
    try:
        return payments.public_view(token)
    except payments.PaymentError as exc:
        raise _fail(exc) from exc


@router.post("/pay/{token}/checkout")
@limiter.limit("15/minute")
def pay_checkout(request: Request, token: str, body: CheckoutBody):
    try:
        return payments.start_checkout(token, body.method, body.autopay,
                                       ip=request.client.host if request.client else "",
                                       user_agent=request.headers.get("user-agent", ""))
    except payments.PaymentError as exc:
        raise _fail(exc) from exc


@router.post("/pay/{token}/return")
@limiter.limit("20/minute")
def pay_return(request: Request, token: str, body: ReturnBody):
    try:
        return payments.client_returned(token, body.session_id)
    except payments.PaymentError as exc:
        raise _fail(exc) from exc


@router.post("/pay/{token}/autopay-off")
@limiter.limit("10/minute")
def pay_autopay_off(request: Request, token: str):
    try:
        return payments.autopay_off_from_page(token)
    except payments.PaymentError as exc:
        raise _fail(exc) from exc


@router.post("/integrations/stripe/webhook")
@limiter.limit("600/minute")
async def stripe_webhook(request: Request):
    if not payments.configured():
        raise HTTPException(status_code=503, detail="Not configured.")
    body = await request.body()
    try:
        event = payments.read_event(body, request.headers.get("stripe-signature", ""))
    except payments.PaymentError as exc:
        raise _fail(exc) from exc
    # any error becomes a 500, so Stripe sends the event again later
    return {"ok": True, "result": await run_in_threadpool(payments.handle_event, event)}
