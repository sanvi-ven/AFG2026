"""Mowing contracts (services/mowing_service.py): the schedule message the
owner sends once the season is scheduled, and the crew's "on the way"
heads-up to the next client. Billing runs on the lead-outbox timer."""

import logging
from typing import Optional

from fastapi import APIRouter, Header, HTTPException, Request
from pydantic import BaseModel, Field

from app.core.auth_checks import require_owner, verify_bearer
from app.core.rate_limit import limiter
from app.services import mowing_service as mowing
from app.services import quote_link_service as quotes

logger = logging.getLogger(__name__)
router = APIRouter()


def _fail(exc: Exception) -> HTTPException:
    return HTTPException(status_code=getattr(exc, "status", 400), detail=str(exc))


class ScheduleNoticeBody(BaseModel):
    # the client's other contracts scheduled along with this one
    others: list[str] = Field(default_factory=list, max_length=30)


@router.post("/mowing/{estimate_id}/schedule-notice")
@limiter.limit("20/minute")
def schedule_notice(request: Request, estimate_id: str, body: Optional[ScheduleNoticeBody] = None,
                    authorization: Optional[str] = Header(default=None)):
    require_owner(authorization)
    try:
        return mowing.send_schedule_notice(estimate_id, body.others if body else None)
    except (mowing.MowingError, quotes.QuoteLinkError) as exc:
        raise _fail(exc) from exc


class OnTheWayBody(BaseModel):
    minutes: int = Field(ge=1, le=240)


@router.post("/jobs/{job_id}/on-the-way")
@limiter.limit("30/minute")
def on_the_way(request: Request, job_id: str, body: OnTheWayBody,
               authorization: Optional[str] = Header(default=None)):
    claims = verify_bearer(authorization)
    if claims.get("role") not in {"owner", "employee"}:
        raise HTTPException(status_code=403, detail="Staff only.")
    try:
        return mowing.on_the_way(job_id, body.minutes, claims)
    except (mowing.MowingError, quotes.QuoteLinkError) as exc:
        raise _fail(exc) from exc
