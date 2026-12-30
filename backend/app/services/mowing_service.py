"""Mowing contracts after approval: the schedule message, per-mow billing,
the "on the way" text, and seasonal-interest reminders.

A mowing estimate (estimate_templates.MowingTemplate) is a full-season
contract priced per mow. The owner schedules it as a repeating series
(scheduled_work docs sharing a recurringGroupId, one per mow). From then:

  - Schedule message: when the owner sets the start date, the client gets
    their schedule on the channel they use (text from Quo, or email).
  - Billing (run every 5 minutes by the lead-outbox timer): every finished
    mow of a mowing estimate is invoiced by itself, unless the client is on
    monthly billing (`client_signups.mowing_billing == 'monthly'`), when the
    month's mows become one invoice once the month is over (all their
    properties' contracts together). Invoices go out
    by themselves only while the owner's "Send invoices automatically" setting
    is on (payments.may_auto_send) and `auto_send_invoices` isn't false on the
    client; otherwise the owner is told to send them.
      * A mow right after a mow the client asked to skip (the skipped visit
        is archived with `skipReason: 'client'`) costs more: weekly → the
        every-other-week rate (125% if none), every other week → 150%. Max 3 client skips a
        season (enforced by the app's Skip button). Weather skips: no change.
  - Payment hold: a per-mow client with 2 unpaid mowing invoices for the
    same property gets no more mows until one is paid (`payment_holds`, `paymentHold` on jobs).
      * The last mow of a full season is free. "Last" = no later visit in the
        series except skipped ones, and within 3 weeks of the season's end.
        When the contract ends early, the owner cancels the remaining visits
        (archived without a skipReason), so the mow before them isn't free.
  - On the way: when an employee finishes a job and enters how many minutes
    it takes to reach the next one, the next client gets a heads-up.
  - Interest reminders: on each seasonal service's date (spring cleanup on
    March 1, fall cleanup on September 1, ...) the owner gets one list of the
    clients who marked interest.

Nothing here texts from the Twilio number: client texts go from Quo only, or
fall back to email, or are held (owner notified).
"""

from __future__ import annotations

import logging
from datetime import date, datetime, timedelta
from typing import Any, Optional

from app.repositories.firestore_repository import FirestoreRepository
from app.services import estimate_templates as templates
from app.services import payment_service as payments
from app.services import quote_link_service as quotes
from app.services.anchor_data_service import BUSINESS_TZ, OWNER_RECIPIENT_ID, _as_datetime, _clip, _now, _str

logger = logging.getLogger(__name__)

FINAL_MOW_WINDOW = timedelta(days=21)
NOTIFY_INVOICE = "mowingInvoice"
NOTIFY_INTEREST = "mowingInterest"
NOTIFY_PROBLEM = "mowingProblem"          # relatedId = invoice id
NOTIFY_SCHEDULE_HELD = "mowingScheduleHeld"  # relatedId = estimate id
NOTIFY_PAYMENT_HOLD = "mowingPaymentHold"    # relatedId = the held job id
MAX_UNPAID_MOWS = 2       # per-mow billing: no more mows while this many are unpaid
HOLD_NOTICE_DAYS = 2      # tell the owner about a held mow this many days ahead
INVOICE_TERMS = ("Payment is due within 7 days. Invoices unpaid after 7 days, without a payment arrangement "
                 "made ahead of time, incur a one-time 10% late fee.")


class MowingError(ValueError):
    def __init__(self, message: str, status: int = 400):
        super().__init__(message)
        self.status = status


def _repo(name: str) -> FirestoreRepository:
    return FirestoreRepository(name)


