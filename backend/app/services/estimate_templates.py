"""Estimate templates for assistant-drafted estimates.

A template decides what an estimate's type-specific fields look like and how
its subtotal is computed. Every template shares the rest: EST numbering,
line items ("services"), discount, notes, terms, the draft → send flow, and
invoicing. The Flutter side mirrors this in models/estimate_template.dart
(the picker) and models/fall_cleanup.dart (the Fall Cleanup option list).

To add a template (mulch, mowing, ...):
  1. add a class here and register it in TEMPLATES;
  2. add its entry, form section and PDF section in the app.
A template with no options of its own (just line items) needs only a
`StandardLikeTemplate(key=..., name=...)` entry here and the app entry.

Online quotes (quote_link_service.py, the client's no-login quote page) are
driven entirely by three methods every template has:
  - public_groups(details): the choices the client makes on the page, each
    {key, title, mode: one|many, required, options: [{key, name,
    description, price, note}]} (an empty list = nothing to pick);
  - selection_from_public(picks, details): the client's picks, validated,
    in this template's own stored shape;
  - policy_document_id: a legal_documents id the client must read and
    agree to before approving, or None.
A new template (mowing, with its own policy) only needs those, so its quote
page works with no change to the page itself.

Math mirrors the app exactly (EstimateService._totalFor,
EstimateDiscount.amountFor, FallCleanupDetails.knownTotal), so a draft
renders with the same total the app would compute.
"""

from __future__ import annotations

import math
from dataclasses import dataclass
from typing import Any, Optional

MAX_PRICE = 1_000_000


class TemplateError(ValueError):
    """caller-facing validation error"""


def round_half_up_cents(amount: float) -> int:
    """Dart's double.round() rounds half away from zero; Python's round()
    doesn't, so cents are computed this way to match the app to the penny"""
    scaled = amount * 100
    return int(math.floor(abs(scaled) + 0.5)) * (1 if scaled >= 0 else -1)


# ---------- cash discount (CashDiscount in models/cash_discount.dart) ----------
# Prices are CASH prices; the regular (card) price is cash / (1 - pct). Each
# estimate/invoice stamps the owner's `cashDiscountPercent` when created
# (None = plain prices). Keep this equal to the Dart and quote.html copies.


def cash_discount_on(percent: Any) -> bool:
    return isinstance(percent, (int, float)) and 0 < float(percent) < 50


def regular_price(cash: float, percent: Any) -> float:
    """the regular price for a cash price, to the cent, half up (negative
    lines scale the same way)"""
    if not cash_discount_on(percent):
        return cash
    value = cash / (1 - float(percent) / 100)
    cents = round_half_up_cents(abs(value))
    return (-cents if value < 0 else cents) / 100


def cash_discount_note(total: Optional[float], percent: Any, *, per_mow: bool = False, one_time: float = 0,
                       regular_sum: Optional[float] = None) -> str:
    """the one line under a total; mirrors CashDiscount.note (the dollar
    figure is required, see there) and cashNote in quote.html"""
    if not cash_discount_on(percent) or (total is not None and total <= 0):
        return ""
    start = f"Prices include our {_trim_number(float(percent))}% cash discount (any payment except card)."
    if total is None:
        return f"{start} The regular price by card shows once you pick your options."
    card = f"${regular_price(total, percent) if regular_sum is None else regular_sum:,.2f}"
    if not per_mow:
        return f"{start} Regular total by card: {card}."
    once = f", plus ${regular_price(one_time, percent):,.2f} for one-time work" if one_time > 0 else ""
    return f"{start} Regular price by card: {card} per mow{once}."


def owner_cash_discount(owner: Optional[dict]) -> Optional[float]:
    """the percent to stamp on an estimate/invoice made now"""
    pct = (owner or {}).get("cash_discount_percent")
    return float(pct) if cash_discount_on(pct) else None


def price_or_error(value: Any, label: str, allow_none: bool = False) -> Optional[float]:
    if value is None:
        if allow_none:
            return None
        raise TemplateError(f"{label} needs a price.")
    if isinstance(value, bool) or not isinstance(value, (int, float)) or math.isnan(value):
        raise TemplateError(f"{label}: price must be a number.")
    if value < 0:
        raise TemplateError(f"{label}: price can't be negative.")
    if value > MAX_PRICE:
        raise TemplateError(f"{label}: price is too large.")
    return round_half_up_cents(float(value)) / 100


def discount_amount(discount: Optional[dict], subtotal: float) -> float:
    """EstimateDiscount.amountFor: rounded to the cent, never more than the subtotal"""
    if not discount:
        return 0.0
    value = float(discount.get("value") or 0)
    if subtotal <= 0 or value <= 0:
        return 0.0
    raw = subtotal * value / 100 if discount.get("type") == "percent" else value
    cents = round_half_up_cents(raw)
    cap = round_half_up_cents(subtotal)
    return min(cents, cap) / 100


def services_sum(services: list[dict]) -> float:
    return sum(float(s.get("price") or 0) for s in services)


# ---------- templates ----------

@dataclass(frozen=True)
class StandardLikeTemplate:
    """line items only; the subtotal is their sum"""
    key: str
    name: str
    description: str = "Line items (services) with prices; the total is their sum."
    allows_deposit: bool = True

    def describe(self) -> dict:
        return {"key": self.key, "name": self.name, "description": self.description,
                "options": None, "detailsField": None}

    def build_details(self, details: Optional[dict], existing: Optional[dict] = None) -> Optional[dict]:
        if details:
            raise TemplateError(f"The {self.name} template takes no template-specific details.")
        return None

    def subtotal(self, services: list[dict], details: Optional[dict]) -> float:
        return services_sum(services)

    def has_subtotal(self, details: Optional[dict]) -> bool:
        return True

    def default_terms(self, company_name: str) -> str:
        return ""

    policy_document_id: Optional[str] = None

    def public_groups(self, details: Optional[dict]) -> list[dict]:
        return []

    def public_picks(self, details: Optional[dict]) -> dict:
        return {}

    def selection_from_public(self, picks: Any, details: Optional[dict]) -> Optional[dict]:
        return None

    def with_selection(self, details: Optional[dict], selection: Optional[dict]) -> Optional[dict]:
        return details


