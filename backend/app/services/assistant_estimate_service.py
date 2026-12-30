"""Assistant-drafted estimates and clients (behind the MCP connector).

A draft is a normal `estimates` doc with status 'draft'. firestore.rules lets
only the owner read one, so the client never sees it until the owner taps
Send in the app (status → 'pending'). Everything here acts only on drafts
and never contacts anyone; sending, texting and invoicing stay in the app.

Like anchor_data_service, this goes through the Admin SDK (rules don't
apply), so it is the access boundary: every write is validated here and
every read goes through a whitelisting shaper.
"""

from __future__ import annotations

import re
import uuid
from typing import Any, Optional

from google.cloud import firestore as gcf

from app.repositories.firestore_repository import FirestoreRepository
from app.services import anchor_data_service as data
from app.services import estimate_templates as templates
from app.services.anchor_data_service import AnchorDataError, _clip, _get, _now, _str
from app.services.estimate_templates import (
    TEMPLATES,
    TemplateError,
    discount_amount,
    get_template,
    price_or_error,
)

DRAFT_STATUS = "draft"
CREATED_BY_ASSISTANT = "assistant"
DRAFT_NOTIFICATION_TYPE = "estimateDraft"
# estimate.origin for an invoice made without a client-approved estimate
# (EstimateOrigin.directInvoice in the app)
DIRECT_INVOICE_ORIGIN = "direct_invoice"


def invoice_number(estimate_number: str) -> str:
    """Invoice.numberFromEstimate: EST-0142 -> INV-0142"""
    return re.sub(r"^EST", "INV", estimate_number.strip(), flags=re.IGNORECASE)
_MAX_SERVICES = 50
_EMAIL_RE = re.compile(r"^[^@\s]+@[^@\s]+\.[^@\s]+$")


def _err(exc: TemplateError) -> AnchorDataError:
    return AnchorDataError(str(exc))


# ---------- catalog & templates ----------

def list_service_catalog() -> list[dict]:
    rows = data._all("service_catalog")
    out = [{
        "id": _str(r.get("id")),
        "name": _str(r.get("name")),
        "description": _str(r.get("description")),
        "flatPrice": r.get("flatPrice"),
        "unitPrice": r.get("unitPrice"),
        "unit": r.get("unit"),
    } for r in rows]
    out.sort(key=lambda r: r["name"].lower())
    return out


def list_estimate_templates() -> list[dict]:
    return [t.describe() | {"deposit": t.allows_deposit} for t in TEMPLATES.values()]


# ---------- clients ----------

def _phone_digits(value: str) -> str:
    digits = re.sub(r"\D", "", value or "")
    return digits[-10:] if len(digits) >= 10 else digits


def _likely_duplicates(phone: str, email: str) -> list[dict]:
    phone_key, email_key = _phone_digits(phone), email.strip().lower()
    matches = []
    for doc in data._all("client_signups"):
        client = data._client_out(doc)
        same_phone = len(phone_key) >= 7 and _phone_digits(client["phone"]) == phone_key
        same_email = bool(email_key) and client["email"] == email_key
        if same_phone or same_email:
            matches.append(client)
    return matches


def _tenants_in(tenants: Any) -> list[dict]:
    """PropertyTenant.toMap() rows, without blank ones"""
    if tenants is None:
        return []
    if not isinstance(tenants, list) or len(tenants) > 50 or not all(isinstance(t, dict) for t in tenants):
        raise AnchorDataError("tenants must be a list of {name, phone, email}.")
    rows = [{"name": _clip(_str(t.get("name")), 100), "phone": _clip(_str(t.get("phone")), 40),
             "email": _clip(_str(t.get("email")), 200)} for t in tenants]
    return [r for r in rows if any(r.values())]


def _new_property_id() -> str:
    return f"p{uuid.uuid4().hex[:12]}"


def _properties_in(properties: Any, address: str) -> list[dict]:
    """ClientProperty.toMap() rows; `address`, when given too, is the first"""
    if not properties:
        return []
    if not isinstance(properties, list) or len(properties) > 100:
        raise AnchorDataError("properties must be a list of {address, name?, tenants?}.")
    rows = list(properties)
    if address and not any(isinstance(r, dict) and _str(r.get("address")).lower() == address.lower() for r in rows):
        rows.insert(0, {"address": address})
    out = []
    for i, row in enumerate(rows):
        place = _clip(_str(row.get("address")), 300) if isinstance(row, dict) else ""
        if not place:
            raise AnchorDataError(f"Property {i + 1} needs an address.")
        out.append({
            "id": "main" if i == 0 else _new_property_id(), "address": place,
            "name": _clip(_str(row.get("name")), 100),
            "tenants": _tenants_in(row.get("tenants")),
        })
    return out