def _where(collection: str, **equals: Any) -> list[dict]:  # see firestore_free_tier note
    """documents matching every field == value. Narrow on purpose: this runs
    every 5 minutes, and the Firebase project is on the free plan (50k reads
    a day), so never scan a whole collection here. Equality-only, so
    Firestore serves it from single-field indexes (no composite index)."""
    repo = _repo(collection)
    if repo.db is None:
        return [r for r in repo.list() if all(r.get(k) == v for k, v in equals.items())]
    from google.cloud.firestore_v1.base_query import FieldFilter
    query = repo.db.collection(collection)
    for key, value in equals.items():
        query = query.where(filter=FieldFilter(key, "==", value))  # None matches a stored null
    out = []
    for doc in query.stream():
        row = doc.to_dict() or {}
        row.setdefault("id", doc.id)
        out.append(row)
    return out


def _local_day(value: Any) -> Optional[date]:
    dt = _as_datetime(value)
    return dt.astimezone(BUSINESS_TZ).date() if dt else None


def _notify(kind: str, title: str, body: str, related_id: Optional[str]) -> None:
    try:
        _repo("notifications").create({
            "recipientId": OWNER_RECIPIENT_ID, "recipientRole": "owner", "type": kind,
            "title": _clip(title, 120), "body": _clip(body, 1000), "relatedId": related_id,
            "createdAt": _now(), "isRead": False,
        })
    except Exception:
        logger.exception("mowing notification failed")


def _business() -> str:
    return quotes._business()["name"]


def _send(estimate: dict, text: str, subject: str, *, prefer: Optional[str] = None,
          kind: str = "message", button: str = "", url: str = "") -> str:
    """the client's channel (text stays text, email stays email); a text with
    no Quo falls back to email. Returns 'text' | 'email' | 'held'."""
    contact = quotes._contact(estimate)
    options = quotes.channels(estimate, contact)
    order = [prefer or options["default"] or "text"]
    order += [c for c in ("text", "email") if c not in order]
    for channel in order:
        if not options[channel]["available"]:
            continue
        if channel == "text":
            quotes._send_text(contact, estimate, text, kind=kind)
        else:
            quotes._send_email(contact, estimate, subject, text, quotes._email_html(payments.email_body(text, url), button, url), kind=kind)
        return channel
    return "held"


# ---------- the series ----------

def _series(job: dict) -> list[dict]:
    group = _str(job.get("recurringGroupId"))
    if not group:
        return [job]
    jobs = _repo("scheduled_work").list("recurringGroupId", group)
    epoch = datetime.min.replace(tzinfo=BUSINESS_TZ)
    return sorted(jobs, key=lambda j: _as_datetime(j.get("scheduledDate")) or epoch)


def is_final_mow(job: dict, details: dict, series: Optional[list[dict]] = None) -> bool:
    series = series if series is not None else _series(job)
    when = _local_day(job.get("scheduledDate"))
    try:
        season_end = date.fromisoformat(_str(details.get("seasonEnd")))
    except ValueError:
        return False
    if not when or when < season_end - FINAL_MOW_WINDOW:
        return False
    for other in series:
        if other.get("id") == job.get("id"):
            continue
        other_day = _local_day(other.get("scheduledDate"))
        if not other_day or other_day <= when:
            continue
        if not other.get("archived"):
            return False  # another mow is still coming
        if _str(other.get("skipReason")) not in {"client", "weather"}:
            return False  # cancelled: the contract ended early
    return True


def _after_client_skip(job: dict, series: list[dict]) -> bool:
    """the visit just before this one was skipped at the client's request"""
    when = _as_datetime(job.get("scheduledDate"))
    before = [j for j in series if j.get("id") != job.get("id")
              and (_as_datetime(j.get("scheduledDate")) or when) < when]
    return bool(before) and bool(before[-1].get("archived")) and _str(before[-1].get("skipReason")) == "client"


def visit_items(job: dict, estimate: dict, series: Optional[list[dict]] = None) -> list[dict]:
    details = estimate.get("mowing") or {}
    series = series if series is not None else _series(job)
    free = is_final_mow(job, details, series)
    return templates.mowing_visit_items(details, after_skip=not free and _after_client_skip(job, series),
                                        free_mow=free)


# ---------- billing ----------

def _client(client_id: str) -> dict:
    return _repo("client_signups").get_by_id(client_id) or {} if client_id else {}