# Fall Cleanup's option list. MUST match frontend/lib/models/fall_cleanup.dart
# (FallCleanupCatalog) — the keys are stored on estimates and the client's
# approval is validated against them in firestore.rules.
# backend/tests/test_estimate_templates.py checks the two stay in sync.
FALL_CLEANUP_PACKAGES = {"essential": None, "premium": None, "both": None}
FALL_CLEANUP_DISPOSALS = {"woods_curb": 0.0, "bag_leave": 50.0, "haul_away": 75.0}
FALL_CLEANUP_EXTRAS = {"gutter_cleaning": None, "aeration_overseeding": None,
                       "hardscape_weed_removal": None, "asap_service": None}
FALL_CLEANUP_NAMES = {
    "essential": "Essential", "premium": "Premium", "both": "Both (Two Visits)",
    "woods_curb": "Blow to Woods or Curb", "bag_leave": "Bag & Leave On-Site", "haul_away": "Full Haul-Away",
    "gutter_cleaning": "Gutter Cleaning", "aeration_overseeding": "Aeration & Overseeding",
    "hardscape_weed_removal": "Hardscape Weed Removal", "asap_service": "ASAP Service",
}
FALL_CLEANUP_POLICY_URL = "rplandscaping.org/fall2026policy"
# the client-facing copy for each option (FallCleanupCatalog descriptions;
# the same test checks these match the app)
FALL_CLEANUP_DESCRIPTIONS = {
    "essential": (
        "A single pass with blowers across primary lawn areas and garden beds. "
        "A small amount of stray leaf debris may remain in low-visibility beds "
        "or sections of the lawn. Walkways, steps, and driveway will be cleared "
        "of leaves as well."),
    "premium": (
        "A full-service cleanup. We rake and vacuum garden beds, clear all hard "
        "surfaces and lawn areas, and perform a final detailed cleanup pass. "
        "Includes a final lawn cut at the proper height to prevent winter mold "
        "and encourage healthy spring growth, along with string trimming, edge "
        "detailing, and blowing off all hardscapes."),
    "both": (
        "Designed for properties with late-dropping trees like oaks. The first "
        "visit in late October provides essential maintenance to keep the "
        "property tidy. The second visit in late autumn is a full premium "
        "cleanup to prepare your lawn for winter."),
    "woods_curb": "Included in base pricing (where allowed by local ordinance).",
    "bag_leave": "Leaves are bagged and left at designated areas on your property.",
    "haul_away": "We remove all leaf debris from the property.",
    "gutter_cleaning": (
        "Remove all leaves and debris from gutters to ensure proper drainage "
        "throughout the winter."),
    "aeration_overseeding": (
        "Poke small holes in the lawn to loosen soil and plant new seed for a "
        "healthy lawn in the spring."),
    "hardscape_weed_removal": (
        "Remove weeds and grass from cracks in hardscapes such as driveways, "
        "patios, and walkways. After removal, torch the dirt to kill roots and "
        "slow regrowth."),
    "asap_service": (
        "If booking late in the season, paying this additional fee will have "
        "our team work overtime in order to fit in your cleanup as soon as "
        "possible."),
}


# Spring Cleanup's option list, same shape as fall's. MUST match
# frontend/lib/models/fall_cleanup.dart (SpringCleanupCatalog); the same test
# checks it.
SPRING_CLEANUP_PACKAGES = {"essential": None, "premium": None}
SPRING_CLEANUP_DISPOSALS = {"woods_curb": 0.0, "bag_leave": None, "haul_away": None}
SPRING_CLEANUP_EXTRAS = {"first_mow": None, "bed_edging": None, "mulch_installation": None,
                         "shrub_pruning": None, "dethatching": None, "overseeding": None,
                         "gutter_cleaning": None, "hardscape_weed_removal": None, "asap_service": None}
SPRING_CLEANUP_NAMES = {
    "essential": "Essential", "premium": "Premium",
    "woods_curb": "Blow to Woods or Curb", "bag_leave": "Bag & Leave On-Site", "haul_away": "Full Haul-Away",
    "first_mow": "First Mow of the Season", "bed_edging": "Bed Edging",
    "mulch_installation": "Mulch Installation", "shrub_pruning": "Shrub Pruning & Hedge Trim",
    "dethatching": "Dethatching", "overseeding": "Overseeding", "gutter_cleaning": "Gutter Cleaning",
    "hardscape_weed_removal": "Hardscape Weed Removal", "asap_service": "ASAP Service",
}
SPRING_CLEANUP_POLICY_URL = "rplandscaping.org/spring2027policy"
SPRING_CLEANUP_DESCRIPTIONS = {
    "essential": (
        "A quick reset after winter. We blow leaves, sticks, and pine needles "
        "off the lawn and hard surfaces and out of the beds to the best of our "
        "ability, and pick up sticks and small branches. A little debris may "
        "remain deep in low-visibility beds."),
    "premium": (
        "A full spring cleanup. Everything in Essential, plus garden beds "
        "cleaned out by hand (raked and vacuumed), last year's perennials and "
        "ornamental grasses cut back, the lawn lightly raked to lift matted "
        "grass and snow mold, and a final detail pass on beds, lawn, walkways, "
        "driveway, and street."),
    "woods_curb": "Included in base pricing (where allowed by local ordinance).",
    "bag_leave": "Debris is bagged and left at designated areas on your property.",
    "haul_away": "We remove all debris from the property.",
    "first_mow": (
        "The first mow of the year, with string trimming, edging, and blowing "
        "off hard surfaces."),
    "bed_edging": "A fresh, crisp spade edge cut along your garden beds.",
    "mulch_installation": (
        "Fresh mulch spread in your garden beds, priced by the amount your "
        "beds need."),
    "shrub_pruning": "Shape and trim shrubs and hedges for clean spring growth.",
    "dethatching": (
        "Rake out the layer of dead grass that builds up over winter so air, "
        "water, and nutrients reach the soil."),
    "overseeding": "Spread new grass seed over thin or bare areas to thicken the lawn.",
    "gutter_cleaning": (
        "Remove leaves and debris left in the gutters over winter so spring "
        "rain drains properly."),
    "hardscape_weed_removal": FALL_CLEANUP_DESCRIPTIONS["hardscape_weed_removal"],
    "asap_service": FALL_CLEANUP_DESCRIPTIONS["asap_service"],
}


