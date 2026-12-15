import html
from typing import Optional

import resend

from app.core.config import settings

# Fixed templates for everything the public /comms/email route can send —
# subject/body live here, server-side, never accepted from a caller. This is
# what actually closes the "arbitrary HTML to arbitrary recipient" hole: a
# pre-auth caller can only select one of these four templates and fill in
# named params (which get HTML-escaped below), never compose real content.
_TEMPLATES: dict[str, dict] = {
    "request-confirmation": {
        "subject": "We received your request",
        "body": (
            "<p>Hi {name},</p>"
            "<p>Thanks for reaching out — we received your request and will "
            "follow up with a quote soon.</p>"
        ),
        "params": {"name"},
    },
    "owner-new-lead": {
        "subject": "New work request from {name}",
        "body": "<p>New request from {name} ({client_email}).</p><p>{description}</p>",
        "params": {"name", "client_email", "description"},
    },
    "appointment-reminder": {
        "subject": "Upcoming appointment reminder",
        "body": (
            "<p>Hi {client_name},</p>"
            "<p>This is a reminder that your appointment for Estimate "
            "#{estimate_number} is coming up soon.</p>"
        ),
        "params": {"client_name", "estimate_number"},
    },
    "invoice-reminder": {
        "subject": "Invoice {invoice_number} — payment reminder",
        "body": (
            "<p>Hi {client_name},</p>"
            "<p>This is a reminder that invoice {invoice_number} for "
            "${total} is still outstanding.</p>"
        ),
        "params": {"client_name", "invoice_number", "total"},
    },
    # not reachable via /comms/email at all (see contracts.py) — called as a
    # direct Python import instead, same as send_email is by one-off
    # scripts, since the caller (the new contracts router) already looks
    # the recipient address up server-side from the contract's own
    # snapshotted guardianEmail field rather than trusting a client-supplied
    # `to`. Reused unchanged for both the initial send and every reminder
    # resend, same as invoice-reminder's reuse pattern.
    "guardian-contract-signature": {
        "subject": "{employee_name}'s employment contract needs your signature",
        "body": (
            "<p>{employee_name} has started employment with {company_name}. "
            "Because they are a minor, their employment contract requires a "
            "parent or guardian's signature.</p>"
            "<p><a href=\"{sign_url}\">Review and sign the contract</a></p>"
            "<p>This link is unique to you and expires {expires_date}.</p>"
        ),
        "params": {"employee_name", "company_name", "sign_url", "expires_date"},
    },
    # The next two are only sent by routes/integrations.py (job applications
    # forwarded from the business website) — like guardian-contract-signature,
    # deliberately absent from EmailTemplateName, so /comms/email can't send
    # them. Recipients come from the signed website payload / owner_settings,
    # never from an unauthenticated caller.
    "owner-new-applicant": {
        "subject": "New job application from {name}",
        "body": (
            "<p>New job application from {name} ({applicant_email}, {phone}).</p>"
            "<p>Availability: {availability}</p>"
            "<p>Open Anchor's Applicants page to see the full application.</p>"
        ),
        "params": {"name", "applicant_email", "phone", "availability"},
    },
    "application-received": {
        "subject": "We received your application",
        "body": (
            "<p>Hi {name},</p>"
            "<p>Thanks for applying to work with {company_name} — we received "
            "your application and will be in touch soon.</p>"
        ),
        "params": {"name", "company_name"},
    },
    # Password reset (routes/password_reset.py). Also deliberately absent
    # from EmailTemplateName: the recipient is always the address Firebase
    # Auth has on file for the account, looked up server-side, never a
    # caller-supplied `to`.
    "password-reset": {
        "subject": "Reset your {company_name} password",
        "body": (
            "<p>Hi,</p>"
            "<p>Someone asked to reset the password for the {company_name} "
            "account that uses this email address.</p>"
            "<p><a href=\"{reset_url}\" style=\"display:inline-block;padding:10px 18px;"
            "background:#2e7d32;color:#ffffff;text-decoration:none;border-radius:6px;"
            "font-weight:600\">Choose a new password</a></p>"
            "<p>Or paste this link into your browser:<br>{reset_url}</p>"
            "<p>This link works once and expires in {expires_minutes} minutes.</p>"
            "<p>If you didn't ask for this, you can ignore this email. Your "
            "password won't change.</p>"
        ),
        "params": {"company_name", "reset_url", "expires_minutes"},
    },
    "password-changed": {
        "subject": "Your {company_name} password was changed",
        "body": (
            "<p>Hi,</p>"
            "<p>The password for your {company_name} account was just changed, "
            "and any other signed-in devices were signed out.</p>"
            "<p>If this wasn't you, contact {company_name} right away.</p>"
        ),
        "params": {"company_name"},
    },
}


