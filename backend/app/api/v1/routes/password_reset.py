import logging
from typing import Optional

from fastapi import APIRouter, BackgroundTasks, Header, HTTPException, Query, Request, status
from firebase_admin import auth

from app.core.auth_checks import require_owner
from app.core.config import settings
from app.core.firebase import initialize_firebase_app, require_firebase_app
from app.core.rate_limit import limiter
from app.repositories.firestore_repository import FirestoreRepository
from app.schemas.password_reset import (
    OwnerSendResetRequest,
    OwnerSendResetResult,
    PasswordResetCheckResult,
    PasswordResetConfirm,
    PasswordResetConfirmResult,
    PasswordResetRequest,
    PasswordResetRequestResult,
)
from app.services.email_service import EmailService
from app.services.password_reset_service import (
    TOKEN_TTL,
    InvalidResetToken,
    PasswordResetService,
    mask_email,
)

router = APIRouter()
"""Anchor's own password reset, replacing Firebase's sendPasswordResetEmail.
Emails go out through Resend from RESEND_FROM_EMAIL (noreply@rplandscaping.org)
and the link opens Anchor's /reset-password page. Firebase Auth still holds
the password; confirm sets it with the Admin SDK. Token handling lives in
services/password_reset_service.py."""

logger = logging.getLogger(__name__)
email_service = EmailService()
reset_service = PasswordResetService()

_INVALID_LINK = "This reset link is invalid or has expired. Request a new one."
_EXPIRES_MINUTES = str(int(TOKEN_TTL.total_seconds() // 60))


def _company_name() -> str:
    doc = FirestoreRepository("owner_settings").get_by_id("default") or {}
    return (doc.get("company_name") or "Anchor").strip()


def _reset_link(token: str) -> str:
    return f"{settings.frontend_base_url}/reset-password?token={token}"


def _email_link(to: str, token: str) -> None:
    email_service.send_templated_email(to, "password-reset", {
        "company_name": _company_name(),
        "reset_url": _reset_link(token),
        "expires_minutes": _EXPIRES_MINUTES,
    })


def _self_service_reset(email: str) -> None:
    """runs after the response is sent, so the response time and body are
    the same whether or not the address has an account."""
    uid = None
    try:
        initialize_firebase_app()
        try:
            user = auth.get_user_by_email(email.strip().lower())
        except auth.UserNotFoundError:
            return
        uid = user.uid
        if user.disabled or not user.email:
            return
        token = reset_service.issue(user.uid, user.email, "self", enforce_cooldown=True)
        if token is None:
            return
        _email_link(user.email, token)
    except Exception:
        # never the token or the address, just enough to find it in Resend
        logger.exception("Self-service password reset failed (uid=%s)", uid)


@router.post("/request", response_model=PasswordResetRequestResult)
@limiter.limit("5/minute")
def request_reset(
    request: Request,
    payload: PasswordResetRequest,
    background_tasks: BackgroundTasks,
) -> PasswordResetRequestResult:
    background_tasks.add_task(_self_service_reset, str(payload.email))
    return PasswordResetRequestResult(sent=True)


@router.get("/check", response_model=PasswordResetCheckResult)
@limiter.limit("30/minute")
def check_reset(request: Request, token: str = Query(default="", max_length=128)) -> PasswordResetCheckResult:
    record = reset_service.check(token) if token else None
    if not record:
        return PasswordResetCheckResult(valid=False)
    return PasswordResetCheckResult(valid=True, email_hint=mask_email(record.get("email", "")))


@router.post("/confirm", response_model=PasswordResetConfirmResult)
@limiter.limit("10/minute")
def confirm_reset(request: Request, payload: PasswordResetConfirm) -> PasswordResetConfirmResult:
    require_firebase_app()
    try:
        record = reset_service.consume(payload.token)
    except InvalidResetToken:
        raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail=_INVALID_LINK)

    uid = record["uid"]
    try:
        auth.update_user(uid, password=payload.new_password)
    except auth.UserNotFoundError:
        raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail=_INVALID_LINK)
    except Exception:
        logger.exception("Password update failed (uid=%s)", uid)
        reset_service.release(payload.token)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Could not update your password. Please try again.",
        )

    # sign out every other session that may belong to whoever had the old password
    try:
        auth.revoke_refresh_tokens(uid)
    except Exception:
        logger.exception("Revoking sessions after password reset failed (uid=%s)", uid)

    try:
        email_service.send_templated_email(record["email"], "password-changed", {
            "company_name": _company_name(),
        })
    except Exception:
        logger.exception("Password-changed notice failed (uid=%s)", uid)

    return PasswordResetConfirmResult(updated=True)


@router.post("/send", response_model=OwnerSendResetResult)
@limiter.limit("20/minute")
def owner_send_reset(
    request: Request,
    payload: OwnerSendResetRequest,
    authorization: Optional[str] = Header(default=None),
) -> OwnerSendResetResult:
    """owner: send a reset link to an employee or client. The account is
    resolved from the profile doc's own `uid`, never a caller-supplied
    address. The link is returned too, so the owner can text it if the
    email never shows up."""
    require_owner(authorization)

    collection = "employee_signups" if payload.role == "employee" else "client_signups"
    profile = FirestoreRepository(collection).get_by_id(payload.profile_id) or {}
    uid = (profile.get("uid") or "").strip()
    if not uid:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="This person hasn't set up a login yet.",
        )

    try:
        user = auth.get_user(uid)
    except auth.UserNotFoundError:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="No login found for this person.")
    if user.disabled:
        raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="This login is disabled.")
    if not user.email:
        raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="This login has no email address.")

    token = reset_service.issue(uid, user.email, "owner", enforce_cooldown=False)
    email_sent = True
    try:
        _email_link(user.email, token)
    except Exception:
        logger.exception("Owner-sent password reset email failed (uid=%s)", uid)
        email_sent = False

    return OwnerSendResetResult(email=user.email, email_sent=email_sent, link=_reset_link(token))