class CleanupCatalog:
    """one season's cleanup menu (CleanupSeason in the app)"""

    def __init__(self, *, key: str, field: str, name: str, packages: dict, disposals: dict, extras: dict,
                 names: dict, descriptions: dict, policy_document_id: str, two_visit_key: Optional[str],
                 disposal_label: str, disposal_heading: str, disposal_noun: str, terms) -> None:
        self.key, self.field, self.name = key, field, name
        self.packages, self.disposals, self.extras = packages, disposals, extras
        self.names, self.descriptions = names, descriptions
        self.policy_document_id, self.two_visit_key = policy_document_id, two_visit_key
        self.disposal_label, self.disposal_heading, self.disposal_noun = disposal_label, disposal_heading, disposal_noun
        self.terms = terms


def _fall_terms(company_name: str) -> str:
    """FallCleanupCatalog.defaultTerms"""
    business = f"the {company_name.strip()}" if company_name.strip() else "our"
    return ("Payment is due upon completion of service. For two-visit packages, "
            "50% is billed after each visit. Invoices unpaid after 72 hours incur a "
            "one-time 10% late fee. By approving this estimate, you agree to "
            f"{business} Fall Cleanup Policy (2026), which is provided with this "
            f"estimate and can also be found at {FALL_CLEANUP_POLICY_URL}.")


def _spring_terms(company_name: str) -> str:
    """SpringCleanupCatalog.defaultTerms"""
    business = f"the {company_name.strip()}" if company_name.strip() else "our"
    return ("Payment is due within 7 days of the invoice. Invoices unpaid after "
            "7 days, without a payment arrangement made ahead of time, incur a "
            "one-time 10% late fee. By approving this estimate, you agree to "
            f"{business} Spring Cleanup Policy (2027), which is provided with this "
            f"estimate and can also be found at {SPRING_CLEANUP_POLICY_URL}.")


FALL_CLEANUP = CleanupCatalog(
    key="fall_cleanup", field="fallCleanup", name="Fall Cleanup",
    packages=FALL_CLEANUP_PACKAGES, disposals=FALL_CLEANUP_DISPOSALS, extras=FALL_CLEANUP_EXTRAS,
    names=FALL_CLEANUP_NAMES, descriptions=FALL_CLEANUP_DESCRIPTIONS,
    policy_document_id="fall_cleanup_policy", two_visit_key="both",
    disposal_label="Leaf Disposal", disposal_heading="Leaf Removal & Disposal", disposal_noun="leaves",
    terms=_fall_terms)
SPRING_CLEANUP = CleanupCatalog(
    key="spring_cleanup", field="springCleanup", name="Spring Cleanup",
    packages=SPRING_CLEANUP_PACKAGES, disposals=SPRING_CLEANUP_DISPOSALS, extras=SPRING_CLEANUP_EXTRAS,
    names=SPRING_CLEANUP_NAMES, descriptions=SPRING_CLEANUP_DESCRIPTIONS,
    policy_document_id="spring_cleanup_policy", two_visit_key=None,
    disposal_label="Debris Disposal", disposal_heading="Debris Removal & Disposal", disposal_noun="debris",
    terms=_spring_terms)
CLEANUPS = {c.key: c for c in (FALL_CLEANUP, SPRING_CLEANUP)}