def _pricing_note() -> str:
    """said with every draft, so prices aren't marked up for cards by hand"""
    pct = templates.owner_cash_discount(_get("owner_settings", "default"))
    if pct is None:
        return ("Line prices are used exactly as entered, for every way of paying: the owner's cash discount is OFF. "
                "If the owner wants card and cash prices shown, they turn on Owner Settings > Cash discount before "
                "sending; don't add a markup or write a second price in the notes.")
    return (f"Line prices are cash prices. Anchor shows the regular (card) prices itself when it's sent ({pct:g}% cash "
            "discount). Don't add a markup or write card prices in the notes.")


def _place(client: dict, tpl_key: str, rows: list[dict], property_id: Optional[str]) -> tuple[list[dict], dict]:
    """which of the client's properties a draft is for (the app's
    _PropertyChoice.apply): one for the document, or one per line"""
    known = {p["id"]: p["address"] for p in data.client_properties(client)}

    def address_of(pid: str) -> str:
        if pid not in known:
            raise AnchorDataError(f"That client has no property {pid!r}. Their properties: "
                                  + "; ".join(f"{k} = {v}" for k, v in known.items()))
        return known[pid]

    if templates.has_several_properties(rows):
        if tpl_key != "standard":
            raise AnchorDataError("A cleanup or mowing estimate is for one property: pass property_id for the "
                                  "whole estimate and make one per property.")
        fallback = _str(property_id)
        tagged = []
        for row in rows:
            pid = _str(row.get("propertyId")) or fallback
            if not pid:
                raise AnchorDataError(f"{row['name']!r} needs a property_id too: give one on every line, or "
                                      "property_id for the ones without.")
            tagged.append(row | {"propertyId": pid, "propertyAddress": address_of(pid)})
        return templates.normalize_properties(tagged)
    if property_id:
        return templates.normalize_properties(rows, _str(property_id), address_of(_str(property_id)))
    separate = _str(client.get("billing_name")) or _str(client.get("billing_address"))
    if len(known) > 1:
        raise AnchorDataError("That client has several properties. Say which with property_id, or give each line "
                              "its own. " + "; ".join(f"{k} = {v}" for k, v in known.items()))
    if separate and known:
        pid = next(iter(known))
        return templates.normalize_properties(rows, pid, known[pid])
    return templates.normalize_properties(rows)


def create_client(first_name: str, last_name: str = "", phone: str = "", email: str = "",
                  address: str = "", from_request_id: Optional[str] = None, force: bool = False,
                  billing_name: str = "", billing_address: str = "", properties: Any = None) -> dict:
    request = None
    if from_request_id:
        request = _get("requests", from_request_id)
        if request is None:
            raise AnchorDataError(f"No request with id {from_request_id!r}.")
        if not first_name.strip() and not last_name.strip():
            parts = _str(request.get("name")).split(" ", 1)
            first_name, last_name = parts[0], parts[1] if len(parts) > 1 else ""
        phone = phone or _str(request.get("phone"))
        email = email or _str(request.get("email"))
        address = address or _str(request.get("address"))

    first_name, last_name = _clip(first_name, 100), _clip(last_name, 100)
    phone, email, address = _clip(phone, 40), _clip(email, 200).lower(), _clip(address, 300)
    if not first_name:
        raise AnchorDataError("first_name is required.")
    if email and not _EMAIL_RE.match(email):
        raise AnchorDataError(f"{email!r} doesn't look like an email address.")

    places = _properties_in(properties, address)
    address = places[0]["address"] if places else address

    duplicates = _likely_duplicates(phone, email)
    if duplicates and not force:
        return {"created": False, "reason": "possible_duplicate", "possibleDuplicates": duplicates,
                "message": "A client with this phone or email already exists. Use that client, or confirm "
                           "with the owner it's a different person and call again with force=true."}
    if email and any(d["email"] == email for d in duplicates):
        raise AnchorDataError("Another client already uses that email; leave email out or use that client.")

    client_id = str(uuid.uuid4()).replace("-", "")[:20]
    record = {
        # ClientProfile.toMap() shape, like ClientProfileService.createDummyClient:
        # no login yet; the client can claim the account later
        "id": client_id,
        "email": email or f"client.{client_id}@no-login.internal",
        "first_name": first_name,
        "last_name": last_name,
        "phone_number": phone,
        "address": address,
        "properties": places,
        "billing_name": _clip(billing_name or "", 200),
        "billing_address": _clip(billing_address or "", 300),
        # text consent can only come from the person: the requester's own
        # checkbox on the request form carries over, nothing else does
        "sms_opt_in": bool(request.get("smsOptIn")) if request else False,
        "created_at": _now(),
        "createdBy": CREATED_BY_ASSISTANT,
    }
    FirestoreRepository("client_signups").create_with_id(client_id, record)
    return {"created": True, "client": data._client_out(record)}