def _next_invoice_number(estimate: dict) -> str:
    """INV-#### -1, -2, ... per mowing contract (the estimate's own number)"""
    base = _str(estimate.get("estimateNumber"))
    base = ("INV" + base[3:]) if base.upper().startswith("EST") else base
    count = int(estimate.get("mowingInvoiceCount") or 0) + 1
    _repo("estimates").update(_str(estimate.get("id")), {"mowingInvoiceCount": count})
    estimate["mowingInvoiceCount"] = count
    return f"{base}-{count}"


def _claim(job_ids: list[str]) -> list[str]:
    """mark jobs as being billed so a second timer run can't bill them twice"""
    claimed = []
    jobs = _repo("scheduled_work")
    if jobs.db is None:
        for job_id in job_ids:
            doc = jobs.get_by_id(job_id) or {}
            if doc.get("status") == "completed" and not doc.get("billingClaimedAt"):
                jobs.update(job_id, {"billingClaimedAt": _now()})
                claimed.append(job_id)
        return claimed

    from google.cloud import firestore

    db = jobs.db
    for job_id in job_ids:
        ref = db.collection("scheduled_work").document(job_id)

        @firestore.transactional
        def run(tx, ref=ref) -> bool:
            snap = ref.get(transaction=tx)
            data = snap.to_dict() or {}
            if not snap.exists or data.get("status") != "completed" or data.get("invoiceId") \
                    or data.get("billingClaimedAt"):
                return False
            tx.update(ref, {"billingClaimedAt": _now()})
            return True

        if run(db.transaction()):
            claimed.append(job_id)
    return claimed


def _one_time_items(estimate: dict) -> list[dict]:
    """the estimate's line items (One-Time Work), billed once: on the
    contract's first invoice"""
    if int(estimate.get("mowingInvoiceCount") or 0) > 0:
        return []
    return [s | {"description": (_str(s.get("description")) + " (one-time)").strip()}
            for s in (estimate.get("services") or []) if isinstance(s, dict)]


def _tag(items: list[dict], estimate: dict, client: dict) -> list[dict]:
    """each line with its contract's property, for an invoice covering several"""
    known = quotes._client_address(client)
    return [i | {"propertyId": _str(estimate.get("propertyId")) or "main",
                 "propertyAddress": _str(estimate.get("propertyAddress")) or known} for i in items]


def _create_invoice(estimate: dict, jobs: list[dict], items: list[dict], note: str,
                    others: Optional[list[dict]] = None) -> dict:
    """[others]: the client's other contracts on this invoice (their items are
    already in `items`, tagged). It's numbered from `estimate`."""
    if others:
        client = _client(_str(estimate.get("clientId")))
        for contract in [estimate, *others]:
            items = items + _tag(_one_time_items(contract), contract, client)
        for contract in others:  # their one-time work is billed now
            _repo("estimates").update(_str(contract.get("id")),
                                      {"mowingInvoiceCount": int(contract.get("mowingInvoiceCount") or 0) + 1})
        items, place = templates.normalize_properties(items)
    else:
        items, place = templates.normalize_properties(
            items + _one_time_items(estimate), _str(estimate.get("propertyId")) or None,
            _str(estimate.get("propertyAddress")) or None)
    now = _now()
    total = round(sum(float(i.get("price") or 0) for i in items), 2)
    invoice = _repo("invoices").create({
        "invoiceNumber": _next_invoice_number(estimate), "clientId": _str(estimate.get("clientId")),
        "services": items, "total": total, "status": "paid" if total <= 0 else "sent",
        "createdAt": now, "updatedAt": now, "sourceEstimateId": _str(estimate.get("id")), "archived": False,
        "notes": note, "terms": INVOICE_TERMS, "lastReminderSentAt": None, "origin": "mowing",
        "mowingVisitIds": [_str(j.get("id")) for j in jobs], **place,
        # the contract's own cash discount, else the owner's current one
        "cashDiscountPercent": (float(estimate["cashDiscountPercent"])
                                if templates.cash_discount_on(estimate.get("cashDiscountPercent"))
                                else templates.owner_cash_discount(quotes._owner())),
    })
    for job in jobs:
        _repo("scheduled_work").update(_str(job.get("id")), {"status": "invoiced", "invoiceId": invoice["id"],
                                                             "updatedAt": now})
    return invoice


