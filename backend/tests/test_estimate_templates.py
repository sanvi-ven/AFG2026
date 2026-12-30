"""Keeps the backend's Fall Cleanup option list in step with the app's.

Run: python -m pytest backend/tests  (or: python backend/tests/test_estimate_templates.py)
"""

import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from app.services import estimate_templates as t  # noqa: E402

DART = Path(__file__).resolve().parents[2] / "frontend/lib/models/fall_cleanup.dart"


def _dart_section(source: str, name: str, cls: str = "FallCleanupCatalog") -> dict:
    """option key -> defaultPrice (None when absent) for one catalog list"""
    source = source[source.index(f"class {cls} "):]
    match = re.search(rf"static const {name} = <FallCleanupOption>\[(.*?)\n  \];", source, re.S)
    assert match, f"couldn't find {cls}.{name}"
    options = {}
    for block in re.findall(r"FallCleanupOption\((.*?)\n    \)", match.group(1), re.S):
        key = re.search(r"key: '([^']+)'", block).group(1)
        name_ = re.search(r"name: '([^']+)'", block).group(1)
        price = re.search(r"defaultPrice: ([0-9.]+)", block)
        lit = r"'(?:[^'\\]|\\.)*'"
        desc = re.search(rf"description:\s*((?:{lit}\s*)+),", block, re.S)
        description = "".join(m.replace("\\'", "'") for m in re.findall(r"'((?:[^'\\]|\\.)*)'", desc.group(1))) \
            if desc else ""
        options[key] = (name_, float(price.group(1)) if price else None, description)
    return options


def test_fall_cleanup_catalog_matches_app():
    source = DART.read_text()
    for name, backend in [("packages", t.FALL_CLEANUP_PACKAGES), ("disposals", t.FALL_CLEANUP_DISPOSALS),
                          ("extras", t.FALL_CLEANUP_EXTRAS)]:
        dart = _dart_section(source, name)
        assert list(dart) == list(backend), f"{name} keys/order differ: app {list(dart)} vs backend {list(backend)}"
        for key, (dart_name, dart_price, dart_desc) in dart.items():
            assert backend[key] == dart_price, f"{key} default price differs"
            assert t.FALL_CLEANUP_NAMES[key] == dart_name, f"{key} name differs"
            assert t.FALL_CLEANUP_DESCRIPTIONS[key] == dart_desc, f"{key} description differs"


def test_spring_cleanup_catalog_matches_app():
    source = DART.read_text()
    for name, backend in [("packages", t.SPRING_CLEANUP_PACKAGES), ("disposals", t.SPRING_CLEANUP_DISPOSALS),
                          ("extras", t.SPRING_CLEANUP_EXTRAS)]:
        dart = _dart_section(source, name, "SpringCleanupCatalog")
        assert list(dart) == list(backend), f"{name} keys/order differ: app {list(dart)} vs backend {list(backend)}"
        for key, (dart_name, dart_price, dart_desc) in dart.items():
            assert backend[key] == dart_price, f"{key} default price differs"
            assert t.SPRING_CLEANUP_NAMES[key] == dart_name, f"{key} name differs"
            assert t.SPRING_CLEANUP_DESCRIPTIONS[key] == dart_desc, f"{key} description differs"
    rules = (Path(__file__).resolve().parents[2] / "firestore.rules").read_text()
    for key in list(t.SPRING_CLEANUP_PACKAGES) + list(t.SPRING_CLEANUP_EXTRAS):
        assert f"'{key}'" in rules, f"{key} missing from firestore.rules"


def test_spring_cleanup_math():
    tpl = t.get_template("spring_cleanup")
    details = tpl.build_details({"package_prices": {"essential": 180, "premium": 320},
                                 "extra_prices": {"first_mow": 45}, "disposal_prices": {"bag_leave": 50},
                                 "selection": {"package": "premium", "disposal": "bag_leave",
                                               "extras": ["first_mow"]}})
    est = {"type": "spring_cleanup", "services": [{"name": "Brush pile", "price": 40}],
           "discount": {"type": "percent", "value": 10}, "springCleanup": details}
    assert tpl.subtotal(est["services"], details) == 320 + 50 + 45 + 40
    assert t.estimate_total(est) == 409.5
    lines = t.billable_services(est)
    assert [l["name"] for l in lines] == ["Spring Cleanup: Premium", "Debris Disposal: Bag & Leave On-Site",
                                          "First Mow of the Season", "Brush pile", "Discount (10%)"]
    assert round(sum(l["price"] for l in lines), 2) == 409.5
    groups = tpl.public_groups(details)
    assert groups[1]["title"] == "What should we do with the debris?"
    assert all(o["note"] == "" for o in groups[0]["options"])  # no two-visit package
    try:
        tpl.selection_from_public({"package": "both", "disposal": "woods_curb"}, details)
        raise AssertionError("'both' must not be a spring package")
    except t.TemplateError:
        pass
    assert "Spring Cleanup Policy (2027)" in tpl.default_terms("RP Landscaping")


