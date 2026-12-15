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


class FallCleanupTemplate:
    key = "fall_cleanup"
    name = "Fall Cleanup"
    allows_deposit = False  # the app never takes a deposit on a fall cleanup
    policy_document_id = "fall_cleanup_policy"

    def public_groups(self, details: Optional[dict]) -> list[dict]:
        details = details or {}

        def options(catalog: dict, prices: Optional[dict]) -> list[dict]:
            prices = prices or {}
            return [{"key": k, "name": FALL_CLEANUP_NAMES[k], "description": FALL_CLEANUP_DESCRIPTIONS[k],
                     "price": prices.get(k), "note": ("Billed 50% after each visit." if k == "both" else "")}
                    for k in catalog]

        return [
            {"key": "package", "title": "Choose your cleanup", "mode": "one", "required": True,
             "options": options(FALL_CLEANUP_PACKAGES, details.get("packagePrices"))},
            {"key": "disposal", "title": "What should we do with the leaves?", "mode": "one", "required": True,
             "options": options(FALL_CLEANUP_DISPOSALS, details.get("disposalPrices"))},
            {"key": "extras", "title": "Add-ons (optional)", "mode": "many", "required": False,
             "options": options(FALL_CLEANUP_EXTRAS, details.get("extraPrices"))},
        ]

    def public_picks(self, details: Optional[dict]) -> dict:
        """the stored selection in the page's {group: key | [keys]} shape"""
        selection = (details or {}).get("selection") or {}
        return {"package": selection.get("package"), "disposal": selection.get("disposal"),
                "extras": list(selection.get("extras") or [])}

    def selection_from_public(self, picks: Any, details: Optional[dict]) -> dict:
        if not isinstance(picks, dict):
            raise TemplateError("Pick your options first.")
        package, disposal = picks.get("package"), picks.get("disposal")
        extras = picks.get("extras") or []
        if package not in FALL_CLEANUP_PACKAGES:
            raise TemplateError("Choose a cleanup package.")
        if disposal not in FALL_CLEANUP_DISPOSALS:
            raise TemplateError("Choose what we should do with the leaves.")
        if not isinstance(extras, list) or any(e not in FALL_CLEANUP_EXTRAS for e in extras):
            raise TemplateError("Unknown add-on.")
        return {"package": package, "disposal": disposal,
                "extras": [e for e in FALL_CLEANUP_EXTRAS if e in extras]}

    def with_selection(self, details: Optional[dict], selection: Optional[dict]) -> dict:
        return {**(details or {}), "selection": selection or {"package": None, "disposal": None, "extras": []}}

    def describe(self) -> dict:
        def opts(defaults: dict) -> list[dict]:
            return [{"key": k, "name": FALL_CLEANUP_NAMES[k], "defaultPrice": v} for k, v in defaults.items()]
        return {
            "key": self.key,
            "name": self.name,
            "description": (
                "A menu the client picks from: one package, one leaf-disposal choice, and any extras, "
                "each with its own price (null = 'Upon Request'). services[] holds optional "
                "'Additional Work' rows. 'both' is billed 50/50 over two visits. Pre-select options "
                "with selection if the owner already knows what the client wants; otherwise leave it "
                "empty and the client picks when approving. No deposit. A discount applies to whatever "
                "the client picks."),
            "options": {
                "packages": opts(FALL_CLEANUP_PACKAGES),
                "disposals": opts(FALL_CLEANUP_DISPOSALS),
                "extras": opts(FALL_CLEANUP_EXTRAS),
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
            raise TemplateError("fall_cleanup must be an object.")
        unknown = set(details) - {"package_prices", "disposal_prices", "extra_prices", "selection"}
        if unknown:
            raise TemplateError(f"Unknown fall_cleanup fields: {', '.join(sorted(unknown))}.")
        existing = existing or {}
        package_prices = self._prices(details.get("package_prices"), FALL_CLEANUP_PACKAGES,
                                      existing.get("packagePrices"), "package")
        disposal_prices = self._prices(details.get("disposal_prices"), FALL_CLEANUP_DISPOSALS,
                                       existing.get("disposalPrices"), "disposal")
        extra_prices = self._prices(details.get("extra_prices"), FALL_CLEANUP_EXTRAS,
                                    existing.get("extraPrices"), "extra")

        selection = existing.get("selection") or {"package": None, "disposal": None, "extras": []}
        if "selection" in details:
            given = details["selection"] or {}
            if not isinstance(given, dict):
                raise TemplateError("selection must be an object.")
            package, disposal = given.get("package"), given.get("disposal")
            extras = given.get("extras") or []
            if package is not None and package not in FALL_CLEANUP_PACKAGES:
                raise TemplateError(f"Unknown package {package!r}.")
            if disposal is not None and disposal not in FALL_CLEANUP_DISPOSALS:
                raise TemplateError(f"Unknown disposal {disposal!r}.")
            if not isinstance(extras, list) or any(e not in FALL_CLEANUP_EXTRAS for e in extras):
                raise TemplateError(f"extras must be a list of: {', '.join(FALL_CLEANUP_EXTRAS)}.")
            selection = {"package": package, "disposal": disposal,
                         "extras": [e for e in FALL_CLEANUP_EXTRAS if e in extras]}

        return {"packagePrices": package_prices, "disposalPrices": disposal_prices,
                "extraPrices": extra_prices, "selection": selection}

    def subtotal(self, services: list[dict], details: Optional[dict]) -> float:
        """FallCleanupDetails.knownTotal: selected priced options + additional work"""
        details = details or {}
        selection = details.get("selection") or {}
        total = 0.0
        package = selection.get("package")
        if package in FALL_CLEANUP_PACKAGES:
            total += (details.get("packagePrices") or {}).get(package) or 0
        disposal = selection.get("disposal")
        if disposal in FALL_CLEANUP_DISPOSALS:
            total += (details.get("disposalPrices") or {}).get(disposal) or 0
        for extra in FALL_CLEANUP_EXTRAS:
            if extra in (selection.get("extras") or []):
                total += (details.get("extraPrices") or {}).get(extra) or 0
        return total + services_sum(services)

    def has_subtotal(self, details: Optional[dict]) -> bool:
        """a flat discount is only checked against a total once a package is
        picked (the app's _discountCap)"""
        return ((details or {}).get("selection") or {}).get("package") in FALL_CLEANUP_PACKAGES

    def default_terms(self, company_name: str) -> str:
        """FallCleanupCatalog.defaultTerms"""
        business = f"the {company_name.strip()}" if company_name.strip() else "our"
        return ("Payment is due upon completion of service. For two-visit packages, "
                "50% is billed after each visit. Invoices unpaid after 72 hours incur a "
                "one-time 10% late fee. By approving this estimate, you agree to "
                f"{business} Fall Cleanup Policy (2026), which is provided with this "
                f"estimate and can also be found at {FALL_CLEANUP_POLICY_URL}.")


def _trim_number(value: float) -> str:
    return str(int(value)) if float(value).is_integer() else f"{value:g}"


def discount_label(discount: dict) -> str:
    """EstimateDiscount.label"""
    if discount.get("type") == "percent":
        return f"Discount ({_trim_number(float(discount.get('value') or 0))}%)"
    return "Discount"


def billable_services(estimate: dict) -> list[dict]:
    """Estimate.billableServices: what a job or invoice made from this
    estimate carries. Fall cleanup options become line items (Upon Request
    ones, with no price, are skipped, as in the app); a discount is a
    trailing negative line."""
    services = [s for s in (estimate.get("services") or []) if isinstance(s, dict)]
    items: list[dict] = []
    if estimate.get("type") == "fall_cleanup":
        details = estimate.get("fallCleanup") or {}
        selection = details.get("selection") or {}
        picks = []
        if selection.get("package") in FALL_CLEANUP_PACKAGES:
            picks.append(("Fall Cleanup: ", selection["package"], (details.get("packagePrices") or {})))
        if selection.get("disposal") in FALL_CLEANUP_DISPOSALS:
            picks.append(("Leaf Disposal: ", selection["disposal"], (details.get("disposalPrices") or {})))
        for extra in FALL_CLEANUP_EXTRAS:
            if extra in (selection.get("extras") or []):
                picks.append(("", extra, (details.get("extraPrices") or {})))
        for prefix, key, prices in picks:
            if prices.get(key) is not None:
                items.append({"name": prefix + FALL_CLEANUP_NAMES[key], "price": float(prices[key]),
                              "description": "", "unitPrice": None, "quantity": None, "unit": None})
        subtotal = sum(i["price"] for i in items) + services_sum(services)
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


TEMPLATES: dict[str, Any] = {
    "standard": StandardLikeTemplate(key="standard", name="Standard"),
    "fall_cleanup": FallCleanupTemplate(),
}


def details_of(estimate: dict) -> Optional[dict]:
    """the template-specific details stored on an estimate"""
    return estimate.get("fallCleanup") if (estimate.get("type") or "standard") == "fall_cleanup" else None


def details_field(template_key: str) -> Optional[str]:
    return "fallCleanup" if template_key == "fall_cleanup" else None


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