def _send_invoice(estimate: dict, invoice: dict, client: dict, free_final: bool) -> None:
    number, total = _str(invoice.get("invoiceNumber")), float(invoice.get("total") or 0)
    name = quotes._contact(estimate)["name"]
    owner_off = not payments.may_auto_send(invoice)
    if owner_off or client.get("auto_send_invoices") is False:
        _notify(NOTIFY_INVOICE, f"{number} is ready to send ({name})",
                f"${total:,.2f} for mowing. Automatic sending is off{'' if owner_off else ' for this client'}, "
                "so it hasn't gone out.",
                invoice["id"])
        return
    first = quotes._first_name(name)
    at = f", for {_str(invoice.get('propertyAddress'))}" if invoice.get("propertyAddress") else ""
    business = _business()
    lines = "\n".join(
        (f"{g['address']}\n" if g["address"] else "")
        + "\n".join(f"- {_str(i.get('name'))}: ${float(i.get('price') or 0):,.2f}" for i in g["lines"])
        for g in templates.property_groups(invoice.get("services") or []))
    pay, saved, charge_on, url = "", None, None, ""
    if total > 0 and payments.configured():
        pay, saved, charge_on = payments.how_to_pay(invoice)
        url = payments.pay_link(invoice["id"])
    if free_final and total <= 0:
        text = (f"Hi {first}, your final mow of the season is on us. Thanks for staying with {business} "
                f"all season!")
    else:
        pct = invoice.get("cashDiscountPercent")
        regular = (f" with the cash discount for paying by {templates.CASH_DISCOUNT_METHODS} "
                   f"(regular price ${templates.regular_price(total, pct):,.2f})"
                   if templates.cash_discount_on(pct) else "")
        text = (f"Hi {first}, here's your invoice {number} from {business} for ${total:,.2f}{regular}{at}.\n\n"
                f"{lines}\n\n" + (f"{pay}\n\n" if pay else "")
                + ("Thank you!" if saved else "Payment is due within 7 days. Thank you!")
                + (" Your last mow of the season is on us." if free_final else ""))
    try:
        via = _send(estimate, text, f"Invoice {number} from {business}", kind="invoice",
                    button="View and pay invoice" if url else "", url=url)
        if saved and charge_on and via in {"text", "email"}:
            payments.schedule_autopay(invoice, saved, charge_on)
    except Exception:
        logger.exception("couldn't send mowing invoice %s", number)
        via = "failed"
    if via in {"held", "failed"}:
        _notify(NOTIFY_PROBLEM, f"{number} didn't go out to {name}",
                ("There's no way to reach them yet (texts wait for Quo and there's no email on file). "
                 if via == "held" else "Sending failed. ")
                + f"Send them the invoice yourself (${total:,.2f}).", invoice["id"])


