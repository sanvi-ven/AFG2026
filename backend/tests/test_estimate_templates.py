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
        options[key] = (name_, float(price.group(1)) if price else None)
    return options


def test_fall_cleanup_catalog_matches_app():
    source = DART.read_text()
    for name, backend in [("packages", t.FALL_CLEANUP_PACKAGES), ("disposals", t.FALL_CLEANUP_DISPOSALS),
                          ("extras", t.FALL_CLEANUP_EXTRAS)]:
        dart = _dart_section(source, name)
        assert list(dart) == list(backend), f"{name} keys/order differ: app {list(dart)} vs backend {list(backend)}"
        for key, (dart_name, dart_price) in dart.items():
            assert backend[key] == dart_price, f"{key} default price differs"
            assert t.FALL_CLEANUP_NAMES[key] == dart_name, f"{key} name differs"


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


if __name__ == "__main__":
    for fn in [v for k, v in dict(globals()).items() if k.startswith("test_")]:
        fn()
        print("PASS", fn.__name__)