# ---------- an existing client's properties ----------

_MAX_PROPERTIES = 100


def _change_doc(collection: str, doc_id: str, change: Any) -> Any:
    """read a document, let `change(doc)` return (fields to write or None,
    result), and write them in one transaction, so nothing saved in between
    is lost"""
    repo = FirestoreRepository(collection)
    if repo.db is None:
        fields, result = change(repo.get_by_id(doc_id))
        if fields:
            repo.update(doc_id, fields)
        return result
    ref = repo.db.collection(collection).document(doc_id)

    @gcf.transactional
    def _run(transaction) -> Any:
        snapshot = ref.get(transaction=transaction)
        fields, result = change((snapshot.to_dict() or {}) | {"id": doc_id} if snapshot.exists else None)
        if fields:
            transaction.update(ref, fields)
        return result

    return _run(repo.db.transaction())


def _places_fields(places: list[dict]) -> dict:
    """ClientProfileService.savePlaces: `address` follows the first property,
    and a client with nothing beyond that address needs no list"""
    first = places[0]
    plain = len(places) == 1 and first["id"] == "main" and not first["name"] and not first["tenants"]
    return {"address": first["address"], "properties": [] if plain else places, "updatedAt": _now()}


def _address_key(address: str) -> str:
    return re.sub(r"[\W_]+", "", address.casefold())


def _address_in(address: Any) -> str:
    value = _clip(_str(address), 300)
    if not _address_key(value):
        raise AnchorDataError("address can't be blank.")
    return value


def _same_address(places: list[dict], address: str, besides: str = "") -> Optional[dict]:
    key = _address_key(address)
    return next((p for p in places if p["id"] != besides and _address_key(p["address"]) == key), None)


def add_client_property(client_id: str, address: str, name: str = "", tenants: Any = None,
                        force: bool = False) -> dict:
    client_id = _str(client_id)
    _client_or_error(client_id)
    address, people = _address_in(address), _tenants_in(tenants)

    def change(doc: Optional[dict]) -> tuple[Optional[dict], dict]:
        # reads a client with only an `address` as their "main" property, so
        # saving the list below keeps it
        places = data.client_properties(doc or {})
        match = _same_address(places, address)
        if match and not force:
            return None, {"created": False, "reason": "duplicate_address", "propertyId": match["id"],
                          "property": match, "properties": places,
                          "message": "This client already has that address. Use that property, or confirm with the "
                                     "owner it's a separate one and call again with force=true."}
        if len(places) >= _MAX_PROPERTIES:
            raise AnchorDataError(f"A client can have at most {_MAX_PROPERTIES} properties.")
        added = {"id": _new_property_id() if places else "main", "name": _clip(_str(name), 100),
                 "address": address, "tenants": people}
        places = [*places, added]
        return _places_fields(places), {"created": True, "propertyId": added["id"], "property": added,
                                        "properties": places}

    return _change_doc("client_signups", client_id, change)


def _readdress_draft(doc: Optional[dict], property_id: str, address: str) -> tuple[Optional[dict], bool]:
    if doc is None or _str(doc.get("status")) != DRAFT_STATUS:  # sent a moment ago: leave it alone
        return None, False
    fields: dict[str, Any] = {}
    if _str(doc.get("propertyId")) == property_id:
        fields["propertyAddress"] = address
    rows = doc.get("services") or []
    if any(isinstance(r, dict) and _str(r.get("propertyId")) == property_id for r in rows):
        fields["services"] = [r | {"propertyAddress": address}
                              if isinstance(r, dict) and _str(r.get("propertyId")) == property_id else r
                              for r in rows]
    return (fields | {"updatedAt": _now()}, True) if fields else (None, False)


def _sync_jobs(client_id: str, before: list[dict], after: dict) -> int:
    """ScheduledWorkService.syncProperties: jobs still to be done get the new
    address and tenants"""
    count = 0
    for job in data._where("scheduled_work", "clientId", client_id):
        if _str(job.get("status")) != "scheduled" or job.get("archived"):
            continue
        # a job with no property is at the address the client had then
        pid = _str(job.get("propertyId")) or (
            before[0]["id"] if _str(job.get("address")) == before[0]["address"] else "")
        if pid == after["id"]:
            FirestoreRepository("scheduled_work").update(_str(job.get("id")), {
                "address": after["address"], "tenants": after["tenants"], "updatedAt": _now()})
            count += 1
    return count