def test_cleanup_unpriced_extras_are_interest_only():
    tpl = t.get_template("spring_cleanup")
    details = tpl.build_details({"package_prices": {"premium": 320}, "extra_prices": {"first_mow": 45}})
    groups = {g["key"]: g for g in tpl.public_groups(details)}
    assert [o["key"] for o in groups["extras"]["options"]] == ["first_mow"]
    assert groups["interested"]["interestOnly"] and "mulch_installation" in \
        [o["key"] for o in groups["interested"]["options"]]
    assert all(o["price"] is None for o in groups["disposal"]["options"][1:])  # upon request by default
    sel = tpl.selection_from_public({"package": "premium", "disposal": "haul_away", "extras": ["first_mow"],
                                     "interested": ["mulch_installation"]}, details)
    assert sel["extras"] == ["first_mow", "mulch_installation"]
    picked = tpl.with_selection(details, sel)
    assert tpl.public_picks(picked)["interested"] == ["mulch_installation"]
    assert tpl.subtotal([], picked) == 365
    for bad in ({"extras": ["mulch_installation"]}, {"interested": ["first_mow"]}):
        try:
            tpl.selection_from_public({"package": "premium", "disposal": "woods_curb", **bad}, details)
            raise AssertionError(f"{bad} should be refused")
        except t.TemplateError:
            pass


# the same cases are in frontend/test/cash_discount_test.dart
CASH_CASES = [(40, 3.5, 41.45), (385.5, 3.5, 399.48), (0.1, 3.5, 0.1), (-12, 3.5, -12.44), (40, None, 40),
              (40, 0, 40), (1000, 3, 1030.93), (19.99, 3.5, 20.72)]


def test_cash_discount_matches_app():
    for cash, pct, regular in CASH_CASES:
        assert t.regular_price(cash, pct) == regular, (cash, pct, t.regular_price(cash, pct))
    assert t.owner_cash_discount({"cash_discount_percent": 3.5}) == 3.5
    assert t.owner_cash_discount({"cash_discount_percent": 0}) is None
    assert t.owner_cash_discount({}) is None
    dart = (Path(__file__).resolve().parents[2] / "frontend/test/cash_discount_test.dart").read_text()
    for cash, pct, regular in CASH_CASES:
        assert f"[{cash}, {'null' if pct is None else pct}, {regular}]" in dart, f"Dart test is missing {cash}/{pct}"
    # the line under the total: word for word the app's, always with the card price in dollars
    for note in (t.cash_discount_note(1000, 3.5), t.cash_discount_note(None, 3.5),
                 t.cash_discount_note(45, 3.5, per_mow=True, one_time=120)):
        assert f"'{note}'".replace("$", "\\$") in dart, note
    assert "Regular total by card: $1,036.27." in t.cash_discount_note(1000, 3.5)
    assert t.cash_discount_note(1000, None) == "" == t.cash_discount_note(0, 3.5)


def test_discount_math_matches_app():
    assert t.discount_amount({"type": "percent", "value": 10}, 120) == 12.0
    assert t.discount_amount({"type": "flat", "value": 500}, 120) == 120.0  # capped
    assert t.discount_amount({"type": "percent", "value": 12.5}, 0.2) == 0.03  # half rounds up
    assert t.discount_amount(None, 100) == 0


def test_fall_cleanup_subtotal():
    tpl = t.get_template("fall_cleanup")
    details = tpl.build_details({"package_prices": {"premium": 300},
                                 "selection": {"package": "premium", "disposal": "haul_away",
                                               "extras": ["gutter_cleaning"]}})
    assert tpl.subtotal([{"name": "x", "price": 20}], details) == 395.0  # 300 + 75 + 0 (upon request) + 20