class CleanupTemplate:
    """Fall or Spring Cleanup: a package, a disposal choice and extras"""
    allows_deposit = False  # the app never takes a deposit on a cleanup

    def __init__(self, catalog: CleanupCatalog) -> None:
        self.c = catalog
        self.key, self.name = catalog.key, catalog.name
        self.policy_document_id = catalog.policy_document_id

    def public_groups(self, details: Optional[dict]) -> list[dict]:
        details = details or {}

        def options(catalog: dict, prices: Optional[dict]) -> list[dict]:
            prices = prices or {}
            return [{"key": k, "name": self.c.names[k], "description": self.c.descriptions[k],
                     "price": prices.get(k), "note": ("Billed 50% after each visit." if k == self.c.two_visit_key else "")}
                    for k in catalog]

        extras = options(self.c.extras, details.get("extraPrices"))
        groups = [
            {"key": "package", "title": "Choose your cleanup", "mode": "one", "required": True,
             "options": options(self.c.packages, details.get("packagePrices"))},
            {"key": "disposal", "title": f"What should we do with the {self.c.disposal_noun}?", "mode": "one", "required": True,
             "options": options(self.c.disposals, details.get("disposalPrices"))},
        ]
        priced = [o for o in extras if o["price"] is not None]
        unpriced = [o | {"priceText": "Quote later"} for o in extras if o["price"] is None]
        if priced:
            groups.append({"key": "extras", "title": "Add-ons (optional)", "mode": "many", "required": False,
                           "options": priced})
        # an extra with no price yet: the client can only say they're
        # interested (stored with the picked extras, priced on request and
        # never in the total), like mowing's seasonal services
        if unpriced:
            groups.append({"key": "interested", "title": "Interested in anything else? (optional)", "mode": "many",
                           "required": False, "interestOnly": True,
                           "note": "No commitment. We'll reach out with a price.", "options": unpriced})
        return groups

    def _unpriced_extras(self, details: Optional[dict]) -> set:
        prices = (details or {}).get("extraPrices") or {}
        return {k for k in self.c.extras if prices.get(k) is None}

    def public_picks(self, details: Optional[dict]) -> dict:
        """the stored selection in the page's {group: key | [keys]} shape"""
        selection = (details or {}).get("selection") or {}
        unpriced = self._unpriced_extras(details)
        picked = list(selection.get("extras") or [])
        return {"package": selection.get("package"), "disposal": selection.get("disposal"),
                "extras": [e for e in picked if e not in unpriced],
                "interested": [e for e in picked if e in unpriced]}

    def selection_from_public(self, picks: Any, details: Optional[dict]) -> dict:
        if not isinstance(picks, dict):
            raise TemplateError("Pick your options first.")
        package, disposal = picks.get("package"), picks.get("disposal")
        extras = picks.get("extras") or []
        interested = picks.get("interested") or []
        if not isinstance(extras, list) or not isinstance(interested, list):
            raise TemplateError("Unknown add-on.")
        unpriced = self._unpriced_extras(details)
        if any(e in unpriced for e in extras) or any(e not in unpriced for e in interested):
            raise TemplateError("Prices changed. Reload the page to see the latest quote.")
        extras = extras + interested
        if package not in self.c.packages:
            raise TemplateError("Choose a cleanup package.")
        if disposal not in self.c.disposals:
            raise TemplateError(f"Choose what we should do with the {self.c.disposal_noun}.")
        if not isinstance(extras, list) or any(e not in self.c.extras for e in extras):
            raise TemplateError("Unknown add-on.")
        return {"package": package, "disposal": disposal,
                "extras": [e for e in self.c.extras if e in extras]}

    def with_selection(self, details: Optional[dict], selection: Optional[dict]) -> dict:
        return {**(details or {}), "selection": selection or {"package": None, "disposal": None, "extras": []}}

    def describe(self) -> dict:
        def opts(defaults: dict) -> list[dict]:
            return [{"key": k, "name": self.c.names[k], "defaultPrice": v} for k, v in defaults.items()]
        return {
            "key": self.key,
            "name": self.name,
            "description": (
                "A menu the client picks from: one package, one disposal choice, and any extras, "
                "each with its own price (null = 'Upon Request'). services[] holds optional "
                "'Additional Work' rows. "
                + ("'both' is billed 50/50 over two visits. " if self.c.two_visit_key else "")
                + "Pre-select options "
                "with selection if the owner already knows what the client wants; otherwise leave it "
                "empty and the client picks when approving. No deposit. A discount applies to whatever "
                "the client picks."),
            "options": {
                "packages": opts(self.c.packages),
                "disposals": opts(self.c.disposals),
                "extras": opts(self.c.extras),
            },
            "detailsField": {
                "package_prices": "{package key: price or null}",
                "disposal_prices": "{disposal key: price or null}",
                "extra_prices": "{extra key: price or null}",
                "selection": "{package: key or null, disposal: key or null, extras: [keys]}",
                "note": "Any price you leave out keeps its current value (season default on a new draft).",
            },
        }

    @staticmethod
    def _prices(given: Any, catalog: dict, current: Optional[dict], label: str) -> dict:
        base = dict(current) if current is not None else dict(catalog)
        if given is None:
            return base
        if not isinstance(given, dict):
            raise TemplateError(f"{label} must be an object of option key → price.")
        for key, price in given.items():
            if key not in catalog:
                raise TemplateError(f"Unknown {label} key {key!r}. Valid: {', '.join(catalog)}.")
            base[key] = price_or_error(price, f"{label} {key}", allow_none=True)
        return base

    def build_details(self, details: Optional[dict], existing: Optional[dict] = None) -> dict:
        details = details or {}
        if not isinstance(details, dict):
            raise TemplateError(f"{self.key} must be an object.")
        unknown = set(details) - {"package_prices", "disposal_prices", "extra_prices", "selection"}
        if unknown:
            raise TemplateError(f"Unknown {self.key} fields: {', '.join(sorted(unknown))}.")
        existing = existing or {}
        package_prices = self._prices(details.get("package_prices"), self.c.packages,
                                      existing.get("packagePrices"), "package")
        disposal_prices = self._prices(details.get("disposal_prices"), self.c.disposals,
                                       existing.get("disposalPrices"), "disposal")
        extra_prices = self._prices(details.get("extra_prices"), self.c.extras,
                                    existing.get("extraPrices"), "extra")

        selection = existing.get("selection") or {"package": None, "disposal": None, "extras": []}
        if "selection" in details:
            given = details["selection"] or {}
            if not isinstance(given, dict):
                raise TemplateError("selection must be an object.")
            package, disposal = given.get("package"), given.get("disposal")
            extras = given.get("extras") or []
            if package is not None and package not in self.c.packages:
                raise TemplateError(f"Unknown package {package!r}.")
            if disposal is not None and disposal not in self.c.disposals:
                raise TemplateError(f"Unknown disposal {disposal!r}.")
            if not isinstance(extras, list) or any(e not in self.c.extras for e in extras):
                raise TemplateError(f"extras must be a list of: {', '.join(self.c.extras)}.")
            selection = {"package": package, "disposal": disposal,
                         "extras": [e for e in self.c.extras if e in extras]}

        return {"packagePrices": package_prices, "disposalPrices": disposal_prices,
                "extraPrices": extra_prices, "selection": selection}

    def subtotal(self, services: list[dict], details: Optional[dict]) -> float:
        """FallCleanupDetails.knownTotal: selected priced options + additional work"""
        details = details or {}
        selection = details.get("selection") or {}
        total = 0.0
        package = selection.get("package")
        if package in self.c.packages:
            total += (details.get("packagePrices") or {}).get(package) or 0
        disposal = selection.get("disposal")
        if disposal in self.c.disposals:
            total += (details.get("disposalPrices") or {}).get(disposal) or 0
        for extra in self.c.extras:
            if extra in (selection.get("extras") or []):
                total += (details.get("extraPrices") or {}).get(extra) or 0
        return total + services_sum(services)

    def has_subtotal(self, details: Optional[dict]) -> bool:
        """a flat discount is only checked against a total once a package is
        picked (the app's _discountCap)"""
        return ((details or {}).get("selection") or {}).get("package") in self.c.packages

    def default_terms(self, company_name: str) -> str:
        return self.c.terms(company_name)


