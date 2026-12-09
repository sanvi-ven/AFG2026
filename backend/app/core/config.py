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
