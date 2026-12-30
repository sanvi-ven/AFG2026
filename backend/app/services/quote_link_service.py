"""Online quotes: a no-login link where a client picks their options, sees
the total change as they go, signs, and approves (or asks for changes).

One link per estimate, in `estimate_links/{estimateId}`:
  tokenHash   SHA-256 of the random token in the URL (lookups are by hash)
  url         the full link, so the owner can copy it again later
  status      active | approved | revoked | outdated
  expiresAt   30 days after it was made
  fingerprint the estimate's priced content when the link was made
plus view counts, when/how it was sent, and the approval/change times.

A link stops working when the estimate is approved, revised or edited (the
fingerprint no longer matches; the app also marks it `outdated` right away),
turned off, or 30 days pass, whichever comes first. "New link" replaces the
token, so an old link dies the moment a new one is made.

Several properties at once: a cleanup or mowing estimate covers one property,
so quoting several makes one estimate each, sharing a `groupId`. Their links
share one token, so one URL shows them all: the client picks for each, signs
once, and approves all of them or only some (the rest stay open on the same
link). Everything after that (approval record, jobs, billing) is per estimate.
Editing one only outdates that one; making a new link covers every estimate
of the group still waiting, and leaves approved ones on the link they had.

The approval itself is `estimate_approvals/{estimateId}` (owner-only): the
typed name, the drawn signature (PNG), the policy agreement, the picks and
total, IP and browser. The estimate gets `status: approved`, the picks, and
a small `clientApproval` summary for the card.

The link goes out on the channel the conversation is on (text stays text,
email stays email), from the Quo line or info@ (never the Twilio number,
which is for employees only; no Quo = no client texts), and the approval confirmation
follows the channel the link was sent on. The signed PDF is attached when
that's email; on text, the confirmation links back to the quote page, which
has the download.
"""

from __future__ import annotations

import base64
import binascii
import hashlib
import html
import io
import json
import logging
import secrets
import uuid
from datetime import datetime, timedelta
from typing import Any, Optional

from PIL import Image

from app.core.config import settings
from app.repositories.firestore_repository import FirestoreRepository
from app.services import estimate_templates as templates
from app.services import lead_comms_service as comms
from app.services import quo_service
from app.services import quote_pdf
from app.services.anchor_data_service import (
    BUSINESS_TZ,
    OWNER_RECIPIENT_ID,
    AnchorDataError,
    _as_datetime,
    _client_address,
    _client_name,
    _clip,
    _iso,
    _now,
    _str,
)

logger = logging.getLogger(__name__)

LINKS = "estimate_links"
APPROVALS = "estimate_approvals"
LINKABLE = {"pending", "changes_requested"}
NO_LOGIN_EMAIL_SUFFIX = "@no-login.internal"
MAX_SIGNATURE_BYTES = 150_000
MAX_GROUP = 20  # estimates on one link
SCHEDULE_REMINDER_AFTER = timedelta(hours=20)

NOTIFY_VIEWED = "quoteViewed"
NOTIFY_APPROVED = "quoteApproved"
NOTIFY_CHANGES = "quoteChangesRequested"
NOTIFY_SCHEDULE = "quoteScheduleReminder"

_STATE_MESSAGES = {
    "expired": "This quote link has expired.",
    "outdated": "This quote has been updated since this link was sent.",
    "closed": "This quote is no longer open.",
    "invalid": "This link isn't valid.",
}


class QuoteLinkError(ValueError):
    """caller-facing; `status` is the HTTP status the route should use"""

    def __init__(self, message: str, status: int = 400):
        super().__init__(message)
        self.status = status


# ---------- small helpers ----------