# Mowing's option list. MUST match frontend/lib/models/mowing.dart
# (MowingCatalog); backend/tests/test_estimate_templates.py checks it.
# A mowing estimate is priced per mow: the picked frequency's price plus the
# picked per-mow add-ons. Seasonal services are only marked "interested";
# they're quoted and billed on their own later, never part of the total.
MOWING_FREQUENCIES = {"weekly": None, "biweekly": None}
MOWING_ADD_ONS = {"bagging": None, "bed_weeding": None}
MOWING_SEASONAL = {"spring_cleanup": None, "fertilizer": None, "bed_edging": None,
                   "hedge_trimming": None, "fall_cleanup": None}
MOWING_NAMES = {
    "weekly": "Weekly", "biweekly": "Every Other Week",
    "bagging": "Bag & Haul Clippings", "bed_weeding": "Bed Weeding",
    "spring_cleanup": "Spring Cleanup", "fertilizer": "Fertilizer & Weed Control",
    "bed_edging": "Bed Edging", "hedge_trimming": "Hedge Trimming", "fall_cleanup": "Fall Cleanup",
}
MOWING_DESCRIPTIONS = {
    "weekly": "We mow once a week all season. Best for most lawns in spring and early summer.",
    "biweekly": "We mow every other week. Best for slower-growing or lower-traffic lawns.",
    "bagging": ("We bag the clippings and take them away instead of mulching them back into "
                "the lawn."),
    "bed_weeding": "We pull the weeds in your garden beds on every visit.",
    "spring_cleanup": ("Clear out leaves, sticks and winter debris from the lawn and beds to start "
                       "the season clean."),
    "fertilizer": "A seasonal program to feed the lawn and keep weeds down.",
    "bed_edging": "Cut a clean, crisp edge around your garden beds.",
    "hedge_trimming": "Shape and trim your hedges and shrubs so they look neat and healthy.",
    "fall_cleanup": "Clear the leaves from your lawn and beds before winter.",
}
# when the owner hears who's interested in each seasonal service (month, day)
MOWING_SEASONAL_REMINDERS = {"spring_cleanup": (3, 1), "fertilizer": (3, 15), "bed_edging": (4, 1),
                             "hedge_trimming": (6, 1), "fall_cleanup": (9, 1)}
MOWING_DEFAULT_SEASON = ((4, 15), (10, 31))
MOWING_POLICY_URL = "rplandscaping.org/mowing2027policy"


def _iso_date(value: Any, label: str) -> str:
    from datetime import date
    if not isinstance(value, str):
        raise TemplateError(f"{label} must be a date (YYYY-MM-DD).")
    try:
        return date.fromisoformat(value.strip()[:10]).isoformat()
    except ValueError as exc:
        raise TemplateError(f"{label} must be a date (YYYY-MM-DD).") from exc


def mowing_default_season(today=None) -> tuple[str, str]:
    """the next season that hasn't ended yet"""
    from datetime import date
    today = today or date.today()
    (sm, sd), (em, ed) = MOWING_DEFAULT_SEASON
    year = today.year if today <= date(today.year, em, ed) else today.year + 1
    return date(year, sm, sd).isoformat(), date(year, em, ed).isoformat()


def mowing_season_text(details: Optional[dict]) -> str:
    from datetime import date
    details = details or {}
    try:
        start, end = date.fromisoformat(details["seasonStart"]), date.fromisoformat(details["seasonEnd"])
    except (KeyError, TypeError, ValueError):
        return ""
    if start.year == end.year:
        return f"{start:%B} {start.day} to {end:%B} {end.day}, {end.year}"
    return f"{start:%B} {start.day}, {start.year} to {end:%B} {end.day}, {end.year}"


def mowing_per_mow(details: Optional[dict], frequency: Optional[str] = None) -> float:
    """one mow's price: the frequency's price plus the picked, priced add-ons"""
    details = details or {}
    selection = details.get("selection") or {}
    freq = frequency or selection.get("frequency")
    total = float((details.get("frequencyPrices") or {}).get(freq) or 0) if freq in MOWING_FREQUENCIES else 0.0
    prices = details.get("addOnPrices") or {}
    for key in MOWING_ADD_ONS:
        if key in (selection.get("addOns") or []) and prices.get(key) is not None:
            total += float(prices[key])
    return total