def bill_due(now: Optional[datetime] = None) -> dict:
    """invoice finished mows: each one by itself, or a month's together for
    monthly-billing clients once that month is over"""
    now = now or _now()
    today = now.astimezone(BUSINESS_TZ).date()
    estimates: dict[str, Optional[dict]] = {}
    # (client, cash discount, month) -> jobs: a landlord's properties are
    # separate contracts but share the month's invoice
    monthly: dict[tuple, list[dict]] = {}
    billed = 0
    # invoiceId is always written (null) by the app, so this only ever reads
    # finished mows that haven't been billed yet
    for job in _where("scheduled_work", status="completed", jobType="mowing", invoiceId=None):
        if job.get("invoiceId") or job.get("billingClaimedAt"):
            continue
        estimate_id = _str(job.get("estimateId"))
        if estimate_id not in estimates:
            est = _repo("estimates").get_by_id(estimate_id) if estimate_id else None
            estimates[estimate_id] = est if est and est.get("type") == "mowing" else None
        estimate = estimates[estimate_id]
        if not estimate:
            continue
        client = _client(_str(estimate.get("clientId")))
        if _str(client.get("mowing_billing")) == "monthly":
            day = _local_day(job.get("scheduledDate")) or today
            if (day.year, day.month) < (today.year, today.month):
                key = (_str(estimate.get("clientId")), _str(estimate.get("cashDiscountPercent")), day.year, day.month)
                monthly.setdefault(key, []).append(job)
            continue
        if not _claim([_str(job.get("id"))]):
            continue
        try:
            series = _series(job)
            items = visit_items(job, estimate, series)
            day = _local_day(job.get("scheduledDate"))
            invoice = _create_invoice(estimate, [job], items,
                                      f"Mowing on {day:%B} {day.day}, {day.year}." if day else "Mowing.")
            billed += 1
            _send_invoice(estimate, invoice, client, is_final_mow(job, estimate.get("mowing") or {}, series))
        except Exception:
            logger.exception("mowing billing failed for job %s", job.get("id"))
            _repo("scheduled_work").update(_str(job.get("id")), {"billingClaimedAt": None})

    for (client_id, _pct, year, month), jobs in monthly.items():
        claimed = set(_claim([_str(j.get("id")) for j in jobs]))
        jobs = [j for j in jobs if _str(j.get("id")) in claimed]
        if not jobs:
            continue
        try:
            contracts = [estimates[i] for i in dict.fromkeys(_str(j.get("estimateId")) for j in jobs)]
            client = _client(client_id)
            items, free_final = [], False
            for estimate in contracts:
                mine = [j for j in jobs if _str(j.get("estimateId")) == _str(estimate.get("id"))]
                for job in sorted(mine, key=lambda j: _as_datetime(j.get("scheduledDate"))):
                    series = _series(job)
                    day = _local_day(job.get("scheduledDate"))
                    visit = [i | {"name": f"{day:%b} {day.day}: {i['name']}"} for i in visit_items(job, estimate, series)]
                    items += _tag(visit, estimate, client) if len(contracts) > 1 else visit
                    free_final = free_final or is_final_mow(job, estimate.get("mowing") or {}, series)
            label = date(year, month, 1).strftime("%B %Y")
            places = f" at {len(contracts)} properties" if len(contracts) > 1 else ""
            invoice = _create_invoice(contracts[0], jobs, items, f"Mowing for {label} ({len(jobs)} mows{places}).",
                                      contracts[1:])
            billed += 1
            _send_invoice(contracts[0], invoice, client, free_final)
        except Exception:
            logger.exception("monthly mowing billing failed for client %s", client_id)
            for job in jobs:
                _repo("scheduled_work").update(_str(job.get("id")), {"billingClaimedAt": None})
    return {"invoiced": billed}


# ---------- schedule message ----------

def _approved_mowing(estimate_id: str) -> dict:
    estimate = _repo("estimates").get_by_id(estimate_id)
    if not estimate or estimate.get("type") != "mowing":
        raise MowingError("That isn't a mowing estimate.", 404)
    return estimate


def schedule_text(estimate: dict, jobs: list[dict]) -> str:
    details = estimate.get("mowing") or {}
    selection = details.get("selection") or {}
    first_job = jobs[0]
    start = _local_day(first_job.get("scheduledDate"))
    last = _local_day(jobs[-1].get("scheduledDate"))
    name = quotes._first_name(quotes._contact(estimate)["name"])
    every = "every other week" if selection.get("frequency") == "biweekly" else "every week"
    per = templates.mowing_per_mow(details)
    where = f" at {_str(estimate.get('propertyAddress'))}" if estimate.get("propertyAddress") else ""
    parts = [f"Hi {name}, you're all set for mowing{where} with {_business()}!",
             f"Your first mow is {start:%A, %B} {start.day}."]
    if len(jobs) > 1:
        parts.append(f"After that we come {every}, usually on {start:%A}s, through {last:%B} {last.day}.")
    parts.append(f"Each mow is ${per:,.2f}, billed after it's done.")
    parts.append("If it rains, we mow the next dry day. We'll text you the day before each mow, and again "
                 "when the crew is on the way.")
    parts.append("Your last mow of the season is on us.")
    return " ".join(parts)