def _shows_client_address(doc: dict) -> bool:
    """a sent document with no address of its own, which shows the client's"""
    return (_str(doc.get("status")) != DRAFT_STATUS and not _str(doc.get("propertyId"))
            and not templates.has_several_properties(doc.get("services") or []))


def update_client_property(client_id: str, property_id: str, address: Optional[str] = None,
                           name: Optional[str] = None, tenants: Any = None) -> dict:
    client_id, property_id = _str(client_id), _str(property_id)
    _client_or_error(client_id)
    given: dict[str, Any] = {}
    if address is not None:
        given["address"] = _address_in(address)
    if name is not None:
        given["name"] = _clip(_str(name), 100)
    if tenants is not None:
        given["tenants"] = _tenants_in(tenants)
    if not given:
        raise AnchorDataError("Pass address, name or tenants to change.")

    def change(doc: Optional[dict]) -> tuple[Optional[dict], tuple]:
        before = data.client_properties(doc or {})
        old = next((p for p in before if p["id"] == property_id), None)
        if old is None:
            raise AnchorDataError(f"That client has no property {property_id!r}. Their properties: "
                                  + ("; ".join(f"{p['id']} = {p['address']}" for p in before) or "none"))
        if "address" in given:
            match = _same_address(before, given["address"], besides=property_id)
            # only when it's really changing: two may share one on purpose (force)
            if match and _address_key(given["address"]) != _address_key(old["address"]):
                raise AnchorDataError(f"Property {match['id']} already has that address.")
        new = old | given
        after = [new if p["id"] == property_id else p for p in before]
        return (_places_fields(after) if new != old else None), (before, old, new, after)

    before, old, new, after = _change_doc("client_signups", client_id, change)
    drafts_updated: list[str] = []
    jobs_updated = 0
    result: dict[str, Any] = {"updated": new != old, "propertyId": property_id, "property": new,
                              "properties": after}
    if new["address"] != old["address"]:
        estimates = data._where("estimates", "clientId", client_id)
        for doc in estimates:
            if _str(doc.get("status")) == DRAFT_STATUS and _change_doc(
                    "estimates", _str(doc.get("id")),
                    lambda d: _readdress_draft(d, property_id, new["address"])):
                drafts_updated.append(_str(doc.get("estimateNumber")))
        if property_id == before[0]["id"]:
            showing = sum(map(_shows_client_address, [*estimates, *data._where("invoices", "clientId", client_id)]))
            if showing:
                result["note"] = (f"{showing} sent estimate(s) or invoice(s) have no address of their own and show "
                                  "the client's main address, so they now show the new one.")
    if new != old:
        jobs_updated = _sync_jobs(client_id, before, new)
    return result | {"draftsUpdated": sorted(drafts_updated), "upcomingJobsUpdated": jobs_updated}


# ---------- drafts ----------

def _services_in(services: Any) -> list[dict]:
    if services is None:
        return []
    if not isinstance(services, list):
        raise AnchorDataError("services must be a list of {name, price}.")
    if len(services) > _MAX_SERVICES:
        raise AnchorDataError(f"At most {_MAX_SERVICES} line items.")
    out = []
    for i, row in enumerate(services, start=1):
        if not isinstance(row, dict):
            raise AnchorDataError(f"Line {i} must be an object with name and price.")
        name = _clip(_str(row.get("name")), 200)
        if not name:
            raise AnchorDataError(f"Line {i} needs a name.")
        try:
            quantity = price_or_error(row.get("quantity"), f"Line {i} quantity", allow_none=True)
            unit_price = price_or_error(row.get("unit_price"), f"Line {i} unit_price", allow_none=True)
            price = row.get("price")
            if price is None and quantity is not None and unit_price is not None:
                price = quantity * unit_price
            price = price_or_error(price, f"Line {i} ({name})")
        except TemplateError as exc:
            raise _err(exc) from exc
        out.append({
            # InvoiceServiceItem.toMap()
            "name": name,
            "price": price,
            "description": _clip(_str(row.get("description")), 1000),
            "unitPrice": unit_price,
            "quantity": quantity,
            "unit": _clip(_str(row.get("unit")), 30) or None,
        } | ({"propertyId": _str(row.get("property_id") or row.get("propertyId"))}
             if _str(row.get("property_id") or row.get("propertyId")) else {}))
    return out


