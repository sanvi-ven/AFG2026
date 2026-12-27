from fastapi import APIRouter

from app.api.v1.routes import (
    assistant_oauth,
    auth,
    comms,
    contracts,
    integrations,
    lead_webhooks,
    mowing,
    password_reset,
    payments,
    photos,
    quote_links,
)

'''aggregates all v1 api route routers with prefixes and tags'''
api_router = APIRouter()
api_router.include_router(auth.router, prefix="/auth", tags=["auth"])
api_router.include_router(password_reset.router, prefix="/auth/password-reset", tags=["auth"])
api_router.include_router(comms.router, prefix="/comms", tags=["comms"])
api_router.include_router(contracts.router, prefix="/contracts", tags=["contracts"])
api_router.include_router(photos.router, prefix="/photos", tags=["photos"])
api_router.include_router(integrations.router, prefix="/integrations", tags=["integrations"])
api_router.include_router(lead_webhooks.router, prefix="/integrations", tags=["integrations"])
api_router.include_router(assistant_oauth.router, prefix="/assistant-oauth", tags=["assistant"])
api_router.include_router(quote_links.router, tags=["quotes"])
api_router.include_router(mowing.router, tags=["mowing"])
api_router.include_router(payments.router, tags=["payments"])