def schedule_text_several(contracts: list[tuple[dict, list[dict]]]) -> str:
    """the same message for several properties scheduled together"""
    name = quotes._first_name(quotes._contact(contracts[0][0])["name"])
    parts = [f"Hi {name}, you're all set for mowing at {len(contracts)} properties with {_business()}!"]
    for estimate, jobs in contracts:
        details = estimate.get("mowing") or {}
        start, last = _local_day(jobs[0].get("scheduledDate")), _local_day(jobs[-1].get("scheduledDate"))
        every = "every other week" if (details.get("selection") or {}).get("frequency") == "biweekly" else "every week"
        then = f", then {every} through {last:%B} {last.day}" if len(jobs) > 1 else ""
        parts.append(f"{quotes._property_label(estimate)}: first mow {start:%A, %B} {start.day}{then}, "
                     f"${templates.mowing_per_mow(details):,.2f} per mow.")
    parts.append("Each mow is billed after it's done. If it rains, we mow the next dry day. We'll text you the day "
                 "before each mow, and again when the crew is on the way. The last mow of the season at each "
                 "property is on us.")
    return "\n\n".join(parts)


def _upcoming_mows(estimate_id: str) -> list[dict]:
    jobs = [j for j in _repo("scheduled_work").list("estimateId", estimate_id) if not j.get("archived")
            and j.get("status") == "scheduled"]
    epoch = datetime.min.replace(tzinfo=BUSINESS_TZ)
    return sorted(jobs, key=lambda j: _as_datetime(j.get("scheduledDate")) or epoch)


def send_schedule_notice(estimate_id: str, others: Optional[list[str]] = None) -> dict:
    """[others]: the same client's contracts scheduled along with this one,
    told in the same message"""
    estimate = _approved_mowing(estimate_id)
    contracts = []
    for each in dict.fromkeys([estimate_id, *(others or [])]):
        contract = estimate if each == estimate_id else _approved_mowing(each)
        if contract.get("clientId") != estimate.get("clientId"):
            raise MowingError("Those are different clients' contracts.")
        jobs = _upcoming_mows(each)
        if not jobs:
            raise MowingError("Schedule the mows first.")
        contracts.append((contract | {"id": each}, jobs))
    text = schedule_text(*contracts[0]) if len(contracts) == 1 else schedule_text_several(contracts)
    via = _send(estimate, text, f"Your mowing schedule with {_business()}", kind="message")
    for contract, _ in contracts:
        _repo("estimates").update(contract["id"], {"mowingScheduleSentAt": _now(), "mowingScheduleSentVia": via})
    if via == "held":
        name = quotes._contact(estimate)["name"]
        _notify(NOTIFY_SCHEDULE_HELD, f"{name}'s mowing schedule didn't go out",
                "Texts to clients wait for Quo, and there's no email on file. Here's the message to send "
                f"yourself: {text}", estimate_id)
    return {"sent": via != "held", "channel": via, "message": text}


# ---------- on the way ----------

def _assigned(job: dict, employee_id: str) -> bool:
    if employee_id in (job.get("employeeIds") or []):
        return True
    team = _str(job.get("teamId"))
    if not team:
        return False
    employee = _repo("employee_signups").get_by_id(employee_id) or {}
    return _str(employee.get("teamId")) == team