class MowingTemplate:
    key = "mowing"
    name = "Mowing"
    allows_deposit = False
    policy_document_id = "mowing_policy"

    def public_groups(self, details: Optional[dict]) -> list[dict]:
        details = details or {}
        freq_prices = details.get("frequencyPrices") or {}
        add_prices = details.get("addOnPrices") or {}
        seasonal_prices = details.get("seasonalPrices") or {}

        def option(key: str, price: Any, note: str, price_text: str = "") -> dict:
            out = {"key": key, "name": MOWING_NAMES[key], "description": MOWING_DESCRIPTIONS[key],
                   "price": price, "note": note}
            if price_text:
                out["priceText"] = price_text
            return out

        return [
            {"key": "frequency", "title": "How often should we mow?", "mode": "one", "required": True,
             "options": [option(k, freq_prices[k], "Per mow") for k in MOWING_FREQUENCIES
                         if freq_prices.get(k) is not None]},
            {"key": "addOns", "title": "Add to every mow (optional)", "mode": "many", "required": False,
             "options": [option(k, add_prices.get(k), "Added to each mow" if add_prices.get(k) is not None
                                else "We'll price this with you before we add it.")
                         for k in MOWING_ADD_ONS]},
            {"key": "interested", "title": "Interested in anything else this year? (optional)", "mode": "many",
             "required": False, "interestOnly": True,
             "note": "No commitment. We'll reach out with a price when the time of year comes.",
             "options": [option(k, seasonal_prices.get(k), "Quoted and billed on its own.",
                                f"From ${float(seasonal_prices[k]):,.2f}" if seasonal_prices.get(k) is not None
                                else "Quote later")
                         for k in MOWING_SEASONAL]},
        ]

    def public_picks(self, details: Optional[dict]) -> dict:
        selection = (details or {}).get("selection") or {}
        return {"frequency": selection.get("frequency"), "addOns": list(selection.get("addOns") or []),
                "interested": list(selection.get("interested") or [])}

    def public_info(self, details: Optional[dict]) -> dict:
        season = mowing_season_text(details)
        return {
            "totalLabel": "Per mow",
            "linesOneTime": True,
            "linesTitle": "One-time work (billed with your first mow)",
            "totalNote": ((f"Your season: {season}. " if season else "")
                          + "Billed after each mow. Your last mow of the season is free when you stay "
                            "with us the whole season."),
        }

    def _check_selection(self, given: Any, details: Optional[dict], strict: bool) -> dict:
        if not isinstance(given, dict):
            raise TemplateError("Pick your options first.")
        details = details or {}
        frequency = given.get("frequency")
        add_ons = given.get("addOns") or []
        interested = given.get("interested") or []
        offered = {k for k, v in (details.get("frequencyPrices") or {}).items() if v is not None}
        if frequency is None:
            if strict:
                raise TemplateError("Choose how often we should mow.")
        elif frequency not in MOWING_FREQUENCIES or (strict and frequency not in offered):
            raise TemplateError("Choose how often we should mow.")
        if not isinstance(add_ons, list) or any(a not in MOWING_ADD_ONS for a in add_ons):
            raise TemplateError("Unknown add-on.")
        if not isinstance(interested, list) or any(i not in MOWING_SEASONAL for i in interested):
            raise TemplateError("Unknown service.")
        return {"frequency": frequency, "addOns": [k for k in MOWING_ADD_ONS if k in add_ons],
                "interested": [k for k in MOWING_SEASONAL if k in interested]}

    def selection_from_public(self, picks: Any, details: Optional[dict]) -> dict:
        return self._check_selection(picks, details, strict=True)

    def with_selection(self, details: Optional[dict], selection: Optional[dict]) -> dict:
        return {**(details or {}),
                "selection": selection or {"frequency": None, "addOns": [], "interested": []}}

    def describe(self) -> dict:
        def opts(catalog: dict) -> list[dict]:
            return [{"key": k, "name": MOWING_NAMES[k], "defaultPrice": v} for k, v in catalog.items()]
        start, end = mowing_default_season()
        return {
            "key": self.key,
            "name": self.name,
            "description": (
                "A full-season mowing contract priced PER MOW. The client picks weekly or every other week "
                "(only frequencies with a price are offered), any per-mow add-ons (a null price = "
                "'we'll price it with you', not added to the total), and can mark interest in seasonal "
                "services, which are never part of the total. Every visit includes mowing, trimming, "
                "edging and blowing off hardscapes. Billed after each mow; the last mow of the season is "
                "free for a full season. No line items, no discount, no deposit. "
                f"Season defaults to {start} to {end}."),
            "options": {"frequencies": opts(MOWING_FREQUENCIES), "addOns": opts(MOWING_ADD_ONS),
                        "seasonal": opts(MOWING_SEASONAL)},
            "detailsField": {
                "frequency_prices": "{weekly|biweekly: price per mow or null (not offered)}",
                "add_on_prices": "{add-on key: price per mow or null (priced later)}",
                "seasonal_prices": "{seasonal key: starting price or null (quote later)}",
                "season_start": "YYYY-MM-DD", "season_end": "YYYY-MM-DD",
                "selection": "{frequency: key or null, addOns: [keys], interested: [keys]}",
                "note": "Any field you leave out keeps its current value.",
            },
        }

    def build_details(self, details: Optional[dict], existing: Optional[dict] = None) -> dict:
        details = details or {}
        if not isinstance(details, dict):
            raise TemplateError("mowing must be an object.")
        unknown = set(details) - {"frequency_prices", "add_on_prices", "seasonal_prices", "season_start",
                                  "season_end", "selection"}
        if unknown:
            raise TemplateError(f"Unknown mowing fields: {', '.join(sorted(unknown))}.")
        existing = existing or {}
        prices = CleanupTemplate._prices
        freq = prices(details.get("frequency_prices"), MOWING_FREQUENCIES, existing.get("frequencyPrices"),
                      "frequency")
        add_ons = prices(details.get("add_on_prices"), MOWING_ADD_ONS, existing.get("addOnPrices"), "add-on")
        seasonal = prices(details.get("seasonal_prices"), MOWING_SEASONAL, existing.get("seasonalPrices"),
                          "seasonal")
        default_start, default_end = mowing_default_season()
        start = _iso_date(details["season_start"], "season_start") if "season_start" in details \
            else existing.get("seasonStart") or default_start
        end = _iso_date(details["season_end"], "season_end") if "season_end" in details \
            else existing.get("seasonEnd") or default_end
        if end <= start:
            raise TemplateError("The season has to end after it starts.")
        out = {"frequencyPrices": freq, "addOnPrices": add_ons, "seasonalPrices": seasonal,
               "seasonStart": start, "seasonEnd": end}
        selection = existing.get("selection") or {"frequency": None, "addOns": [], "interested": []}
        if "selection" in details:
            selection = self._check_selection(details["selection"] or {}, out, strict=False)
        out["selection"] = selection
        return out

    def subtotal(self, services: list[dict], details: Optional[dict]) -> float:
        # the per-mow price. Line items ("One-Time Work") are billed once, with
        # the first mow, and shown next to the per-mow price, never in it.
        return mowing_per_mow(details)

    def has_subtotal(self, details: Optional[dict]) -> bool:
        return ((details or {}).get("selection") or {}).get("frequency") in MOWING_FREQUENCIES

    def default_terms(self, company_name: str) -> str:
        """MowingCatalog.defaultTerms"""
        business = f"the {company_name.strip()}" if company_name.strip() else "our"
        return ("This is a full-season agreement, priced per mow. Each mow is billed after it's done, and the "
                "last mow of the season is free when you stay with us the whole season. Invoices unpaid after "
                "7 days, without a payment arrangement made ahead of time, incur a one-time 10% late fee. "
                f"By approving this estimate, you agree to {business} Lawn Mowing Policy (2027), which is "
                f"provided with this estimate and can also be found at {MOWING_POLICY_URL}.")