def _discount_in(discount: Any) -> Optional[dict]:
    if discount in (None, {}, ""):
        return None
    if not isinstance(discount, dict):
        raise AnchorDataError("discount must be {type: 'flat'|'percent', value: number}, or null.")
    kind = discount.get("type")
    if kind not in ("flat", "percent"):
        raise AnchorDataError("discount.type must be 'flat' or 'percent'.")
    try:
        value = price_or_error(discount.get("value"), "discount")
    except TemplateError as exc:
        raise _err(exc) from exc
    if value <= 0:
        return None
    if kind == "percent" and value > 100:
        raise AnchorDataError("A percent discount can't be over 100.")
    return {"type": kind, "value": value}


def _company_name() -> str:
    return _str((_get("owner_settings", "default") or {}).get("company_name"))


def _next_estimate_number() -> str:
    """EstimateService.consumeNextEstimateNumber: the same counter, so no two
    estimates ever share a number (unused drafts just leave gaps)"""
    repo = FirestoreRepository("owner_settings")

    def fmt(n: int) -> str:
        return f"EST-{n:04d}"

    if repo.db is None:
        current = int((repo.get_by_id("default") or {}).get("next_estimate_number") or 1)
        repo.update("default", {"next_estimate_number": current + 1})
        return fmt(current)

    ref = repo.db.collection("owner_settings").document("default")

    @gcf.transactional
    def _take(transaction) -> int:
        snapshot = ref.get(transaction=transaction)
        current = int((snapshot.to_dict() or {}).get("next_estimate_number") or 1) if snapshot.exists else 1
        transaction.set(ref, {"next_estimate_number": current + 1}, merge=True)
        return current

    return fmt(_take(repo.db.transaction()))


def _compute(template, services: list[dict], details: Optional[dict], discount: Optional[dict]) -> float:
    if discount and discount["type"] == "flat" and template.has_subtotal(details):
        subtotal = template.subtotal(services, details)
        if discount["value"] > subtotal + 1e-9:
            raise AnchorDataError(f"The flat discount (${discount['value']:.2f}) is more than the "
                                  f"subtotal (${subtotal:.2f}).")
    subtotal = template.subtotal(services, details)
    return round(subtotal - discount_amount(discount, subtotal), 2)


def _deposit_in(template, deposit_percent: Any) -> Optional[float]:
    if deposit_percent is None:
        return None
    if not template.allows_deposit:
        raise AnchorDataError(f"The {template.name} template doesn't take a deposit.")
    try:
        value = price_or_error(deposit_percent, "deposit_percent")
    except TemplateError as exc:
        raise _err(exc) from exc
    if not 0 < value <= 100:
        raise AnchorDataError("deposit_percent must be between 0 and 100.")
    return value


def _client_or_error(client_id: str) -> dict:
    client = _get("client_signups", client_id)
    if client is None:
        raise AnchorDataError(f"No client with id {client_id!r}. Find one with search_clients or "
                              "make one with create_client.")
    if client.get("archived"):
        raise AnchorDataError("That client is archived; unarchive them in the app first.")
    return client


def _draft_or_error(estimate_id: str) -> dict:
    doc = _get("estimates", estimate_id)
    if doc is None:
        raise AnchorDataError(f"No estimate with id {estimate_id!r}.")
    if _str(doc.get("status")) != DRAFT_STATUS:
        raise AnchorDataError("That estimate was already sent to the client, so only the owner can "
                              "change it now, in the app.")
    return doc


def _notify_owner(doc: dict, client_name: str, created: bool) -> None:
    total = doc.get("total") or 0
    verb = "ready to review" if created else "updated"
    is_invoice = doc.get("origin") == DIRECT_INVOICE_ORIGIN
    what = (f"Draft invoice {invoice_number(doc['estimateNumber'])}" if is_invoice
            else f"Draft estimate {doc['estimateNumber']}")
    action = "Create Invoice" if is_invoice else "Send"
    note_id = str(uuid.uuid4())
    FirestoreRepository("notifications").create_with_id(note_id, {
        # AppNotification.toMap(); tapping it opens Estimates on this draft
        "id": note_id,
        "recipientRole": "owner",
        "recipientId": data.OWNER_RECIPIENT_ID,
        "type": DRAFT_NOTIFICATION_TYPE,
        "title": f"{what} {verb}",
        "body": f"{client_name} · ${total:,.2f} · drafted by Claude. Review it and tap {action} when it's right.",
        "relatedId": doc["id"],
        "createdAt": _now(),
        "isRead": False,
    })