def _next_job(job: dict) -> Optional[dict]:
    day = _local_day(job.get("scheduledDate"))
    team, people = _str(job.get("teamId")), set(job.get("employeeIds") or [])
    candidates = []
    for other in _repo("scheduled_work").list("teamId", team) if team else _repo("scheduled_work").list():
        if other.get("id") == job.get("id") or other.get("archived") or other.get("status") != "scheduled":
            continue
        if _local_day(other.get("scheduledDate")) != day:
            continue
        if not team and not (people & set(other.get("employeeIds") or [])):
            continue
        if other.get("onTheWaySentAt"):
            continue
        candidates.append(other)
    if not candidates:
        return None

    def order(j: dict):
        return (j.get("routeOrder") if j.get("routeOrder") is not None else 10_000,
                _as_datetime(j.get("scheduledDate")) or datetime.max.replace(tzinfo=BUSINESS_TZ))

    mine = order(job)
    later = [c for c in candidates if order(c) > mine] or candidates
    return min(later, key=order)


def on_the_way(job_id: str, minutes: int, claims: dict) -> dict:
    job = _repo("scheduled_work").get_by_id(job_id)
    if not job:
        raise MowingError("Job not found.", 404)
    if claims.get("role") != "owner" and not (claims.get("role") == "employee"
                                               and _assigned(job, _str(claims.get("profile_id")))):
        raise MowingError("That isn't one of your jobs.", 403)
    nxt = _next_job(job)
    if not nxt:
        return {"sent": False, "reason": "No other job left today for this crew."}
    estimate = _repo("estimates").get_by_id(_str(nxt.get("estimateId"))) or {"clientId": nxt.get("clientId")}
    estimate = estimate | {"id": _str(estimate.get("id") or nxt.get("estimateId"))}
    first = quotes._first_name(quotes._contact(estimate)["name"])
    where = f" to {_str(nxt.get('address'))}" if nxt.get("propertyId") and nxt.get("address") else ""
    text = (f"Hi {first}, the {_business()} crew is on the way{where}. We should be there in about {minutes} "
            f"minute{'s' if minutes != 1 else ''}.")
    try:
        via = _send(estimate, text, f"{_business()} is on the way", prefer="text", kind="message")
    except Exception:
        logger.exception("on-the-way message failed")
        via = "failed"
    _repo("scheduled_work").update(_str(nxt.get("id")), {"onTheWaySentAt": _now(), "onTheWayMinutes": minutes,
                                                          "onTheWayVia": via})
    if via in {"held", "failed"}:
        return {"sent": False, "reason": "Couldn't reach the next client (texts wait for Quo)."}
    return {"sent": True, "channel": via}


# ---------- seasonal interest ----------

def interest_reminders(now: Optional[datetime] = None) -> int:
    """on each seasonal service's date, one owner notification listing the
    clients who marked interest on an approved mowing contract"""
    today = (now or _now()).astimezone(BUSINESS_TZ).date()
    # within 3 weeks of the date, so a missed timer run still catches it but
    # a deploy late in the year doesn't fire every reminder at once
    due = [k for k, (m, d) in templates.MOWING_SEASONAL_REMINDERS.items()
           if timedelta(0) <= today - date(today.year, m, d) <= timedelta(days=21)]
    state = _repo("mowing_state")
    sent = 0
    contracts = None
    for key in due:
        marker = f"interest_{key}_{today.year}"
        if state.get_by_id(marker):
            continue
        state.create_with_id(marker, {"at": _now()})
        if contracts is None:
            contracts = [e for e in _repo("estimates").list("type", "mowing")
                         if e.get("status") == "approved" and not e.get("archived")]
        names = []
        for estimate in contracts:
            details = estimate.get("mowing") or {}
            if key not in ((details.get("selection") or {}).get("interested") or []):
                continue
            if _str(details.get("seasonEnd"))[:4] not in {str(today.year), str(today.year + 1)}:
                continue
            names.append(quotes._contact(estimate)["name"])
        if names:
            label = templates.MOWING_NAMES[key]
            _notify(NOTIFY_INTEREST, f"{len(names)} mowing client{'s' if len(names) != 1 else ''} "
                                     f"interested in {label}",
                    f"Time to quote {label.lower()}: {', '.join(sorted(names))}.", None)
            sent += 1
    return sent