def _trim_number(value: float) -> str:
    return str(int(value)) if float(value).is_integer() else f"{value:g}"


def discount_label(discount: dict) -> str:
    """EstimateDiscount.label"""
    if discount.get("type") == "percent":
        return f"Discount ({_trim_number(float(discount.get('value') or 0))}%)"
    return "Discount"


# ---------- several properties on one document (models/client_property.dart) ----------
# An estimate/invoice for one property has propertyId/propertyAddress on the
# document; for several, every line has its own and the document has none.
# Mirrors PropertySplit in Dart; both run backend/tests/property_split_cases.json.

SHARED_PROPERTY_LABEL = "All properties"


def has_several_properties(lines: list) -> bool:
    return any(isinstance(l, dict) and l.get("propertyId") for l in lines or [])


def property_groups(lines: list) -> list[dict]:
    """[{id, address, lines}] in order of first appearance; lines that aren't
    for one property (a discount) come last with id None"""
    groups: dict[str, dict] = {}
    shared: list[dict] = []
    for line in lines or []:
        if not isinstance(line, dict):
            continue
        pid = line.get("propertyId")
        if pid:
            groups.setdefault(pid, {"id": pid, "address": (line.get("propertyAddress") or "").strip(),
                                    "lines": []})["lines"].append(line)
        else:
            shared.append(line)
    out = list(groups.values())
    if shared:
        out.append({"id": None, "address": SHARED_PROPERTY_LABEL if groups else "", "lines": shared})
    return out


def untag(line: dict) -> dict:
    return {k: v for k, v in line.items() if k not in ("propertyId", "propertyAddress")}


def normalize_properties(lines: list[dict], property_id: Optional[str] = None,
                         property_address: Optional[str] = None) -> tuple[list[dict], dict]:
    """(lines, {propertyId, propertyAddress}) to store: lines all for one
    property become a document-level property with plain lines"""
    tagged = {l["propertyId"]: l.get("propertyAddress") for l in lines if l.get("propertyId")}
    if not tagged:
        return lines, {"propertyId": property_id or None,
                       "propertyAddress": property_address if property_id else None}
    if len(tagged) > 1 or any(not l.get("propertyId") for l in lines):
        return lines, {"propertyId": None, "propertyAddress": None}
    pid, address = next(iter(tagged.items()))
    return [untag(l) for l in lines], {"propertyId": pid, "propertyAddress": address}


def split_by_property(lines: list[dict], property_id: Optional[str] = None,
                      property_address: Optional[str] = None) -> list[dict]:
    """one job per property: [{id, address, lines}]. A shared line (the
    discount) is split by price to the cent, the last property taking what's left."""
    groups = property_groups(lines)
    parts = [g | {"lines": list(g["lines"])} for g in groups if g["id"]]
    if not parts:
        return [{"id": property_id or None, "address": property_address or "", "lines": lines}]

    def cents(value: float) -> int:
        n = math.floor(abs(float(value)) * 100 + 0.5 + 1e-9)
        return -n if value < 0 else n

    weights = [cents(services_sum(p["lines"])) for p in parts]
    total = sum(weights)
    for line in (l for g in groups if not g["id"] for l in g["lines"]):
        amount = left = cents(line.get("price") or 0)
        for i, part in enumerate(parts):
            if i == len(parts) - 1:
                share = left
            else:
                share = cents(amount * weights[i] / total / 100) if total else 0
            left -= share
            if share:
                part["lines"].append(_line(line.get("name") or "", share / 100, line.get("description") or "")
                                     | {"propertyId": part["id"], "propertyAddress": part["address"]})
    return parts


