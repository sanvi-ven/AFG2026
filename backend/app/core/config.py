from pydantic import model_validator
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    """application settings and configuration from environment"""
    app_name: str = "Anchor API"
    api_v1_prefix: str = "/api/v1"
    firebase_project_id: str = "afg2026a"
    google_service_account_path: str = "service-account.json"
    use_mock_firestore: bool = False
    dev_auth_bypass: bool = False

    # CORS allowlist — comma-separated in the env var, e.g.
    # "https://anchor-orpin.vercel.app,https://your-custom-domain.com".
    allowed_origins_raw: str = "https://anchor-orpin.vercel.app"

    # the single production frontend URL — used server-side to build links
    # emailed to someone with no app session (e.g. the guardian contract
    # co-sign link in routes/contracts.py), distinct from allowed_origins
    # above since that list may contain multiple/local origins.
    frontend_base_url: str = "https://anchor-orpin.vercel.app"

    # Additionally allow any localhost/127.0.0.1 origin (any port) — for
    # running the Flutter web app locally against this backend. Defaults
    # off, so Cloud Run (which never sets this) stays production-only; set
    # ALLOW_LOCALHOST_CORS=true in a local .env to develop against it.
    allow_localhost_cors: bool = False

    # emails allowed to claim the "owner" role on signup — comma-separated.
    # nobody else can self-assign owner no matter what they send the API.
    owner_emails_raw: str = "info@rplandscaping.org"

    resend_api_key: str = ""
    resend_from_email: str = ""

    cloudinary_cloud_name: str = ""
    cloudinary_api_key: str = ""
    cloudinary_api_secret: str = ""

    twilio_account_sid: str = ""
    twilio_auth_token: str = ""
    twilio_from_number: str = ""

    # Shared secret for the business website (rplandscaping.org) forwarding
    # its quote requests and job applications here — see
    # routes/integrations.py. Server-to-server only: the website's backend
    # signs every call with this (HMAC-SHA256), it's never in any browser.
    # Empty = the integration routes refuse every call (503).
    website_integration_secret: str = ""

    # Client-facing email (lead replies, appointment/invoice reminders, job
    # application receipts) is sent From this address, with Reply-To set to
    # it, so replies land in the real inbox. Empty = RESEND_FROM_EMAIL.
    # Owner alerts and password emails always stay on RESEND_FROM_EMAIL.
    # e.g. "Ryan at RP Landscaping <info@rplandscaping.org>"
    client_from_email: str = ""
    # BCC'd on every lead email Anchor sends, so the conversation is in that
    # mailbox too (mail sent through Resend never shows in its Sent folder).
    lead_bcc_email: str = ""

    # Online invoice payments (services/payment_service.py). The key and the
    # webhook signing secret are secrets (stripe-secret-key,
    # stripe-webhook-secret); the two pmc_ ids are not. All four come from
    # scripts/setup_stripe.py. Payments are off until every one is set.
    stripe_secret_key: str = ""
    stripe_webhook_secret: str = ""
    stripe_pmc_card: str = ""
    stripe_pmc_bank: str = ""

    # Online quotes (services/quote_link_service.py): how long a quote link
    # works before it expires, if it isn't approved or revised first
    quote_link_ttl_days: int = 30

    # Quo (formerly OpenPhone): texts to leads go out from the business's Quo
    # number, and Quo's webhooks log every text and call. API key from Quo
    # Workspace Settings > API (Secret Manager: quo-api-key); phone number id
    # is the PN... id of the business line; webhook secret is the whsec_...
    # key returned when the webhook was created (scripts/create_quo_webhook.py,
    # Secret Manager: quo-webhook-secret). Unset = no Quo texts, no logging.
    quo_api_key: str = ""
    quo_phone_number_id: str = ""
    quo_webhook_secret: str = ""

    # Shared secret for the Google Apps Script that copies the info@ mailbox's
    # lead/client emails into Anchor's log (integrations/gmail-log/). Same
    # signing scheme as the website integration. Empty = route refuses (503).
    gmail_log_secret: str = ""

    # Meta (Facebook/Instagram) Lead Ads webhook. App secret signs the
    # webhook; the verify token is any string also typed into the Meta app's
    # webhook settings; the page token reads each lead's answers.
    meta_app_secret: str = ""
    meta_verify_token: str = ""
    meta_page_access_token: str = ""
    meta_graph_version: str = "v24.0"
    # lead send queue (lead_outbox_service.py): minutes a queued message
    # waits for the owner to cancel it, and the service account Cloud
    # Scheduler signs its every-5-minutes "send what's due" call with
    lead_outbox_delay_minutes: int = 30
    lead_outbox_scheduler_email: str = ""
    # instant replies to leads (lead_autoreply_service.py): the Anthropic API
    # key, 'send' | 'queue' | 'off', and the Cloud Tasks queue
    # (projects/<p>/locations/<region>/queues/<name>) that runs each decision
    anthropic_api_key: str = ""
    lead_autoreply_mode: str = "send"
    lead_autoreply_queue: str = ""

    # Secret path key for the assistant MCP connector (app/assistant/):
    # the connector URL is /mcp/<this>. Lives in Secret Manager
    # (anchor-mcp-key). Unset or shorter than 32 chars = endpoint disabled.
    anchor_mcp_key: str = ""

    # This API's own public URL. The assistant connector's OAuth issuer and
    # resource (<this>/mcp) are built from it, so it must be the exact URL
    # claude.ai connects to. Locally: http://localhost:8000.
    public_api_base_url: str = "https://anchor-backend-1001439279043.us-central1.run.app"

    # Exact redirect URIs an OAuth client may register for the assistant
    # connector, comma-separated. Anything else is refused at /register and
    # /authorize, so a code can only ever be sent back to Claude.
    mcp_oauth_redirect_uris_raw: str = (
        "https://claude.ai/api/mcp/auth_callback,https://claude.com/api/mcp/auth_callback"
    )
    # Also allow http://localhost:<any port> redirects (MCP Inspector). Local
    # dev only; never set on Cloud Run.
    mcp_oauth_allow_localhost_redirects: bool = False

    model_config = SettingsConfigDict(env_file=".env", extra="ignore")

    @property
    def allowed_origins(self) -> list[str]:
        return [origin.strip() for origin in self.allowed_origins_raw.split(",") if origin.strip()]

    @property
    def mcp_oauth_redirect_uris(self) -> list[str]:
        return [uri.strip() for uri in self.mcp_oauth_redirect_uris_raw.split(",") if uri.strip()]

    @property
    def owner_emails(self) -> list[str]:
        return [email.strip().lower() for email in self.owner_emails_raw.split(",") if email.strip()]

    @model_validator(mode="after")
    def _forbid_dev_bypass_against_real_firestore(self) -> "Settings":
        # dev_auth_bypass exists only so local dev can hit the API without a
        # real Firebase token when there's no real Firestore behind it either
        # (USE_MOCK_FIRESTORE=true). The two must never be enabled together —
        # that combination means fake auth tokens granting access to real
        # business data, which is exactly the gap this check exists to close.
        if self.dev_auth_bypass and not self.use_mock_firestore:
            raise RuntimeError(
                "DEV_AUTH_BYPASS=true is not allowed while USE_MOCK_FIRESTORE=false. "
                "Refusing to start: this combination would let anyone in with a "
                "fake 'dev-owner'/'dev-employee'/'dev-client' token against real data."
            )
        return self


settings = Settings()