def test_quote_page_hooks():
    tpl = t.get_template("fall_cleanup")
    details = tpl.build_details({"package_prices": {"premium": 300, "both": 500}})
    groups = tpl.public_groups(details)
    # no extra is priced, so they're all interest-only
    assert [g["key"] for g in groups] == ["package", "disposal", "interested"]
    assert groups[0]["options"][1]["price"] == 300 and groups[0]["options"][0]["price"] is None
    sel = tpl.selection_from_public({"package": "premium", "disposal": "haul_away",
                                     "interested": ["asap_service", "gutter_cleaning"]}, details)
    assert sel["extras"] == ["gutter_cleaning", "asap_service"]  # catalog order
    for bad in [{}, {"package": "premium"}, {"package": "x", "disposal": "haul_away"},
                {"package": "premium", "disposal": "haul_away", "extras": ["nope"]}]:
        try:
            tpl.selection_from_public(bad, details)
            raise AssertionError(f"accepted {bad}")
        except t.TemplateError:
            pass
    est = {"type": "fall_cleanup", "services": [{"name": "x", "price": 20}],
           "discount": {"type": "percent", "value": 10}, "fallCleanup": tpl.with_selection(details, sel)}
    assert t.estimate_total(est) == 355.5  # (300 + 75 + 20) * 0.9
    std = t.get_template("standard")
    assert std.public_groups(None) == [] and std.policy_document_id is None
    assert t.estimate_total({"services": [{"price": 10}, {"price": 5.5}]}) == 15.5


MOWING_DART = Path(__file__).resolve().parents[2] / "frontend/lib/models/mowing.dart"


def _dart_mowing_section(source: str, name: str) -> dict:
    match = re.search(rf"static const {name} = <MowingOption>\[(.*?)\n  \];", source, re.S)
    assert match, f"couldn't find MowingCatalog.{name}"
    options = {}
    for block in re.findall(r"MowingOption\((.*?)\n    \)", match.group(1), re.S):
        key = re.search(r"key: '([^']+)'", block).group(1)
        name_ = re.search(r"name: '([^']+)'", block).group(1)
        desc = re.search(r"description:\s*((?:'[^']*'\s*)+),", block, re.S)
        options[key] = (name_, "".join(re.findall(r"'([^']*)'", desc.group(1))) if desc else "")
    return options


def test_mowing_catalog_matches_app():
    source = MOWING_DART.read_text()
    for name, backend in [("frequencies", t.MOWING_FREQUENCIES), ("addOns", t.MOWING_ADD_ONS),
                          ("seasonal", t.MOWING_SEASONAL)]:
        dart = _dart_mowing_section(source, name)
        assert list(dart) == list(backend), f"{name} keys/order differ: app {list(dart)} vs backend {list(backend)}"
        for key, (dart_name, dart_desc) in dart.items():
            assert t.MOWING_NAMES[key] == dart_name, f"{key} name differs"
            assert t.MOWING_DESCRIPTIONS[key] == dart_desc, f"{key} description differs"
    assert f"policyUrl = '{t.MOWING_POLICY_URL}'" in source
    # the rules' allowed selection keys must match too
    rules = (Path(__file__).resolve().parents[2] / "firestore.rules").read_text()
    for key in [*t.MOWING_FREQUENCIES, *t.MOWING_ADD_ONS, *t.MOWING_SEASONAL]:
        assert f"'{key}'" in rules, f"{key} missing from firestore.rules"


def test_mowing_math():
    tpl = t.get_template("mowing")
    details = tpl.build_details({"frequency_prices": {"weekly": 45, "biweekly": 55},
                                 "add_on_prices": {"bagging": 10},
                                 "selection": {"frequency": "weekly", "addOns": ["bagging", "bed_weeding"],
                                               "interested": ["fall_cleanup"]}})
    est = {"type": "mowing", "services": [], "mowing": details}
    assert t.estimate_total(est) == 55.0  # 45 + 10; bed weeding has no price yet
    assert [g["key"] for g in tpl.public_groups(details)] == ["frequency", "addOns", "interested"]
    free = t.mowing_visit_items(details, free_mow=True)
    assert free[0]["price"] == 0 and sum(i["price"] for i in free) == 10.0  # add-ons still charged
    assert t.mowing_visit_items(details, after_skip=True)[0]["price"] == 55.0  # weekly: biweekly rate
    bi = dict(details, selection=dict(details["selection"], frequency="biweekly"))
    assert t.mowing_visit_items(bi, after_skip=True)[0]["price"] == 82.5  # biweekly: 150%
    only_weekly = dict(details, frequencyPrices={"weekly": 45, "biweekly": None})
    assert t.mowing_visit_items(only_weekly, after_skip=True)[0]["price"] == 56.25  # weekly, no biweekly: 125%
    for bad in [{}, {"frequency": "daily"}, {"frequency": "weekly", "addOns": ["nope"]},
                {"frequency": "weekly", "interested": ["bagging"]}]:
        try:
            tpl.selection_from_public(bad, details)
            raise AssertionError(f"accepted {bad}")
        except t.TemplateError:
            pass


if __name__ == "__main__":
    for fn in [v for k, v in dict(globals()).items() if k.startswith("test_")]:
        fn()
        print("PASS", fn.__name__)
