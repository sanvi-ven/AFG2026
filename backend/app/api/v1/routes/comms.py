from typing import Optional

from fastapi import APIRouter, Header, HTTPException, Request, status

from app.core.auth_checks import require_owner
from app.core.rate_limit import limiter
from app.schemas.comms import EmailSendRequest, SendResult, SmsSendRequest
from app.services.email_service import EmailService
from app.services.sms_service import TEMPLATE_AUDIENCE as SMS_TEMPLATE_AUDIENCE, SmsService

router = APIRouter()
"""outbound email/sms dispatch. Two email templates (request-confirmation,
owner-new-lead) and one SMS template (request-received) are reachable
pre-auth — they're what the public "Request a Quote" form fires before
anyone has an account. Everything else (the other two email templates, and
every raw-`body` /sms send) requires a real owner session. See
email_service.py / sms_service.py for why the pre-auth-reachable content is
template-only rather than caller-supplied free text."""
email_service = EmailService()
sms_service = SmsService()

_OWNER_ONLY_EMAIL_TEMPLATES = {"appointment-reminder", "invoice-reminder"}
# One static limit covers both the pre-auth and owner-authenticated
# templates on this route (slowapi's decorator runs before the request body
# is parsed, so it can't branch on `payload.template`) — content is now
# template-only regardless of auth state (see email_service.py), so the
# residual risk from a generous-looking limit is spam/cost, not phishing;
# 20/hour is loose enough for an owner's reminder-scan batch, tight enough
# to bound anonymous abuse of the two public templates.
_EMAIL_LIMIT = "20/hour"
_SMS_LIMIT = "30/minute"


def _require_owner(authorization: Optional[str]) -> None:
    require_owner(authorization)


@router.post("/email", response_model=SendResult)
@limiter.limit(_EMAIL_LIMIT)
def send_email(
    request: Request,
    payload: EmailSendRequest,
    authorization: Optional[str] = Header(default=None),
) -> SendResult:
    if payload.template in _OWNER_ONLY_EMAIL_TEMPLATES:
        _require_owner(authorization)

    try:
        email_service.send_templated_email(payload.to, payload.template, payload.params)
    except ValueError as exc:
        raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail=str(exc)) from exc
    except RuntimeError as exc:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE, detail=str(exc)) from exc
    return SendResult(sent=True)


def _client_text(to: str, body: str) -> SendResult:
    from app.services import lead_comms_service

    try:
        lead_comms_service.send_client_text(to, body, sent_by="anchor")
    except lead_comms_service.ClientTextHeld as exc:
        return SendResult(sent=False, held=True, reason=str(exc))
    except Exception as exc:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                            detail="Failed to send SMS.") from exc
    return SendResult(sent=True)


@router.post("/sms", response_model=SendResult)
@limiter.limit(_SMS_LIMIT)
def send_sms(
    request: Request,
    payload: SmsSendRequest,
    authorization: Optional[str] = Header(default=None),
) -> SendResult:
    """client texts go from the Quo line (held until it's connected);
    employee and owner texts from the Twilio number"""
    if payload.template is not None:
        # the one pre-auth path — content is fixed server-side (see
        # sms_service.py), so a caller can only select a template and fill
        # in named params, never compose free-text message content. The
        # template decides the audience, never the caller.
        try:
            if SMS_TEMPLATE_AUDIENCE.get(payload.template, "client") == "client":
                return _client_text(payload.to, sms_service.render(payload.template, payload.params))
            sms_service.send_templated_sms(payload.to, payload.template, payload.params)
        except ValueError as exc:
            raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail=str(exc)) from exc
        except RuntimeError as exc:
            raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE, detail=str(exc)) from exc
        return SendResult(sent=True)

    _require_owner(authorization)
    if payload.audience == "client":
        return _client_text(payload.to, payload.body)
    try:
        sms_service.send_sms(payload.to, payload.body, audience=payload.audience)
    except RuntimeError as exc:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE, detail=str(exc)) from exc
    return SendResult(sent=True)
