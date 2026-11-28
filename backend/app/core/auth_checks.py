from typing import Optional

from fastapi import HTTPException, status
from firebase_admin import auth

from app.core.firebase import require_firebase_app


def verify_bearer(authorization: Optional[str]) -> dict:
    """verify a Firebase ID token from an `Authorization: Bearer` header and
    return its claims. 401 on anything missing or invalid."""
    if not authorization or not authorization.lower().startswith("bearer "):
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Missing bearer token")
    token = authorization.split(" ", 1)[1].strip()

    require_firebase_app()
    try:
        return auth.verify_id_token(token)
    except Exception as exc:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid or expired Firebase token",
        ) from exc


def require_owner(authorization: Optional[str]) -> dict:
    """verify_bearer, then require the server-set `role: owner` custom claim."""
    claims = verify_bearer(authorization)
    if claims.get("role") != "owner":
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="Owner role required")
    return claims