# ---------- payment hold ----------

def _unpaid_mowing_invoices() -> dict[str, dict[str, list[str]]]:
    """clientId -> contract (estimate id) -> numbers of unpaid mowing invoices"""
    unpaid: dict[str, dict[str, list[str]]] = {}
    for inv in _where("invoices", origin="mowing", status="sent"):
        if inv.get("archived") or float(inv.get("total") or 0) <= 0:
            continue
        if payments.is_settling(inv):
            continue  # a bank payment is clearing, or autopay is about to charge it
        unpaid.setdefault(_str(inv.get("clientId")), {}).setdefault(
            _str(inv.get("sourceEstimateId")), []).append(_str(inv.get("invoiceNumber")))
    return unpaid


def payment_holds(now: Optional[datetime] = None) -> dict:
    """the policy's two-unpaid-mows rule: a per-mow client with
    MAX_UNPAID_MOWS unpaid mowing invoices gets no more mows until one is
    paid. Counted per contract, since one round of mowing several properties
    is already several invoices; once one is behind, every property waits. Upcoming mowing jobs carry `paymentHold` (shown to the owner and
    the crew, and the day-before reminder is skipped); the owner is told
    once per held job when it's close. Monthly-billing clients are exempt."""
    now = now or _now()
    today = now.astimezone(BUSINESS_TZ).date()
    unpaid = _unpaid_mowing_invoices()
    held_clients: dict[str, list[str]] = {}
    for client_id, contracts in unpaid.items():
        numbers = [n for unpaid_here in contracts.values() for n in unpaid_here]
        if any(len(c) >= MAX_UNPAID_MOWS for c in contracts.values()) and \
                _str(_client(client_id).get("mowing_billing")) != "monthly":
            held_clients[client_id] = numbers
    held = released = notified = 0

    # lift holds that no longer apply (paid, switched to monthly, or done)
    for job in _where("scheduled_work", paymentHold=True):
        if _str(job.get("clientId")) in held_clients and job.get("status") == "scheduled":
            continue
        _repo("scheduled_work").update(_str(job.get("id")), {
            "paymentHold": False, "paymentHoldNotifiedAt": None, "updatedAt": _now()})
        released += 1

    for client_id, numbers in held_clients.items():
        for job in _where("scheduled_work", clientId=client_id, jobType="mowing", status="scheduled"):
            day = _local_day(job.get("scheduledDate"))
            if job.get("archived") or not day or day < today:
                continue
            job_id = _str(job.get("id"))
            if not job.get("paymentHold"):
                _repo("scheduled_work").update(job_id, {"paymentHold": True, "updatedAt": _now()})
                held += 1
            if not job.get("paymentHoldNotifiedAt") and (day - today).days <= HOLD_NOTICE_DAYS:
                estimate = _repo("estimates").get_by_id(_str(job.get("estimateId"))) or {"clientId": client_id}
                name = quotes._contact(estimate)["name"]
                _notify(NOTIFY_PAYMENT_HOLD, f"Hold {name}'s mow on {day:%a, %b} {day.day}",
                        f"{len(numbers)} mowing invoices are unpaid ({', '.join(sorted(numbers))}). Per the policy "
                        "we don't mow again until one is paid. Mark one paid and the hold lifts by itself; "
                        "otherwise reschedule or skip this mow.", job_id)
                _repo("scheduled_work").update(job_id, {"paymentHoldNotifiedAt": _now()})
                notified += 1
    return {"held": held, "released": released, "notified": notified}


def run_due(now: Optional[datetime] = None) -> dict:
    result: dict = {}
    now = now or _now()
    jobs = [("billing", bill_due), ("holds", payment_holds)]
    if now.astimezone(BUSINESS_TZ).minute < 5:  # hourly is plenty, and saves reads
        jobs.append(("interest", interest_reminders))
        jobs.append(("autopay", payments.charge_due))
    for label, job in jobs:
        try:
            result[label] = job(now)
        except Exception:
            logger.exception("mowing %s failed", label)
    return result