def _notify_owner_group(docs: list[dict], client_name: str) -> None:
    numbers = ", ".join(d["estimateNumber"] for d in docs)
    note_id = str(uuid.uuid4())
    FirestoreRepository("notifications").create_with_id(note_id, {
        "id": note_id,
        "recipientRole": "owner",
        "recipientId": data.OWNER_RECIPIENT_ID,
        "type": DRAFT_NOTIFICATION_TYPE,
        "title": f"{len(docs)} draft estimates ready to review",
        "body": f"{client_name} · {len(docs)} properties ({numbers}) · drafted by Claude. Review them, then tap "
                "Send all to send one link.",
        "relatedId": docs[0]["id"],
        "createdAt": _now(),
        "isRead": False,
    })


def templates_details_field(key: str) -> Optional[str]:
    from app.services.estimate_templates import details_field
    return details_field(key)


def _check_mowing(tpl: Any, rows: list, discount: Any) -> None:
    """a mowing contract is priced per mow from its options; line items are
    one-time work billed with the first mow"""
    if tpl.key != "mowing":
        return
    if discount:
        raise AnchorDataError("A mowing estimate doesn't take a discount.")


def _external_doc_id(external_id: str) -> str:
    safe = re.sub(r"[^A-Za-z0-9_.-]", "_", external_id.strip())[:120]
    if not safe:
        raise AnchorDataError("external_id is empty.")
    return f"assistant-{safe}"


def _check_source_request(source_request_id: Optional[str]) -> None:
    if source_request_id:
        request = _get("requests", source_request_id)
        if request is None:
            raise AnchorDataError(f"No request with id {source_request_id!r}.")
        if _str(request.get("status")) == "converted":
            raise AnchorDataError("That request already has an estimate.")


def _draft_record(client: dict, client_id: str, template: str, services: Any, fall_cleanup: Any, mowing: Any,
                  discount: Any, notes: str, terms: Optional[str], deposit_percent: Any,
                  source_request_id: Optional[str], origin: Optional[str], property_id: Optional[str]) -> dict:
    """a checked draft, still without its id and number"""
    if origin == DIRECT_INVOICE_ORIGIN:
        if template != "standard":
            raise AnchorDataError("An invoice draft uses plain line items (the standard template).")
        if deposit_percent is not None:
            raise AnchorDataError("An invoice doesn't take a deposit.")
    try:
        tpl = get_template(template)
        details = tpl.build_details(mowing if tpl.key == "mowing" else fall_cleanup)
    except TemplateError as exc:
        raise _err(exc) from exc
    rows = _services_in(services)
    if tpl.key == "standard" and not rows:
        raise AnchorDataError("A standard estimate needs at least one line item.")
    _check_mowing(tpl, rows, discount)
    disc = _discount_in(discount)
    deposit = _deposit_in(tpl, deposit_percent)
    rows, place = _place(client, tpl.key, rows, property_id)
    total = _compute(tpl, rows, details, disc)

    now = _now()
    return {
        # Estimate.toMap() shape (frontend/lib/models/estimate.dart)
        "clientId": client_id.strip(),
        "services": rows,
        "total": total,
        "status": DRAFT_STATUS,
        "createdAt": now,
        "updatedAt": now,
        "convertedToInvoice": False,
        "convertedInvoiceId": None,
        "convertedAt": None,
        "isScheduled": False,
        "scheduledWorkId": None,
        "revisionNumber": 1,
        "changeRequestMessage": None,
        "changeRequestedAt": None,
        "resentAt": None,
        "originalVersion": None,
        "archived": False,
        "approvedByOwner": False,
        "ownerApprovalMethod": None,
        "ownerApprovalNote": None,
        "ownerApprovedAt": None,
        "notes": _clip(notes or ""),
        "terms": _clip(terms if terms is not None else tpl.default_terms(_company_name())),
        "depositPercent": deposit,
        "type": tpl.key,
        "fallCleanup": details if tpl.key == "fall_cleanup" else None,
        "springCleanup": details if tpl.key == "spring_cleanup" else None,
        "mowing": details if tpl.key == "mowing" else None,
        "secondVisitInvoiceId": None,
        "discount": disc,
        "createdBy": CREATED_BY_ASSISTANT,
        "sourceRequestId": source_request_id.strip() if source_request_id else None,
        "origin": origin,
        "groupId": None,
        **place,
    }


