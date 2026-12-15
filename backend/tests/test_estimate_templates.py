"""Keeps the backend's Fall Cleanup option list in step with the app's.

Run: python -m pytest backend/tests  (or: python backend/tests/test_estimate_templates.py)
"""

import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from app.services import estimate_templates as t  # noqa: E402

DART = Path(__file__).resolve().parents[2] / "frontend/lib/models/fall_cleanup.dart"


def _dart_section(source: str, name: str) -> dict:
    """option key -> defaultPrice (None when absent) for one catalog list"""
    match = re.search(rf"static const {name} = <FallCleanupOption>\[(.*?)\n  \];", source, re.S)
    assert match, f"couldn't find FallCleanupCatalog.{name}"
    options = {}
    for block in re.findall(r"FallCleanupOption\((.*?)\n    \)", match.group(1), re.S):
        key = re.search(r"key: '([^']+)'", block).group(1)
        name_ = re.search(r"name: '([^']+)'", block).group(1)
        price = re.search(r"defaultPrice: ([0-9.]+)", block)
        desc = re.search(r"description:\s*((?:'[^']*'\s*)+),", block, re.S)
        description = "".join(re.findall(r"'([^']*)'", desc.group(1))) if desc else ""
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
    assert [g["key"] for g in groups] == ["package", "disposal", "extras"]
    assert groups[0]["options"][1]["price"] == 300 and groups[0]["options"][0]["price"] is None
    sel = tpl.selection_from_public({"package": "premium", "disposal": "haul_away",
                                     "extras": ["asap_service", "gutter_cleaning"]}, details)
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


if __name__ == "__main__":
    for fn in [v for k, v in dict(globals()).items() if k.startswith("test_")]:
        fn()
        print("PASS", fn.__name__)
