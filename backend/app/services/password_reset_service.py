"""one-time password reset tokens, stored hashed.

The raw token only ever exists in the emailed link. Firestore holds its
SHA-256 as the doc id of `password_reset_tokens/{hash}` (Admin SDK only, the
rules deny every client), so reading the collection never yields a working
link. A token is valid for TOKEN_TTL, works once, and issuing a new one for
the same account deletes that account's older unused tokens."""

import hashlib
import secrets
from datetime import datetime, timedelta, timezone
from typing import Optional

from google.cloud import firestore as gcf

from app.repositories.firestore_repository import FirestoreRepository

COLLECTION = "password_reset_tokens"
TOKEN_TTL = timedelta(minutes=60)
# per-account cooldown for self-service requests, so nobody can flood
# someone's inbox by hammering "Forgot password?" with their address
COOLDOWN = timedelta(seconds=60)


class InvalidResetToken(Exception):
    """unknown, used or expired token. Callers show one generic message."""


def hash_token(token: str) -> str:
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


def mask_email(email: str) -> str:
    local, _, domain = (email or "").partition("@")
    if not domain:
        return ""
    return f"{local[:1]}***@{domain}"


def _now() -> datetime:
    return datetime.now(timezone.utc)


def _aware(value) -> Optional[datetime]:
    if not isinstance(value, datetime):
        return None
    return value if value.tzinfo else value.replace(tzinfo=timezone.utc)


def _usable(record: Optional[dict], now: datetime) -> bool:
    if not record or record.get("usedAt") is not None:
        return False
    expires_at = _aware(record.get("expiresAt"))
    return expires_at is not None and now < expires_at


class PasswordResetService:
    def __init__(self) -> None:
        self.repo = FirestoreRepository(COLLECTION)

    def _delete(self, doc_id: str) -> None:
        if self.repo.db is None:
            FirestoreRepository._memory_store[COLLECTION].pop(doc_id, None)
        else:
            self.repo.db.collection(COLLECTION).document(doc_id).delete()

    def issue(self, uid: str, email: str, requested_by: str, enforce_cooldown: bool) -> Optional[str]:
        """create a token for `uid` and return it, or None when the
        self-service cooldown applies."""
        now = _now()
        existing = self.repo.list("uid", uid)
        if enforce_cooldown:
            for row in existing:
                created_at = _aware(row.get("createdAt"))
                if created_at and now - created_at < COOLDOWN:
                    return None
        for row in existing:
            if row.get("usedAt") is None and row.get("id"):
                self._delete(row["id"])

        token = secrets.token_urlsafe(32)
        self.repo.create_with_id(hash_token(token), {
            "uid": uid,
            "email": email,
            "requestedBy": requested_by,
            "createdAt": now,
            "expiresAt": now + TOKEN_TTL,
            "usedAt": None,
        })
        return token

    def check(self, token: str) -> Optional[dict]:
        """the token's record if it is still usable, else None."""
        record = self.repo.get_by_id(hash_token(token))
        return record if _usable(record, _now()) else None

    def consume(self, token: str) -> dict:
        """atomically mark the token used and return its record."""
        doc_id = hash_token(token)
        now = _now()
        if self.repo.db is None:
            record = self.repo.get_by_id(doc_id)
            if not _usable(record, now):
                raise InvalidResetToken()
            return self.repo.update(doc_id, {"usedAt": now})

        ref = self.repo.db.collection(COLLECTION).document(doc_id)

        @gcf.transactional
        def _claim(transaction) -> dict:
            snapshot = ref.get(transaction=transaction)
            record = snapshot.to_dict() if snapshot.exists else None
            if not _usable(record, now):
                raise InvalidResetToken()
            transaction.update(ref, {"usedAt": now})
            return record

        return _claim(self.repo.db.transaction())

    def release(self, token: str) -> None:
        """undo consume() when the password change itself failed, so the
        person can retry with the same link while it is still unexpired."""
        self.repo.update(hash_token(token), {"usedAt": None})