def _hash(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def _repo(name: str) -> FirestoreRepository:
    return FirestoreRepository(name)


def _ttl() -> timedelta:
    return timedelta(days=max(1, settings.quote_link_ttl_days))


def fingerprint(estimate: dict) -> str:
    """everything a client agrees to except their own picks: a change to any
    of it means the link they have shows something that no longer exists"""
    details = templates.details_of(estimate)
    if isinstance(details, dict):
        details = {k: v for k, v in details.items() if k != "selection"}
    content = {
        "type": estimate.get("type") or "standard",
        "clientId": estimate.get("clientId"),
        "services": estimate.get("services") or [],
        "details": details,
        "discount": estimate.get("discount"),
        "notes": _str(estimate.get("notes")),
        "terms": _str(estimate.get("terms")),
        "depositPercent": estimate.get("depositPercent"),
        "revisionNumber": estimate.get("revisionNumber") or 1,
    }
    return hashlib.sha256(json.dumps(content, sort_keys=True, default=str).encode()).hexdigest()


def _owner() -> dict:
    return _repo("owner_settings").get_by_id("default") or {}


def _business() -> dict:
    owner = _owner()
    return {"name": _str(owner.get("company_name")) or "Your quote", "address": _str(owner.get("address")),
            "phone": _str(owner.get("phone")), "email": _str(owner.get("email"))}


def _logo(owner: Optional[dict] = None) -> str:
    owner = owner if owner is not None else _owner()
    url = _str(owner.get("logo_url"))
    if url.startswith("https://"):
        return url
    raw = _str(owner.get("logo_base64"))
    if raw and len(raw) < 700_000:
        return _small_logo(raw)
    return ""


_logo_cache: dict[str, str] = {}


def _small_logo(raw: str) -> str:
    """the logo the page shows at most 120x48: a 2x copy (240x96 box),
    palette PNG, ~10KB instead of the ~250KB original. Cached per logo."""
    key = hashlib.sha256(raw.encode()).hexdigest()
    if key in _logo_cache:
        return _logo_cache[key]
    data = raw.split(",", 1)[1] if raw.startswith("data:") else raw
    try:
        image = Image.open(io.BytesIO(base64.b64decode(data)))
        image.load()
        image = image.convert("RGBA")
        bbox = image.getchannel("A").getbbox()  # drop empty margins
        if bbox:
            image = image.crop(bbox)
        image.thumbnail((240, 96), Image.LANCZOS)
        small = image.quantize(colors=32, method=Image.FASTOCTREE, dither=Image.NONE)
        out = io.BytesIO()
        small.save(out, format="PNG", optimize=True)
        result = "data:image/png;base64," + base64.b64encode(out.getvalue()).decode()
    except Exception:
        logger.warning("couldn't shrink the logo; leaving it off the quote page")
        result = ""
    if len(_logo_cache) > 8:
        _logo_cache.clear()
    _logo_cache[key] = result
    return result


def _real_email(value: Any) -> str:
    email = comms.email_key(value)
    return "" if not email or email.endswith(NO_LOGIN_EMAIL_SUFFIX) else email


def _first_name(name: str) -> str:
    parts = _str(name).split()
    return parts[0].capitalize() if parts else "there"


def _local(dt: Optional[datetime]) -> Optional[datetime]:
    return dt.astimezone(BUSINESS_TZ) if dt else None


def _notify(kind: str, title: str, body: str, estimate_id: str) -> None:
    note_id = str(uuid.uuid4())
    try:
        _repo("notifications").create_with_id(note_id, {
            "id": note_id, "recipientRole": "owner", "recipientId": OWNER_RECIPIENT_ID, "type": kind,
            "title": _clip(title, 120), "body": _clip(body, 1000), "relatedId": estimate_id,
            "createdAt": _now(), "isRead": False,
        })
    except Exception:
        logger.exception("quote link notification failed")


def _template_label(estimate: dict) -> str:
    return {"fall_cleanup": "fall cleanup ", "spring_cleanup": "spring cleanup ",
            "mowing": "mowing "}.get(estimate.get("type") or "", "")


def _public_info(template, details: Optional[dict]) -> dict:
    """template wording for the quote page's total (e.g. mowing: "Per mow")"""
    info = getattr(template, "public_info", None)
    return info(details) if info and details is not None else {}


# ---------- who the client is, and how to reach them ----------

def _contact(estimate: dict) -> dict:
    """the client's name and reachable phone/email, filling gaps from the
    quote request this estimate answers"""
    client = _repo("client_signups").get_by_id(_str(estimate.get("clientId"))) or {}
    request = None
    if _str(estimate.get("sourceRequestId")):
        request = _repo("requests").get_by_id(_str(estimate.get("sourceRequestId")))
        if request is not None:
            request = request | {"id": _str(estimate.get("sourceRequestId"))}
    name = _client_name(client) if client else _str((request or {}).get("name"))
    phone = comms.to_e164(client.get("phone_number") or client.get("phone")) or \
        comms.to_e164((request or {}).get("phone"))
    email = _real_email(client.get("email")) or _real_email((request or {}).get("email"))
    return {
        "client": client, "request": request, "name": name or "there", "phone": phone, "email": email,
        "address": _client_address(client) or _str((request or {}).get("address")),
        "smsOptIn": bool(client.get("sms_opt_in", client.get("smsOptIn", False)))
        or bool((request or {}).get("smsOptIn")),
    }


def bill_to_lines(client: dict, address: str, doc: dict, *, template: bool = False) -> list[str]:
    """PdfLayoutHelpers.billToLines: who pays and where they're billed, then
    where the work is when that's somewhere else"""
    name, email = _client_name(client), _real_email(client.get("email")) or ""
    billing_name, billing_address = _str(client.get("billing_name")), _str(client.get("billing_address"))
    billed = billing_address or address
    several = templates.has_several_properties(doc.get("services") or [])
    service = "" if several else (_str(doc.get("propertyAddress")) if doc.get("propertyId") else address)
    lines = [billing_name or name]
    if billing_name and billing_name != name:
        lines.append(f"Attn: {name}")
    if billing_name or billing_address or not template:
        lines.append(billed)
    if not template:
        lines.append(_str(client.get("phone_number") or client.get("phone")))
    lines.append(email)
    if service and (template or service != billed):
        lines.append(f"Service address: {service}")
    return [line for line in lines if line]


def grouped_lines(lines: list[dict], out: Any) -> list[dict]:
    """line items for a web page, in property order, each carrying the
    address to show above it when the document covers several properties"""
    return [out(line) | ({"property": group["address"]} if group["address"] else {})
            for group in templates.property_groups(lines) for line in group["lines"]]


def _conversation(contact: dict, estimate: dict) -> list[dict]:
    """every logged text/email with this client, oldest first"""
    rows: dict[str, dict] = {}
    request = contact.get("request")
    if request:
        for e in comms._logs_for(_str(request.get("id"))):
            rows[_str(e.get("id"))] = e
    client_id = _str(estimate.get("clientId"))
    if client_id:
        for e in _repo(comms.LOG).list("clientId", client_id):
            rows[_str(e.get("id"))] = e
    epoch = datetime.min.replace(tzinfo=BUSINESS_TZ)
    return sorted(rows.values(), key=lambda e: _as_datetime(e.get("at")) or epoch)


def _opted_out(logs: list[dict]) -> bool:
    return comms._opted_out(logs)


def channels(estimate: dict, contact: Optional[dict] = None) -> dict:
    """what can be sent, and the default: the channel the conversation is
    already on (text stays text, email stays email), else their preference"""
    contact = contact or _contact(estimate)
    logs = _conversation(contact, estimate)
    text_reason = ""
    if not contact["phone"]:
        text_reason = "No mobile number on file."
    elif _opted_out(logs):
        text_reason = "They replied STOP to texts."
    elif not quo_service.configured():
        # the Twilio number is for employees only (owner's rule, 2026-12-14):
        # client texts wait for the Quo line
        text_reason = "Waiting on Quo. Texts to clients only go from the business line."
    email_reason = ""
    if not contact["email"]:
        email_reason = "No email address on file."
    elif not settings.resend_api_key:
        email_reason = "Email isn't set up yet."

    last = next((e for e in reversed(logs) if e.get("channel") in {"text", "email"}), None)
    if last:
        preferred, why = last["channel"], f"your conversation with them is over {last['channel']}"
    else:
        pref = _str((contact.get("request") or {}).get("preferredContact"))
        if pref == "email":
            preferred, why = "email", "they prefer email"
        elif pref in {"text", "call"}:
            preferred, why = "text", "they prefer texts"
        else:
            preferred, why = ("text", "no conversation yet") if contact["phone"] else ("email", "no conversation yet")
    available = {"text": not text_reason, "email": not email_reason}
    default = preferred if available[preferred] else next((c for c in ("text", "email") if available[c]), None)
    return {
        "text": {"available": available["text"], "reason": text_reason, "to": contact["phone"] or ""},
        "email": {"available": available["email"], "reason": email_reason, "to": contact["email"] or ""},
        "default": default, "conversationChannel": preferred, "why": why,
    }


def _send_text(contact: dict, estimate: dict, body: str, kind: str = "message", sent_by: str = "anchor") -> str:
    """from the Quo business line only: the Twilio number is reserved for
    employees, so with no Quo there is no client text at all"""
    if not quo_service.configured():
        raise QuoteLinkError("Waiting on Quo. Texts to clients only go from the business line.")
    to = contact["phone"]
    message = quo_service.send_text(to, body)
    comms.log_message(channel="text", direction="outbound", body=body, request=contact.get("request"),
                      client_id=_str(estimate.get("clientId")) or None, counterpart=to, sent_by=sent_by,
                      kind=kind, source="quo", external_id=_str(message.get("id")) or None)
    return "quo"


def _send_email(contact: dict, estimate: dict, subject: str, text: str, html_body: str,
                attachments: Optional[list[dict]] = None, kind: str = "message", sent_by: str = "anchor") -> None:
    """continues the client's email thread when there is one (same rules as
    lead emails: In-Reply-To the latest, References the chain, "Re:" subject)"""
    from email.utils import parseaddr

    from app.services.email_service import EmailService

    to = contact["email"]
    request = contact.get("request")
    entry_id = f"resend-{uuid.uuid4().hex}"
    domain = (parseaddr(settings.client_from_email)[1] or "anchor.local").split("@")[-1]
    message_id = f"<{entry_id}@{domain}>"
    headers = {"X-Anchor-Log-Id": entry_id, "Message-ID": message_id}
    chain = [_str(e.get("messageIdHeader")) for e in _conversation(contact, estimate)
             if e.get("channel") == "email" and _str(e.get("messageIdHeader"))]
    chain = list(dict.fromkeys(chain))
    if chain:
        headers["In-Reply-To"] = chain[-1]
        headers["References"] = " ".join(chain[-20:])
        last_subject = next((_str(e.get("subject")) for e in reversed(_conversation(contact, estimate))
                             if e.get("channel") == "email" and _str(e.get("subject"))), "")
        if last_subject:
            subject = last_subject if last_subject.lower().startswith("re:") else f"Re: {last_subject}"
    EmailService().send_client_email(to, subject, html_body, text, bcc=settings.lead_bcc_email, headers=headers,
                                     attachments=attachments)
    comms.log_message(channel="email", direction="outbound", body=text, request=request,
                      client_id=_str(estimate.get("clientId")) or None, counterpart=to, sent_by=sent_by,
                      kind=kind, source="resend", external_id=entry_id, subject=subject, message_id_header=message_id)


def _email_html(text: str, button_label: str, url: str) -> str:
    paragraphs = [p.strip() for p in text.replace("\r\n", "\n").split("\n\n") if p.strip()]
    body = "".join(f"<p>{html.escape(p).replace(chr(10), '<br>')}</p>" for p in paragraphs)
    if not url:
        return body
    safe = html.escape(url, quote=True)
    return (body + f'<p style="margin:24px 0"><a href="{safe}" style="background:#2e7d32;color:#ffffff;'
            f'padding:12px 22px;border-radius:8px;text-decoration:none;font-weight:600;display:inline-block">'
            f'{html.escape(button_label)}</a></p><p style="color:#6c757d;font-size:13px">Or open: '
            f'<a href="{safe}">{safe}</a></p>')


# ---------- the link ----------

def _estimate(estimate_id: str) -> dict:
    estimate = _repo("estimates").get_by_id(estimate_id)
    if estimate is None:
        raise QuoteLinkError("Estimate not found.", 404)
    return estimate | {"id": estimate_id}


def _check_linkable(estimate: dict) -> None:
    if estimate.get("archived"):
        raise QuoteLinkError("This estimate is archived.")
    if estimate.get("convertedToInvoice"):
        raise QuoteLinkError("This estimate is already invoiced.")
    if _str(estimate.get("status")) not in LINKABLE:
        raise QuoteLinkError("Only a sent estimate that's waiting on the client can get a quote link.")


def link_state(link: Optional[dict], estimate: Optional[dict], now: Optional[datetime] = None) -> str:
    """active | approved | expired | outdated | closed | revoked | none"""
    now = now or _now()
    if link is None:
        return "none"
    status = _str(link.get("status"))
    if status == "approved":
        return "approved"
    if status == "revoked":
        return "revoked"
    if estimate is None or estimate.get("archived") or estimate.get("convertedToInvoice") \
            or _str(estimate.get("status")) not in LINKABLE:
        return "closed"
    expires = _as_datetime(link.get("expiresAt"))
    if expires and now >= expires:
        return "expired"
    if status == "outdated" or link.get("fingerprint") != fingerprint(estimate):
        return "outdated"
    return "active"


def _open_group(estimate: dict) -> list[dict]:
    """the estimates one link covers: this one, plus the others quoted with
    it (same `groupId`) that are still waiting on the client"""
    group_id = _str(estimate.get("groupId"))
    if not group_id:
        return [estimate]
    others = [e for e in _repo("estimates").list("groupId", group_id)
              if _str(e.get("id")) != estimate["id"] and e.get("clientId") == estimate.get("clientId")
              and _str(e.get("status")) in LINKABLE and not e.get("archived") and not e.get("convertedToInvoice")]
    rows = [estimate, *others]
    rows.sort(key=lambda e: _str(e.get("estimateNumber")))
    return rows[:MAX_GROUP]


def create_link(estimate_id: str) -> dict:
    """a fresh link; any older link for this estimate (and the others quoted
    with it) stops working"""
    estimate = _estimate(estimate_id)
    _check_linkable(estimate)
    token = secrets.token_urlsafe(16)
    now = _now()
    url = f"{settings.frontend_base_url.rstrip('/')}/q/{token}"
    for member in _open_group(estimate):
        _repo(LINKS).create_with_id(member["id"], {
            "estimateId": member["id"], "estimateNumber": _str(member.get("estimateNumber")),
            "clientId": _str(member.get("clientId")), "tokenHash": _hash(token), "url": url, "status": "active",
            "createdAt": now, "expiresAt": now + _ttl(), "fingerprint": fingerprint(member),
            "views": 0, "firstViewedAt": None, "lastViewedAt": None,
            "sentAt": None, "sentVia": None, "sentTo": None,
            "approvedAt": None, "changesRequestedAt": None, "scheduleReminderAt": None,
        })
    return link_out(_repo(LINKS).get_by_id(estimate_id), estimate)


def _link_covers_group(link: Optional[dict], group: list[dict]) -> bool:
    """every estimate still waiting is live on this same link"""
    if link is None:
        return False
    for member in group:
        own = _repo(LINKS).get_by_id(member["id"])
        if link_state(own, member) != "active" or own.get("tokenHash") != link.get("tokenHash"):
            return False
    return True


def link_out(link: Optional[dict], estimate: Optional[dict]) -> dict:
    state = link_state(link, estimate)
    if link is None:
        return {"state": state}
    return {
        "state": state, "url": _str(link.get("url")), "createdAt": _iso(link.get("createdAt")),
        "expiresAt": _iso(link.get("expiresAt")), "views": int(link.get("views") or 0),
        "lastViewedAt": _iso(link.get("lastViewedAt")), "sentAt": _iso(link.get("sentAt")),
        "sentVia": link.get("sentVia"), "approvedAt": _iso(link.get("approvedAt")),
    }


def owner_status(estimate_id: str) -> dict:
    """for the app's Send dialog: the link, how it can be sent, and the
    suggested wording"""
    estimate = _estimate(estimate_id)
    link = _repo(LINKS).get_by_id(estimate_id)
    contact = _contact(estimate)
    business = _business()["name"]
    picks = "Pick your options, see your total, and approve it here" \
        if templates.get_template(estimate.get("type")).public_groups(templates.details_of(estimate)) \
        else "You can review and approve it here"
    group = _open_group(estimate)
    numbers = [_str(e.get("estimateNumber")) for e in group]
    intro = f"here's your {_template_label(estimate)}quote from {business}"
    if len(group) > 1:
        picks = picks.replace("your total", "your totals").replace("it here", "them here")
        intro = f"here are your {_template_label(estimate)}quotes from {business} for {len(group)} properties"
    return {
        "link": link_out(link, estimate),
        "channels": channels(estimate, contact),
        "clientName": contact["name"],
        "numbers": numbers,
        "message": f"Hi {_first_name(contact['name'])}, {intro}. {picks}: {{link}}",
        "subject": f"Your quote{'s' if len(group) > 1 else ''} from {business} ({', '.join(numbers)})",
    }


def send_link(estimate_id: str, channel: str, message: str, subject: str = "", new_link: bool = False) -> dict:
    estimate = _estimate(estimate_id)
    _check_linkable(estimate)
    contact = _contact(estimate)
    options = channels(estimate, contact)
    if channel not in {"text", "email"}:
        raise QuoteLinkError("Send by text or email.")
    if not options[channel]["available"]:
        raise QuoteLinkError(options[channel]["reason"] or f"Can't send by {channel}.")
    link = _repo(LINKS).get_by_id(estimate_id)
    group = _open_group(estimate)
    if new_link or not _link_covers_group(link, group):
        create_link(estimate_id)
        link = _repo(LINKS).get_by_id(estimate_id)
    url = _str(link.get("url"))
    message = _str(message) or owner_status(estimate_id)["message"]
    if "{link}" not in message:
        message = message.rstrip() + " {link}"
    if len(message) > 1200:
        raise QuoteLinkError("That message is too long.")
    try:
        if channel == "text":
            via = _send_text(contact, estimate, message.replace("{link}", url), sent_by="owner")
        else:
            text = message.replace("{link}", url)
            html_body = _email_html(message.replace("{link}", "").strip().rstrip(":").rstrip() + ".",
                                    "View your quotes" if len(group) > 1 else "View your quote", url)
            subject = _str(subject) or owner_status(estimate_id)["subject"]
            _send_email(contact, estimate, subject, text, html_body, sent_by="owner")
            via = "email"
    except (quo_service.QuoError, RuntimeError) as exc:
        raise QuoteLinkError(f"Couldn't send: {exc}", 502) from exc
    now = _now()
    for member in group:
        _repo(LINKS).update(member["id"], {"sentAt": now, "sentVia": channel, "sentTo": options[channel]["to"],
                                           "sentWith": via})
    return {"sent": True, "channel": channel, "link": link_out(_repo(LINKS).get_by_id(estimate_id), estimate)}


def revoke(estimate_id: str) -> dict:
    link = _repo(LINKS).get_by_id(estimate_id)
    if link is not None:
        now = _now()
        for row in _repo(LINKS).list("tokenHash", _str(link.get("tokenHash"))):  # one URL, so all of it goes off
            if _str(row.get("status")) != "approved":
                _repo(LINKS).update(_str(row.get("estimateId")), {"status": "revoked", "revokedAt": now})
    return {"revoked": True}


# ---------- the client's page ----------

def _find_all(token: str) -> list[tuple[dict, Optional[dict]]]:
    """every (link, estimate) on this URL: one, or a group's, by number"""
    if not token or len(token) > 100:
        return []
    rows = []
    for link in _repo(LINKS).list("tokenHash", _hash(token)):
        estimate_id = _str(link.get("estimateId"))
        estimate = _repo("estimates").get_by_id(estimate_id)
        rows.append((link | {"id": estimate_id}, (estimate | {"id": estimate_id}) if estimate else None))
    rows.sort(key=lambda r: _str(r[0].get("estimateNumber")))
    return rows


def _policy(template) -> Optional[dict]:
    if not template.policy_document_id:
        return None
    doc = _repo("legal_documents").get_by_id(template.policy_document_id)
    if not doc or not _str(doc.get("content")):
        return None
    return {"id": template.policy_document_id, "title": _str(doc.get("title")) or "Policy",
            "content": _str(doc.get("content")), "updatedAt": _iso(doc.get("updatedAt"))}


def _line_out(s: dict) -> dict:
    out = {"name": _str(s.get("name")), "description": _str(s.get("description")), "price": s.get("price")}
    if s.get("quantity") is not None and s.get("unitPrice") is not None:
        out |= {"quantity": s.get("quantity"), "unit": _str(s.get("unit")), "unitPrice": s.get("unitPrice")}
    return out


def _lines_with_descriptions(estimate: dict) -> list[dict]:
    """billable lines (picked options + line items + discount), with each
    option's client-facing description; Upon Request picks included with no
    price, since the client still agreed to them"""
    template = templates.get_template(estimate.get("type"))
    details = templates.details_of(estimate)
    lines: list[dict] = []
    if details is not None:
        picks = template.public_picks(details)
        for group in template.public_groups(details):
            if group.get("interestOnly"):
                continue
            chosen = picks.get(group["key"])
            chosen = chosen if isinstance(chosen, list) else [chosen] if chosen else []
            for option in group["options"]:
                if option["key"] in chosen:
                    lines.append({"name": option["name"], "description": option["description"],
                                  "price": option["price"], "group": group["title"]})
    one_time = template.key == "mowing"
    lines += [s | ({"oneTime": True} if one_time else {})
              for s in grouped_lines(estimate.get("services") or [], _line_out)]
    return lines


def _summary(estimate: dict) -> dict:
    template = templates.get_template(estimate.get("type"))
    details = templates.details_of(estimate)
    services = [s for s in (estimate.get("services") or []) if isinstance(s, dict)]
    subtotal = template.subtotal(services, details)
    discount = estimate.get("discount") or None
    amount = templates.discount_amount(discount, subtotal)
    lines = _lines_with_descriptions(estimate)
    picks = template.public_picks(details) if details is not None else {}
    info = _public_info(template, details)
    interested = []
    if details is not None:
        for group in template.public_groups(details):
            if group.get("interestOnly"):
                chosen = picks.get(group["key"]) or []
                interested += [o["name"] for o in group["options"] if o["key"] in chosen]
    return {
        "lines": lines, "subtotal": round(subtotal, 2), "discountAmount": amount,
        "discountLabel": templates.discount_label(discount) if discount else "",
        "total": templates.estimate_total(estimate), "uponRequest": any(l.get("price") is None for l in lines),
        "totalNote": "Billed 50% after each visit." if picks.get("package") == "both" else info.get("totalNote", ""),
        "totalLabel": info.get("totalLabel", ""), "interested": interested,
        "oneTimeTotal": round(sum(float(l.get("price") or 0) for l in lines if l.get("oneTime")), 2),
    }


def _deposit_text(estimate: dict, total: float) -> str:
    pct = estimate.get("depositPercent")
    if not pct:
        return ""
    return f"A {pct:g}% deposit (${total * float(pct) / 100:,.2f}) is due to begin work."


def public_view(token: str, preview: bool = False) -> dict:
    rows = _find_all(token)
    base = {"business": _business() | {"logo": _logo()}, "preview": bool(preview)}
    if not rows:
        return base | {"state": "invalid", "message": _STATE_MESSAGES["invalid"]}
    if len(rows) == 1:
        view = _quote_view(*rows[0])
        if view["state"] == "active" and not preview:
            _record_views(rows)
        return base | view

    quotes = [_quote_view(link, estimate) | {"id": link["id"], "property": _property_label(estimate)}
              for link, estimate in rows]
    states = {q["state"] for q in quotes}
    main = next((q for state in ("active", "approved") for q in quotes if q["state"] == state), quotes[0])
    if "client" not in main:  # nothing left to show: expired, turned off, all changed
        return base | {"state": main["state"], "message": main["message"]}
    if "active" in states and not preview:
        _record_views([r for r, q in zip(rows, quotes) if q["state"] == "active"])
    policies = {q["policy"]["id"]: q["policy"] for q in quotes if q.get("policy")}
    for q in quotes:
        if q.get("policy"):
            q["policy"] = {"id": q["policy"]["id"], "title": q["policy"]["title"]}
    return base | {"state": main["state"], "group": True, "quotes": quotes, "client": main["client"] | {"address": ""},
                   "date": main["date"], "expiresAt": main["expiresAt"], "policies": list(policies.values())}


def _property_label(estimate: Optional[dict]) -> str:
    if not estimate:
        return ""
    return _str(estimate.get("propertyAddress")) or _contact(estimate)["address"] \
        or _str(estimate.get("estimateNumber"))


def _quote_view(link: dict, estimate: Optional[dict]) -> dict:
    """one estimate, as the client's page shows it"""
    state = link_state(link, estimate)
    if state in {"revoked", "none"}:
        state = "invalid"
    base = {"state": state}
    if state == "invalid":
        return base | {"message": _STATE_MESSAGES["invalid"]}
    if state == "closed" and _str((estimate or {}).get("status")) == "approved":
        return base | {"state": "closed", "message": "This quote has already been approved."}
    if state in {"expired", "outdated", "closed"}:
        return base | {"message": _STATE_MESSAGES[state], "number": _str((estimate or {}).get("estimateNumber"))}

    contact = _contact(estimate)
    template = templates.get_template(estimate.get("type"))
    details = templates.details_of(estimate)
    view = base | {
        "number": _str(estimate.get("estimateNumber")),
        "revision": int(estimate.get("revisionNumber") or 1),
        "date": _iso(estimate.get("sentAt") or estimate.get("createdAt")),
        "template": template.key, "templateName": template.name,
        "client": {"name": contact["name"], "firstName": _first_name(contact["name"]),
                   # where the work is; with several, each group of lines says
                   "address": "" if templates.has_several_properties(estimate.get("services") or [])
                   else _str(estimate.get("propertyAddress")) or contact["address"]},
        "notes": _str(estimate.get("notes")), "terms": _str(estimate.get("terms")),
        "depositPercent": estimate.get("depositPercent"), "expiresAt": _iso(link.get("expiresAt")),
        # prices are cash prices; the page shows the regular price under each
        "cashDiscount": {"percent": float(estimate["cashDiscountPercent"]),
                         "label": templates.cash_discount_label(estimate["cashDiscountPercent"])}
        if templates.cash_discount_on(estimate.get("cashDiscountPercent")) else None,
    }
    if state == "approved":
        approval = _repo(APPROVALS).get_by_id(_str(estimate.get("id"))) or {}
        summary = _summary(estimate)
        return view | {"approval": {"name": _str(approval.get("signerName") or approval.get("typedName")), "at": _iso(approval.get("approvedAt")),
                                    "lines": summary["lines"], "total": summary["total"],
                                    "subtotal": summary["subtotal"], "discountAmount": summary["discountAmount"],
                                    "discountLabel": summary["discountLabel"], "totalNote": summary["totalNote"],
                                    "totalLabel": summary["totalLabel"], "interested": summary["interested"],
                                    "oneTimeTotal": summary["oneTimeTotal"],
                                    "depositText": _deposit_text(estimate, summary["total"])}}

    discount = estimate.get("discount") or None
    view |= {
        "groups": template.public_groups(details),
        "picks": template.public_picks(details) if details is not None else {},
        "lines": grouped_lines(estimate.get("services") or [], _line_out),
        "linesTitle": "Additional work" if template.key in templates.CLEANUPS else "Services",
        **_public_info(template, details),  # mowing overrides linesTitle
        "discount": {"type": discount.get("type"), "value": discount.get("value"),
                     "label": templates.discount_label(discount)} if discount else None,
        "policy": _policy(template),
        "changeRequest": {"message": _str(estimate.get("changeRequestMessage")),
                          "at": _iso(estimate.get("changeRequestedAt"))}
        if _str(estimate.get("status")) == "changes_requested" else None,
    }
    return view


def _record_views(rows: list[tuple[dict, dict]]) -> None:
    try:
        now = _now()
        new = [link for link, _ in rows if not link.get("firstViewedAt")]
        for link, _ in rows:
            _repo(LINKS).update(link["id"], {"views": int(link.get("views") or 0) + 1, "lastViewedAt": now,
                                             **({} if link.get("firstViewedAt") else {"firstViewedAt": now})})
        if new:
            numbers = ", ".join(_str(link.get("estimateNumber")) for link in new)
            _notify(NOTIFY_VIEWED, f"{_contact(rows[0][1])['name']} opened their quote{'s' if len(new) > 1 else ''}",
                    f"{numbers} {'were' if len(new) > 1 else 'was'} opened for the first time.", new[0]["id"])
    except Exception:
        logger.exception("couldn't record a quote view")


def _signature(png_b64: Optional[str]) -> Optional[str]:
    if not png_b64:
        return None
    raw = png_b64.split(",", 1)[-1].strip()
    try:
        data = base64.b64decode(raw, validate=True)
    except (binascii.Error, ValueError):
        raise QuoteLinkError("The signature didn't come through. Try signing again.")
    if len(data) > MAX_SIGNATURE_BYTES:
        raise QuoteLinkError("The signature is too large. Try signing again.")

    try:
        with Image.open(io.BytesIO(data)) as img:
            if img.format != "PNG" or img.width > 3000 or img.height > 2000:
                raise QuoteLinkError("The signature didn't come through. Try signing again.")
            img.verify()
    except QuoteLinkError:
        raise
    except Exception:
        raise QuoteLinkError("The signature didn't come through. Try signing again.")
    return base64.b64encode(data).decode()


def _require_active(rows: list[tuple[dict, Optional[dict]]]) -> None:
    """every one of these can still be answered"""
    if not rows:
        raise QuoteLinkError(_STATE_MESSAGES["invalid"], 410)
    for link, estimate in rows:
        state = link_state(link, estimate)
        if state == "approved":
            raise QuoteLinkError("This quote is already approved.", 409)
        if state != "active":
            raise QuoteLinkError(_STATE_MESSAGES.get(state, _STATE_MESSAGES["invalid"]), 410)


def _commit_approvals(items: list[dict]) -> bool:
    """writes the approvals ({link, changes, approval} each) only if every
    link is still active and every estimate still matches what the client
    saw: all of them or none (one transaction in production)"""
    links, estimates, approvals = _repo(LINKS), _repo("estimates"), _repo(APPROVALS)

    def still_valid(item: dict, cur_link: Optional[dict], cur_est: Optional[dict]) -> bool:
        link = item["link"]
        return bool(cur_link and cur_est and cur_link.get("tokenHash") == link.get("tokenHash")
                    and _str(cur_link.get("status")) == "active"
                    and _str(cur_est.get("status")) in LINKABLE
                    and fingerprint(cur_est) == link.get("fingerprint"))

    def link_changes(item: dict) -> dict:
        return {"status": "approved", "approvedAt": item["approval"]["approvedAt"]}

    if links.db is None:
        if not all(still_valid(i, links.get_by_id(i["link"]["id"]), estimates.get_by_id(i["link"]["id"]))
                   for i in items):
            return False
        for i in items:
            estimates.update(i["link"]["id"], i["changes"])
            approvals.create_with_id(i["link"]["id"], i["approval"])
            links.update(i["link"]["id"], link_changes(i))
        return True

    from google.cloud import firestore

    db = links.db

    @firestore.transactional
    def run(tx) -> bool:
        # every read has to come before the first write
        for i in items:
            cur_link = db.collection(LINKS).document(i["link"]["id"]).get(transaction=tx)
            cur_est = db.collection("estimates").document(i["link"]["id"]).get(transaction=tx)
            if not still_valid(i, cur_link.to_dict() if cur_link.exists else None,
                               cur_est.to_dict() if cur_est.exists else None):
                return False
        for i in items:
            doc_id = i["link"]["id"]
            tx.set(db.collection("estimates").document(doc_id), i["changes"], merge=True)
            tx.set(db.collection(APPROVALS).document(doc_id), i["approval"] | {"id": doc_id})
            tx.update(db.collection(LINKS).document(doc_id), link_changes(i))
        return True

    return run(db.transaction())


SIGN_METHODS = {"typed", "drawn"}


def approve(token: str, *, typed_name: str, signature_png: Optional[str], agreed_to_policy: bool,
            picks: Any = None, shown_total: Optional[float] = None, quotes: Optional[list[dict]] = None,
            ip: str = "", user_agent: str = "", sign_method: str = "typed") -> dict:
    """the client signs one way: types their name (the page also sends that
    name drawn in a handwriting font, as the signature image) or draws a
    signature (their name is then the client's name on the quote).
    [quotes]: on a link covering several properties, the ones they're
    approving, each {id, picks, shown_total}, all under the one signature"""
    rows = _find_all(token)
    if len(rows) > 1:
        wanted = {_str(q.get("id")): q for q in quotes or []}
        if not wanted:
            raise QuoteLinkError("Pick at least one property to approve.")
        rows = [r for r in rows if r[0]["id"] in wanted]
        if len(rows) != len(wanted):
            raise QuoteLinkError("These quotes just changed. Reload the page to see the latest.", 409)
        answers = [wanted[link["id"]] for link, _ in rows]
    else:
        answers = [{"picks": picks, "shown_total": shown_total}]
    _require_active(rows)

    method = sign_method if sign_method in SIGN_METHODS else "typed"
    name = " ".join(_str(typed_name).split())
    if method == "typed" and (len(name) < 2 or len(name) > 100):
        raise QuoteLinkError("Type your full name to sign.")
    if method == "drawn":
        if not signature_png:
            raise QuoteLinkError("Draw your signature to sign.")
        if not (2 <= len(name) <= 100):
            name = _contact(rows[0][1])["name"]
    signature = _signature(signature_png)

    now = _now()
    items = []
    for (link, estimate), answer in zip(rows, answers):
        where = f"{_property_label(estimate)}: " if len(rows) > 1 else ""
        template = templates.get_template(estimate.get("type"))
        details = templates.details_of(estimate)
        policy = _policy(template)
        if policy and not agreed_to_policy:
            raise QuoteLinkError(f"Please confirm you've read the {policy['title']}.")
        try:
            selection = template.selection_from_public(answer.get("picks"), details) \
                if template.public_groups(details) else None
        except templates.TemplateError as exc:
            raise QuoteLinkError(f"{where}{exc}") from exc
        field = templates.details_field(template.key)
        new_details = template.with_selection(details, selection) if field else None
        priced = estimate | ({field: new_details} if field else {})
        total = templates.estimate_total(priced)
        shown = answer.get("shown_total")
        if shown is not None and abs(float(shown) - total) > 0.005:
            raise QuoteLinkError("The prices on this quote just changed. Reload the page to see the latest.", 409)
        summary = _summary(priced)
        agreed = bool(policy and agreed_to_policy)
        items.append({
            "link": link, "estimate": priced, "summary": summary, "total": total,
            "changes": {
                "status": "approved", "total": total, "updatedAt": now,
                "clientApproval": {"method": "link", "name": name, "at": now, "signed": True, "signMethod": method,
                                   "agreedToPolicy": agreed},
                **({field: new_details} if field else {}),
            },
            "approval": {
                "estimateId": link["id"], "estimateNumber": _str(estimate.get("estimateNumber")),
                "clientId": _str(estimate.get("clientId")), "signerName": name, "signMethod": method,
                "typedName": name if method == "typed" else "", "signaturePng": signature,
                "agreedToPolicy": agreed,
                "policyId": policy["id"] if policy else None, "policyTitle": policy["title"] if policy else None,
                "policyUpdatedAt": policy["updatedAt"] if policy else None, "picks": selection,
                "lines": summary["lines"], "total": total, "fingerprint": link.get("fingerprint"),
                "approvedAt": now, "ip": _clip(ip, 64), "userAgent": _clip(user_agent, 400),
                "linkCreatedAt": link.get("createdAt"),
                # signed together with these, on one page with one signature
                "approvedWith": [r[0]["id"] for r in rows if r[0]["id"] != link["id"]],
            },
        })
    if not _commit_approvals(items):
        raise QuoteLinkError("This quote changed while you were looking at it. Reload the page.", 409)

    contact = _contact(rows[0][1])
    for i in items:  # one each: tapping it schedules that estimate
        summary, number = i["summary"], _str(i["estimate"].get("estimateNumber"))
        extra = " (plus items priced on request)" if summary["uponRequest"] else ""
        per = f" {summary['totalLabel'].lower()}" if summary["totalLabel"] else ""
        interest = f" Interested in: {', '.join(summary['interested'])}." if summary["interested"] else ""
        place = f"{_property_label(i['estimate'])}: a" if len(items) > 1 else "A"
        _notify(NOTIFY_APPROVED, f"{contact['name']} approved {number} - schedule it",
                f"{place}pproved online at ${i['total']:,.2f}{per}{extra}, signed by {name}.{interest} "
                "Tap to schedule the work.", i["link"]["id"])
    _confirm(items, contact)
    return {"approved": True, "total": round(sum(i["total"] for i in items), 2)}


def _confirm(items: list[dict], contact: dict) -> None:
    """the client's copy, on the channel the link went out on: one message,
    however many properties they approved"""
    link, estimate = items[0]["link"], items[0]["estimate"] | items[0]["changes"]
    business = _business()["name"]
    numbers = ", ".join(_str(i["estimate"].get("estimateNumber")) for i in items)
    several = len(items) > 1
    first = _first_name(contact["name"])
    channel = _str(link.get("sentVia")) or channels(estimate, contact)["default"] or ""
    try:
        if channel == "email" and contact["email"] and settings.resend_api_key:
            text = (f"Hi {first},\n\nThanks for approving your quote{'s' if several else ''} ({numbers}). Your signed "
                    f"copy is attached. "
                    f"We'll be in touch to get you on the schedule.\n\n{business}")
            _send_email(contact, estimate,
                        f"Approved: your quote{'s' if several else ''} from {business} ({numbers})", text,
                        _email_html(text, "", ""),
                        attachments=[{
                            "filename": _signed_name([i["estimate"] for i in items]),
                            "content": base64.b64encode(build_pdf(
                                [(i["estimate"] | i["changes"], i["approval"], i["link"])
                                 for i in items])).decode()}])
        elif channel == "text" and contact["phone"] and channels(estimate, contact)["text"]["available"]:
            _send_text(contact, estimate,
                       f"Thanks {first}! Your quote{'s' if several else ''} {numbers} {'are' if several else 'is'} "
                       f"approved. We'll be in touch to get you on the schedule. "
                       f"Your signed copy: {_str(link.get('url'))}")
    except Exception:
        logger.exception("couldn't send the approval confirmation")
        _notify(NOTIFY_APPROVED, f"Couldn't send {contact['name']} their signed copy",
                f"{numbers} {'are' if several else 'is'} approved, but the confirmation didn't go out. Download the "
                "signed copy from the estimate and send it yourself.", link["id"])


def request_changes(token: str, message: str, name: str = "", quote_id: str = "") -> dict:
    """[quote_id]: on a link covering several properties, the one it's about;
    empty = every one still open"""
    rows = _find_all(token)
    if len(rows) > 1:
        rows = [r for r in rows if r[0]["id"] == quote_id] if quote_id \
            else [r for r in rows if link_state(*r) == "active"] or rows[:1]
    _require_active(rows)
    message = _str(message)
    if len(message) < 3:
        raise QuoteLinkError("Tell us what you'd like changed.")
    if len(message) > 2000:
        raise QuoteLinkError("That message is too long.")
    now = _now()
    for link, _ in rows:
        _repo("estimates").update(link["id"], {"status": "changes_requested", "changeRequestMessage": message,
                                               "changeRequestedAt": now, "updatedAt": now})
        _repo(LINKS).update(link["id"], {"changesRequestedAt": now})
    contact = _contact(rows[0][1])
    who = " ".join(_str(name).split())[:100] or contact["name"]
    numbers = ", ".join(_str(estimate.get("estimateNumber")) for _, estimate in rows)
    _notify(NOTIFY_CHANGES, f"{who} asked for changes on {numbers}", _clip(message, 600), rows[0][0]["id"])
    return {"sent": True}


# ---------- signed copy ----------

def _pdf_date(value: Any) -> str:
    dt = _local(_as_datetime(value))
    return f"{dt:%b} {dt.day}, {dt.year}" if dt else ""


def _regular_text(cash: Any, pct: Any, suffix: str = "") -> Optional[str]:
    """'Regular $41.45' under a cash price (None without a cash discount)"""
    if cash is None or not templates.cash_discount_on(pct) or float(cash) == 0:
        return None
    reg = templates.regular_price(float(cash), pct)
    return f"Regular {'-' if reg < 0 else ''}{quote_pdf.money(abs(reg))}{suffix}"


def _cash_breakdown(total: float, pct: Any, label: str = "Regular total") -> list[list[str]]:
    if not templates.cash_discount_on(pct):
        return []
    return [[label, quote_pdf.money(templates.regular_price(total, pct))],
            [templates.cash_discount_label(pct), f"-{quote_pdf.money(templates.cash_discount_amount(total, pct))}"]]


def _with_reg(row: dict, cash: Any, pct: Any, suffix: str = "") -> dict:
    reg = _regular_text(cash, pct, suffix)
    return row | ({"regular": reg} if reg else {})


def _item_rows(services: list, pct: Any = None) -> list[dict]:
    """PdfLayoutHelpers.buildItemsTable rows, as EstimatePdfService builds them"""
    rows = []
    for item in services:
        if not isinstance(item, dict):
            continue
        lines = [_str(item.get("name"))]
        if _str(item.get("description")):
            lines.append(_str(item.get("description")))
        unit_price, quantity = item.get("unitPrice"), item.get("quantity")
        if unit_price is not None and quantity is not None:
            lines.append(f"{float(quantity)} {_str(item.get('unit')) or 'unit'} x {quote_pdf.money(float(unit_price))}")
        rows.append(_with_reg({"text": "\n".join(lines), "amount": quote_pdf.money(float(item.get("price") or 0))},
                              float(item.get("price") or 0), pct))
    return rows


def _fall_cleanup_pdf(estimate: dict, details: dict, total: float) -> dict:
    """EstimateFallCleanupPdf.body's content (fall or spring cleanup)"""
    c = templates.CLEANUPS[estimate.get("type")]
    pct = estimate.get("cashDiscountPercent")
    selection = details.get("selection") or {}
    picked_extras = set(selection.get("extras") or [])

    def price(value: Any, zero_included: bool = False) -> str:
        if value is None:
            return "Upon Request"
        if zero_included and float(value) == 0:
            return "Included"
        return quote_pdf.money(float(value))

    def card(title: str, catalog: dict, prices_key: str, picked: Any, zero_included: bool = False) -> dict:
        prices = details.get(prices_key) or {}
        return {"title": title, "hint": "Choose one", "options": [
            _with_reg({"name": c.names[k], "description": c.descriptions[k],
                       "price": price(prices.get(k), zero_included), "selected": k == picked}, prices.get(k), pct)
            for k in catalog]}

    extra_prices = details.get("extraPrices") or {}
    breakdown, upon_request = [], False
    for category, catalog, prices_key, keys in (
            ("Package", c.packages, "packagePrices", [selection.get("package")]),
            ("Disposal", c.disposals, "disposalPrices", [selection.get("disposal")]),
            ("Extra", c.extras, "extraPrices",
             [k for k in c.extras if k in picked_extras])):
        for key in keys:
            if key not in catalog:
                continue
            value = (details.get(prices_key) or {}).get(key)
            if value is None and category == "Extra":  # only an interest, never in the total
                breakdown.append([f"{category}: {c.names[key]}", "Interested (quote later)"])
                continue
            upon_request = upon_request or value is None
            breakdown.append([f"{category}: {c.names[key]}",
                              price(value, category == "Disposal")])
    services = [x for x in (estimate.get("services") or []) if isinstance(x, dict)]
    if services:
        breakdown.append(["Additional work", quote_pdf.money(sum(float(x.get("price") or 0) for x in services))])
    summary = _summary(estimate)
    if summary["discountAmount"]:
        breakdown.append([summary["discountLabel"], f"-{quote_pdf.money(summary['discountAmount'])}"])
    two_visit = c.two_visit_key is not None and selection.get("package") == c.two_visit_key
    return {
        "cards": [card("Cleanup Package", c.packages, "packagePrices", selection.get("package")),
                  card(c.disposal_heading, c.disposals, "disposalPrices",
                       selection.get("disposal"), zero_included=True)],
        "extras": [_with_reg({"name": c.names[k], "description": c.descriptions[k],
                    "price": "Interested" if extra_prices.get(k) is None and k in picked_extras
                    else price(extra_prices.get(k)), "checked": k in picked_extras},
                             extra_prices.get(k), pct)
                   for k in c.extras],
        "breakdown": breakdown + _cash_breakdown(total, pct),
        "totalText": f"Total: {quote_pdf.money(total)}" + (" + items upon request" if upon_request else ""),
        "visitText": f"Billed 50% after each visit ({quote_pdf.money(total / 2)} per visit)"
        if two_visit and not upon_request else "",
    }


def _mowing_pdf(estimate: dict, details: dict, total: float) -> dict:
    """EstimateMowingPdf.body's content (estimate_mowing_pdf.dart)"""
    selection = details.get("selection") or {}
    freq_prices = details.get("frequencyPrices") or {}
    add_prices = details.get("addOnPrices") or {}
    seasonal_prices = details.get("seasonalPrices") or {}
    add_ons, interested = set(selection.get("addOns") or []), set(selection.get("interested") or [])
    pct = estimate.get("cashDiscountPercent")

    def price(value: Any, missing: str) -> str:
        return missing if value is None else quote_pdf.money(float(value))

    breakdown, upon_request = [], False
    freq = selection.get("frequency")
    if freq in templates.MOWING_FREQUENCIES:
        breakdown.append([f"Mowing: {templates.MOWING_NAMES[freq]}", price(freq_prices.get(freq), "Upon Request")])
    for key in templates.MOWING_ADD_ONS:
        if key in add_ons:
            upon_request = upon_request or add_prices.get(key) is None
            breakdown.append([f"Add-on: {templates.MOWING_NAMES[key]}", price(add_prices.get(key), "Upon Request")])
    season = templates.mowing_season_text(details)
    one_time = round(sum(float(s.get("price") or 0) for s in (estimate.get("services") or [])
                         if isinstance(s, dict)), 2)
    return {
        "itemsTitle": "One-Time Work", "itemsHint": "Billed once, with your first mow",
        "cards": [{"title": "Mowing Frequency", "hint": "Choose one", "options": [
            _with_reg({"name": templates.MOWING_NAMES[k], "description": templates.MOWING_DESCRIPTIONS[k],
                       "price": price(freq_prices.get(k), "Not offered")
                       + (" / mow" if freq_prices.get(k) is not None else ""),
                       "selected": k == freq}, freq_prices.get(k), pct, " / mow")
            for k in templates.MOWING_FREQUENCIES]}],
        "tables": [
            {"title": "Add to Every Mow", "hint": "Add any", "header": "Add-on (per mow)", "rows": [
                _with_reg({"name": templates.MOWING_NAMES[k], "description": templates.MOWING_DESCRIPTIONS[k],
                           "price": price(add_prices.get(k), "Upon Request"), "checked": k in add_ons},
                          add_prices.get(k), pct)
                for k in templates.MOWING_ADD_ONS]},
            {"title": "Seasonal Services", "hint": "Interested? Quoted separately", "header": "Service", "rows": [
                {"name": templates.MOWING_NAMES[k], "description": templates.MOWING_DESCRIPTIONS[k],
                 "price": (f"From {quote_pdf.money(float(seasonal_prices[k]))}"
                           if seasonal_prices.get(k) is not None else "Quote later"),
                 "checked": k in interested}
                for k in templates.MOWING_SEASONAL]},
        ],
        "breakdown": breakdown + _cash_breakdown(total, pct, "Regular price per mow"),
        "totalText": f"Per mow: {quote_pdf.money(total)}" + (" + items upon request" if upon_request else ""),
        "visitText": (f"Season: {season}. " if season else "") + "Last mow of the season free."
                     + (f" One-time work: {quote_pdf.money(one_time)}, billed with your first mow."
                        if estimate.get("services") else ""),
    }


def approval_pdf_fields(approval: dict, estimate: dict, link: Optional[dict] = None) -> dict:
    """the Client Approval section; the app's estimate_pdf_service.dart builds the same lines"""
    at = _local(_as_datetime(approval.get("approvedAt")))
    method = _str(approval.get("signMethod")) or ("drawn" if not approval.get("typedName") else "typed")
    via = _str((link or {}).get("sentVia"))
    business = _business()["name"]
    record = (f"Approved electronically on {business}'s online quote page"
              + (f", from a link sent by {via}" if via in {"text", "email"} else "") + ".")
    if approval.get("ip"):
        record += f" IP address {approval['ip']}."
    record += " This section is the record of that approval."
    policy = _str(approval.get("policyTitle"))
    return {
        "name": _str(approval.get("signerName") or approval.get("typedName")),
        "date": f"{at:%B} {at.day}, {at.year}" if at else "",
        "time": (f"{at:%I:%M %p}".lstrip("0") + f" {at:%Z}") if at else "",
        "methodText": "Typed their name" if method == "typed" else "Drew their signature",
        "policyText": f"{policy} (attached)" if policy and approval.get("agreedToPolicy") else "",
        "recordText": record,
        "signaturePng": approval.get("signaturePng"),
    }


def _summary_row(estimate: dict, total: float) -> dict:
    """a property's row on the first page of a combined copy; mirrors
    EstimatePdfService.summaryRow in the app"""
    details = templates.details_of(estimate) or {}
    selection = details.get("selection") or {}
    template = templates.get_template(estimate.get("type"))
    picked, suffix = "", ""
    if template.key == "mowing":
        suffix = " / mow"
        picked = f"{templates.MOWING_NAMES[selection['frequency']]} mowing" \
            if selection.get("frequency") in templates.MOWING_FREQUENCIES else ""
        services = estimate.get("services") or []
        if services:
            one_time = f"one-time work {quote_pdf.money(templates.services_sum(services))}, with the first mow"
            picked = ", ".join(x for x in [picked, one_time] if x)
    elif template.key in templates.CLEANUPS:
        picked = next((f"{option['name']} package" for group in template.public_groups(details)
                       if group["key"] == "package" for option in group["options"]
                       if option["key"] == selection.get("package")), "")
    row = {"text": _property_label(estimate) + "\n"
           + " - ".join(x for x in [_str(estimate.get("estimateNumber")), picked, "Approved"] if x),
           "amount": quote_pdf.money(total) + suffix}
    pct = estimate.get("cashDiscountPercent")
    if templates.cash_discount_on(pct):
        row["regular"] = f"Regular {quote_pdf.money(templates.regular_price(total, pct))}"
    return row


def build_pdf(items: list[tuple[dict, dict, Optional[dict]]]) -> bytes:
    """the signed copy of each (estimate, approval, link), all in one PDF.
    Several (one per property) get a first page listing them."""
    docs = [_pdf_doc(*item) for item in items]
    if len(docs) == 1:
        return quote_pdf.build(docs)
    first = items[0][0]
    contact = _contact(first)
    percents = {e.get("cashDiscountPercent") for e, _, _ in items}
    pct = percents.pop() if len(percents) == 1 else None
    totals = [d["total"] for d in docs]
    mowing = docs[0]["kind"] == "mowing"
    return quote_pdf.build(docs, {
        "title": docs[0]["title"] + "S", "count": len(docs), "issued": docs[0]["issued"],
        # no property here: the rows name them
        "billTo": bill_to_lines(contact["client"], contact["address"], {"propertyId": "several"})
        if contact["client"] else [contact["name"]],
        "label": "Per mow, all properties" if mowing else "Total", "total": round(sum(totals), 2),
        "regular": round(sum(templates.regular_price(t, pct) for t in totals), 2)
        if templates.cash_discount_on(pct) else None,
        "rows": [_summary_row(e, d["total"]) for (e, _, _), d in zip(items, docs)],
    })


def _pdf_doc(estimate: dict, approval: dict, link: Optional[dict] = None) -> dict:
    """the normal estimate PDF (as the app's Download PDF makes it) with the
    Client Approval section added, as quote_pdf.build takes it"""
    owner = _owner()
    contact = _contact(estimate)
    client = contact["client"] or {}
    template = templates.get_template(estimate.get("type"))
    details = templates.details_of(estimate)
    fall_cleanup = template.key in templates.CLEANUPS and details is not None
    mowing = template.key == "mowing" and details is not None
    summary = _summary(estimate)
    total = float(approval.get("total", summary["total"]))

    if client:
        bill_to = bill_to_lines(client, contact["address"], estimate, template=fall_cleanup or mowing)
    else:
        bill_to = [contact["name"]] + ([contact["address"]] if contact["address"] else [])

    created = _as_datetime(estimate.get("createdAt"))
    policy = None
    if approval.get("policyId"):
        doc = _repo("legal_documents").get_by_id(approval["policyId"]) or {}
        policy = {"title": approval.get("policyTitle") or _str(doc.get("title")), "content": _str(doc.get("content"))}
    deposit = estimate.get("depositPercent")
    status = _str(estimate.get("status")) or "pending"
    return {
        "business": _business(), "logoBase64": _str(owner.get("logo_base64")),
        "kind": "fall_cleanup" if fall_cleanup else "mowing" if mowing else "standard",
        "title": f"{template.name.upper()} ESTIMATE" if fall_cleanup else "MOWING ESTIMATE" if mowing else "ESTIMATE",
        "stamp": "APPROVED" if status == "approved" else None,
        "number": _str(estimate.get("estimateNumber")),
        "issued": _pdf_date(created), "validUntil": _pdf_date(created + timedelta(days=30)) if created else "",
        "status": status[:1].upper() + status[1:],
        "billTo": bill_to,
        "items": _item_rows(estimate.get("services") or [], estimate.get("cashDiscountPercent")),
        "itemGroups": [{"label": g["address"], "subtotal": templates.services_sum(g["lines"]) if g["id"] else None,
                        "items": _item_rows(g["lines"], estimate.get("cashDiscountPercent"))}
                       for g in templates.property_groups(estimate.get("services") or [])]
        if templates.has_several_properties(estimate.get("services") or []) else None,
        "cashDiscount": {"regular": templates.regular_price(total, estimate["cashDiscountPercent"]),
                         "label": templates.cash_discount_label(estimate["cashDiscountPercent"]),
                         "amount": templates.cash_discount_amount(total, estimate["cashDiscountPercent"])}
        if templates.cash_discount_on(estimate.get("cashDiscountPercent")) and not fall_cleanup and not mowing
        else None,
        "subtotal": summary["subtotal"], "discountLabel": summary["discountLabel"],
        "discountAmount": summary["discountAmount"], "total": total,
        "depositText": (f"Deposit due to begin work ({float(deposit):.0f}%): {quote_pdf.money(total * float(deposit) / 100)}"
                        if deposit else ""),
        "fallCleanup": _fall_cleanup_pdf(estimate, details, total) if fall_cleanup
        else _mowing_pdf(estimate, details, total) if mowing else None,
        "notes": _str(estimate.get("notes")), "terms": _str(estimate.get("terms")),
        "approval": approval_pdf_fields(approval, estimate, link),
        "policy": policy,
    }


def signed_pdf_for_token(token: str, quote_id: str = "") -> tuple[bytes, str]:
    """everything approved on this link in one PDF, or just [quote_id]'s"""
    items = []
    for link, estimate in _find_all(token):
        if estimate and link_state(link, estimate) == "approved" and quote_id in {"", link["id"]}:
            approval = _repo(APPROVALS).get_by_id(link["id"])
            if approval:
                items.append((estimate, approval, link))
    if not items:
        raise QuoteLinkError("There's no signed copy for this link.", 404)
    return build_pdf(items), _signed_name([e for e, _, _ in items])


def _signed_name(estimates: list[dict]) -> str:
    numbers = [_str(e.get("estimateNumber")) or "quote" for e in estimates]
    return (numbers[0] if len(numbers) == 1 else f"{numbers[0]}-to-{numbers[-1]}") + "-approved.pdf"


def signed_pdf_for_owner(estimate_id: str) -> tuple[bytes, str]:
    estimate = _estimate(estimate_id)
    approval = _repo(APPROVALS).get_by_id(_str(estimate.get("id")))
    if not approval:
        raise QuoteLinkError("This estimate wasn't approved online.", 404)
    return build_pdf([(estimate, approval, _repo(LINKS).get_by_id(_str(estimate.get("id"))))]), \
        _signed_name([estimate])


# ---------- nudge to schedule ----------

def remind_unscheduled(now: Optional[datetime] = None) -> int:
    """once, the day after an online approval that still isn't scheduled"""
    now = now or _now()
    sent = 0
    # runs every 5 minutes: read only approved links still waiting on a
    # reminder (scheduleReminderAt is written as null when a link is made)
    repo = _repo(LINKS)
    if repo.db is None:
        due = [r for r in repo.list("status", "approved") if not r.get("scheduleReminderAt")]
    else:
        from google.cloud.firestore_v1.base_query import FieldFilter
        due = [d.to_dict() | {"id": d.id} for d in repo.db.collection(LINKS)
               .where(filter=FieldFilter("status", "==", "approved"))
               .where(filter=FieldFilter("scheduleReminderAt", "==", None)).stream()]
    for link in due:
        if link.get("scheduleReminderAt"):
            continue
        approved_at = _as_datetime(link.get("approvedAt"))
        if not approved_at or now - approved_at < SCHEDULE_REMINDER_AFTER:
            continue
        estimate_id = _str(link.get("estimateId"))
        estimate = _repo("estimates").get_by_id(estimate_id) or {}
        _repo(LINKS).update(estimate_id, {"scheduleReminderAt": now})
        if estimate.get("isScheduled") or estimate.get("archived") or _str(estimate.get("status")) != "approved":
            continue
        contact = _contact(estimate | {"id": estimate_id})
        _notify(NOTIFY_SCHEDULE, f"{_str(estimate.get('estimateNumber'))} isn't scheduled yet",
                f"{contact['name']} approved it online {approved_at.astimezone(BUSINESS_TZ):%A}. "
                f"Tap to schedule the work.", estimate_id)
        sent += 1
    return sent