# sent to clients/leads/applicants rather than the owner or a login: these go
# From CLIENT_FROM_EMAIL (info@) so a reply reaches the real inbox
CLIENT_TEMPLATES = {"request-confirmation", "appointment-reminder", "invoice-reminder",
                    "application-received"}


class EmailService:
    """sends transactional email via Resend."""

    def send_email(self, to: str, subject: str, html_body: str) -> bool:
        """low-level send with caller-supplied subject/body. Only ever call
        this from trusted server-side code (one-off scripts run directly by
        the developer/owner) — the public API never exposes this shape,
        since arbitrary HTML content is exactly what made /comms/email
        abusable before this file added templates. Use
        send_templated_email for anything reachable from a route."""
        if not settings.resend_api_key:
            raise RuntimeError("RESEND_API_KEY is not configured")

        resend.api_key = settings.resend_api_key
        try:
            resend.Emails.send({
                "from": settings.resend_from_email or "onboarding@resend.dev",
                "to": [to],
                "subject": subject,
                "html": html_body,
            })
        except Exception as exc:
            # never surface the raw Resend exception to a caller. RuntimeError
            # here is what the /email route already knows how to turn into a
            # clean 503 — without this, anything Resend raises that isn't a
            # RuntimeError (e.g. its own ResendError) falls through as an
            # uncaught 500 instead.
            raise RuntimeError("Failed to send email.") from exc
        return True

    def send_templated_email(self, to: str, template: str, params: dict[str, str]) -> bool:
        spec = _TEMPLATES.get(template)
        if spec is None:
            raise ValueError(f"Unknown email template: {template}")

        missing = spec["params"] - params.keys()
        if missing:
            raise ValueError(f"Missing params for template '{template}': {sorted(missing)}")

        # escape every param — the template scaffold itself is trusted HTML,
        # anything a caller supplied is not
        safe_params = {key: html.escape(str(params.get(key, ""))) for key in spec["params"]}
        subject = spec["subject"].format(**safe_params)
        html_body = spec["body"].format(**safe_params)
        if template in CLIENT_TEMPLATES and settings.client_from_email:
            self.send_client_email(to, html.unescape(subject), html_body)
            return True
        return self.send_email(to, subject, html_body)

    def send_client_email(self, to: str, subject: str, html_body: str, text_body: str = "",
                          bcc: str = "", headers: Optional[dict[str, str]] = None,
                          attachments: Optional[list[dict]] = None) -> str:
        """an email to a client or lead, From CLIENT_FROM_EMAIL with Reply-To
        set to it, so replies reach the real inbox. Returns Resend's id.
        Trusted server-side callers only: subject/body are not templated."""
        if not settings.resend_api_key:
            raise RuntimeError("RESEND_API_KEY is not configured")
        sender = settings.client_from_email or settings.resend_from_email or "onboarding@resend.dev"
        resend.api_key = settings.resend_api_key
        params: dict = {"from": sender, "to": [to], "subject": subject, "html": html_body,
                        "reply_to": [sender]}
        if text_body:
            params["text"] = text_body
        if bcc and bcc.strip().lower() != to.strip().lower():
            params["bcc"] = [bcc]
        if headers:
            params["headers"] = headers
        if attachments:  # [{"filename": ..., "content": base64 string}]
            params["attachments"] = attachments
        try:
            result = resend.Emails.send(params)
        except Exception as exc:
            raise RuntimeError("Failed to send email.") from exc
        return (result or {}).get("id", "") if isinstance(result, dict) else getattr(result, "id", "")