def create_estimate_draft(client_id: str, template: str = "standard", services: Any = None,
                          fall_cleanup: Any = None, discount: Any = None, notes: str = "",
                          terms: Optional[str] = None, deposit_percent: Any = None,
                          source_request_id: Optional[str] = None,
                          external_id: Optional[str] = None, origin: Optional[str] = None,
                          mowing: Any = None, property_id: Optional[str] = None) -> dict:
    from app.api.v1.routes.integrations import _create_once

    client = _client_or_error(client_id)
    record = _draft_record(client, client_id, template, services, fall_cleanup, mowing, discount, notes, terms,
                           deposit_percent, source_request_id, origin, property_id)
    _check_source_request(source_request_id)

    if external_id:
        doc_id = _external_doc_id(external_id)
        if _get("estimates", doc_id) is not None:
            return {"created": False, "estimate": data.get_estimate(doc_id)}
    else:
        doc_id = f"assistant-{uuid.uuid4().hex[:20]}"

    record |= {"id": doc_id, "estimateNumber": _next_estimate_number()}
    created = _create_once("estimates", doc_id, record)
    if created:
        try:
            _notify_owner(record, data._client_name(client), created=True)
        except Exception:  # the draft exists; a missing notification isn't worth failing over
            pass
    return {"created": created, "estimate": data.get_estimate(doc_id), "pricing": _pricing_note()}


def create_property_estimate_drafts(client_id: str, template: str, properties: Any, fall_cleanup: Any = None,
                                    mowing: Any = None, notes: str = "", terms: Optional[str] = None,
                                    source_request_id: Optional[str] = None,
                                    external_id: Optional[str] = None) -> dict:
    """one cleanup or mowing draft per property, quoted together: they share
    a groupId, so the owner sends them as one link the client signs once
    (EstimateService.createGroup in the app; quote_link_service)"""
    from app.api.v1.routes.integrations import _create_once
    from app.services.quote_link_service import MAX_GROUP

    if template == "standard":
        raise AnchorDataError("A standard estimate covers several properties by itself: use create_estimate_draft "
                              "with property_id on each line.")
    if not isinstance(properties, list) or not all(isinstance(p, dict) for p in properties):
        raise AnchorDataError("properties must be a list of {property_id, fall_cleanup or mowing, services?, "
                              "discount?}.")
    if not 2 <= len(properties) <= MAX_GROUP:
        raise AnchorDataError(f"Give 2 to {MAX_GROUP} properties; for one, use create_estimate_draft.")
    client = _client_or_error(client_id)
    field = "mowing" if template == "mowing" else "fall_cleanup"
    ids = [_str(p.get("property_id")) for p in properties]
    if not all(ids) or len(set(ids)) != len(ids):
        raise AnchorDataError("Each property needs its own property_id (get_client lists them), used once.")

    # check every property before writing any, so a mistake leaves nothing behind
    shared = {"fall_cleanup": fall_cleanup, "mowing": mowing}
    records = []
    for pid, row in zip(ids, properties):
        unknown = set(row) - {"property_id", field, "services", "discount"}
        if unknown:
            raise AnchorDataError(f"Unknown fields for property {pid}: {', '.join(sorted(unknown))}.")
        given = {k: None for k in shared} | {field: row.get(field) or shared[field]}
        try:
            record = _draft_record(client, client_id, template, row.get("services"), given["fall_cleanup"],
                                   given["mowing"], row.get("discount"), notes, terms, None, source_request_id,
                                   None, pid)
        except AnchorDataError as exc:
            raise AnchorDataError(f"Property {pid}: {exc}") from exc
        if template == "mowing" and not any(
                v is not None for v in record["mowing"]["frequencyPrices"].values()):
            raise AnchorDataError(f"Property {pid}: give a weekly or every-other-week price.")
        records.append(record)
    _check_source_request(source_request_id)

    # with external_id, a retry finds the same documents and fills in any missing
    base = _external_doc_id(external_id) if external_id else f"assistant-{uuid.uuid4().hex[:20]}"
    made = []
    for pid, record in zip(ids, records):
        doc_id = f"{base}-{re.sub(r'[^A-Za-z0-9_.-]', '_', pid)}"
        record |= {"id": doc_id, "groupId": base}
        if _get("estimates", doc_id) is None:
            record["estimateNumber"] = _next_estimate_number()
            if _create_once("estimates", doc_id, record):
                made.append(record)
    if made:
        try:
            _notify_owner_group(made, data._client_name(client))
        except Exception:  # the drafts exist; a missing notification isn't worth failing over
            pass
    return {"created": bool(made), "estimates": [data.get_estimate(r["id"]) for r in records],
            "pricing": _pricing_note()}


_UNSET: Any = object()