def billable_services(estimate: dict) -> list[dict]:
    """Estimate.billableServices: what a job or invoice made from this
    estimate carries. Fall cleanup options become line items (Upon Request
    ones, with no price, are skipped, as in the app); a discount is a
    trailing negative line."""
    services = [s for s in (estimate.get("services") or []) if isinstance(s, dict)]
    items: list[dict] = []
    cleanup = CLEANUPS.get(estimate.get("type") or "")
    if cleanup is not None:
        details = estimate.get(cleanup.field) or {}
        selection = details.get("selection") or {}
        picks = []
        if selection.get("package") in cleanup.packages:
            picks.append((f"{cleanup.name}: ", selection["package"], (details.get("packagePrices") or {})))
        if selection.get("disposal") in cleanup.disposals:
            picks.append((f"{cleanup.disposal_label}: ", selection["disposal"], (details.get("disposalPrices") or {})))
        for extra in cleanup.extras:
            if extra in (selection.get("extras") or []):
                picks.append(("", extra, (details.get("extraPrices") or {})))
        for prefix, key, prices in picks:
            if prices.get(key) is not None:
                items.append({"name": prefix + cleanup.names[key], "price": float(prices[key]),
                              "description": "", "unitPrice": None, "quantity": None, "unit": None})
        subtotal = sum(i["price"] for i in items) + services_sum(services)
    elif estimate.get("type") == "mowing":
        details = estimate.get("mowing") or {}
        # one mow; the one-time line items go on the first invoice only
        # (mowing_service), so they aren't part of every visit
        return mowing_visit_items(details)
    else:
        subtotal = services_sum(services)
    items.extend(services)
    discount = estimate.get("discount")
    if discount:
        amount = discount_amount(discount, subtotal)
        if amount > 0:
            items.append({"name": discount_label(discount), "price": -amount, "description": "",
                          "unitPrice": None, "quantity": None, "unit": None})
    return items


def _line(name: str, price: float, description: str = "") -> dict:
    return {"name": name, "price": price, "description": description,
            "unitPrice": None, "quantity": None, "unit": None}


def mowing_visit_items(details: Optional[dict], after_skip: bool = False,
                       free_mow: bool = False) -> list[dict]:
    """the line items for one mow (Estimate.billableServices for a mowing
    estimate; also what each scheduled visit and its invoice carry).
    after_skip: the mow right after a week the client asked to skip. A weekly
    client pays the every-other-week rate (125% of weekly if every other week
    wasn't priced); an every-other-week client pays 150% of their rate (four
    weeks without a mow).
    free_mow makes the mow itself $0 (the free final mow)."""
    details = details or {}
    selection = details.get("selection") or {}
    freq = selection.get("frequency")
    if freq not in MOWING_FREQUENCIES:
        return []
    prices = details.get("frequencyPrices") or {}
    base = float(prices.get(freq) or 0)
    name = f"Lawn Mowing ({MOWING_NAMES[freq]})"
    if free_mow:
        items = [_line("Final Mow of the Season (free)", 0.0,
                       f"Normally ${base:,.2f}. Thanks for staying with us all season.")]
    elif after_skip and freq == "weekly" and prices.get("biweekly") is not None:
        items = [_line(name, float(prices["biweekly"]),
                       "Billed at the every-other-week rate after a skipped week.")]
    elif after_skip:
        pct = 150 if freq == "biweekly" else 125
        items = [_line(name, round_half_up_cents(base * pct / 100) / 100,
                       f"Billed at {pct}% after a skipped mow (longer grass).")]
    else:
        items = [_line(name, base, "Mowing, trimming, edging and blowing off hard surfaces.")]
    add_prices = details.get("addOnPrices") or {}
    for key in MOWING_ADD_ONS:
        if key in (selection.get("addOns") or []) and add_prices.get(key) is not None:
            items.append(_line(MOWING_NAMES[key], float(add_prices[key])))
    return items


TEMPLATES: dict[str, Any] = {
    "standard": StandardLikeTemplate(key="standard", name="Standard"),
    "fall_cleanup": CleanupTemplate(FALL_CLEANUP),
    "spring_cleanup": CleanupTemplate(SPRING_CLEANUP),
    "mowing": MowingTemplate(),
}

DETAILS_FIELDS = {"fall_cleanup": "fallCleanup", "spring_cleanup": "springCleanup", "mowing": "mowing"}


def details_of(estimate: dict) -> Optional[dict]:
    """the template-specific details stored on an estimate"""
    field = DETAILS_FIELDS.get((estimate.get("type") or "standard"))
    return estimate.get(field) if field else None


def details_field(template_key: str) -> Optional[str]:
    return DETAILS_FIELDS.get(template_key)


def estimate_total(estimate: dict, details: Optional[dict] = None) -> float:
    """Estimate.total as the app derives it: subtotal minus the discount"""
    template = get_template(estimate.get("type"))
    details = details if details is not None else details_of(estimate)
    services = [s for s in (estimate.get("services") or []) if isinstance(s, dict)]
    subtotal = template.subtotal(services, details)
    return round_half_up_cents(subtotal - discount_amount(estimate.get("discount"), subtotal)) / 100


def get_template(key: Optional[str]):
    template = TEMPLATES.get((key or "standard").strip())
    if template is None:
        raise TemplateError(f"Unknown template {key!r}. Available: {', '.join(TEMPLATES)}.")
    return template