def update_estimate_draft(estimate_id: str, client_id: Any = _UNSET, template: Any = _UNSET,
                          services: Any = _UNSET, fall_cleanup: Any = _UNSET, discount: Any = _UNSET,
                          notes: Any = _UNSET, terms: Any = _UNSET, deposit_percent: Any = _UNSET,
                          source_request_id: Any = _UNSET, mowing: Any = _UNSET,
                          property_id: Any = _UNSET) -> dict:
    doc = _draft_or_error(estimate_id)
    changes: dict[str, Any] = {}
    if doc.get("origin") == DIRECT_INVOICE_ORIGIN:
        if template is not _UNSET and template != "standard":
            raise AnchorDataError("An invoice draft can't switch templates.")
        if deposit_percent not in (_UNSET, None):
            raise AnchorDataError("An invoice doesn't take a deposit.")

    if client_id is not _UNSET:
        _client_or_error(client_id)
        changes["clientId"] = client_id.strip()

    try:
        old_type = _str(doc.get("type")) or "standard"
        tpl = get_template(template if template is not _UNSET else old_type)
        switching = tpl.key != old_type
        if doc.get("groupId") and (switching or changes.get("clientId", doc.get("clientId")) != doc.get("clientId")):
            raise AnchorDataError("This draft is quoted together with other properties, so its client and template "
                                  "can't change. Delete it and make a new one instead.")
        given = mowing if tpl.key == "mowing" else fall_cleanup
        field = templates_details_field(tpl.key)
        if given is not _UNSET or switching:
            details = tpl.build_details(None if given is _UNSET else given,
                                        None if switching or not field else doc.get(field))
        else:
            details = doc.get(field) if field else None
    except TemplateError as exc:
        raise _err(exc) from exc

    rows = _services_in(services) if services is not _UNSET else (doc.get("services") or [])
    if tpl.key == "standard" and not rows:
        raise AnchorDataError("A standard estimate needs at least one line item.")
    if tpl.key == "mowing" and services is _UNSET and switching:
        rows = []
    new_client = "clientId" in changes and changes["clientId"] != _str(doc.get("clientId"))
    if new_client or switching or services is not _UNSET or property_id is not _UNSET:
        if new_client or (property_id is not _UNSET and services is _UNSET):
            rows = [templates.untag(r) for r in rows]  # the old client's, or being set for the whole draft
        keep = None if new_client else _str(doc.get("propertyId")) or None
        rows, place = _place(_client_or_error(changes.get("clientId") or _str(doc.get("clientId"))), tpl.key, rows,
                             property_id if property_id is not _UNSET else keep)
        changes.update(place)
    _check_mowing(tpl, rows, discount if discount is not _UNSET else (None if switching else doc.get("discount")))
    disc = _discount_in(discount) if discount is not _UNSET else doc.get("discount")
    if tpl.key == "mowing":
        disc = None
    if deposit_percent is not _UNSET:
        deposit = _deposit_in(tpl, deposit_percent)
    else:
        deposit = doc.get("depositPercent") if tpl.allows_deposit else None

    if terms is not _UNSET:
        changes["terms"] = _clip(terms or "")
    elif switching:
        # like the app's template picker: swap in the new template's default
        # terms unless the current terms were written by hand
        company = _company_name()
        current = _str(doc.get("terms"))
        if not current or current == get_template(old_type).default_terms(company):
            changes["terms"] = tpl.default_terms(company)
    if notes is not _UNSET:
        changes["notes"] = _clip(notes or "")
    if source_request_id is not _UNSET:
        if source_request_id and _get("requests", source_request_id) is None:
            raise AnchorDataError(f"No request with id {source_request_id!r}.")
        changes["sourceRequestId"] = source_request_id or None

    changes.update({
        "type": tpl.key,
        "fallCleanup": details if tpl.key == "fall_cleanup" else None,
        "springCleanup": details if tpl.key == "spring_cleanup" else None,
        "mowing": details if tpl.key == "mowing" else None,
        "services": rows,
        "discount": disc,
        "depositPercent": deposit,
        "total": _compute(tpl, rows, details, disc),
        "updatedAt": _now(),
    })
    FirestoreRepository("estimates").update(estimate_id.strip(), changes)
    return data.get_estimate(estimate_id) | {"pricing": _pricing_note()}


def delete_estimate_draft(estimate_id: str) -> dict:
    doc = _draft_or_error(estimate_id)
    repo = FirestoreRepository("estimates")
    doc_id = estimate_id.strip()
    if repo.db is None:
        FirestoreRepository._memory_store["estimates"].pop(doc_id, None)
    else:
        repo.db.collection("estimates").document(doc_id).delete()
    # its staff notes go with it
    notes_repo = FirestoreRepository("internal_notes")
    for note in data._where("internal_notes", "entityId", doc_id):
        if _str(note.get("entityType")) == "estimate":
            if notes_repo.db is None:
                FirestoreRepository._memory_store["internal_notes"].pop(note["id"], None)
            else:
                notes_repo.db.collection("internal_notes").document(note["id"]).delete()
    return {"deleted": True, "estimateNumber": _str(doc.get("estimateNumber"))}
