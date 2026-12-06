#!/usr/bin/env python3
"""Unit tests for yad2_ra_watch pure listing logic (parse_listing).

parse_listing(m, section) is the pure feed-item -> listing-dict converter.
It must NEVER let a malformed price (string/float/garbage) escape as a
non-int: every comparison downstream (<= cap, delta, :,-% format) assumes
int-or-None. Needs patchright importable (the watch's own host).
Exits 1 if any check fails (safe for tests/run_all_tests.sh).
"""
import importlib.util, json, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location(
    "yw", os.path.join(HERE, "..", "scripts", "yad2_ra_watch.py"))
yw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(yw)

FAILS = []


def check(name, cond, extra=""):
    print(f"{name}:", "PASS" if cond else f"FAIL {extra}")
    if not cond:
        FAILS.append(name)


def listing(price="RAW", rooms="4", sqm="120", prop="בית פרטי", nb=197):
    return {
        "token": "tok1",
        "price": price,
        "address": {"neighborhood": {"id": nb},
                    "street": {"text": "בן גוריון"},
                    "house": {"number": "5"}},
        "additionalDetails": {"property": {"text": prop},
                              "roomsCount": rooms, "squareMeter": sqm},
        "customer": {"agencyName": "agency"},
    }


# Y1: string price coerced to int (Yad2 auxiliary feeds have served strings)
d = yw.parse_listing(listing(price="4200"), "rent")
check("Y1 string price coerced to int",
      d is not None and d["price"] == 4200 and isinstance(d["price"], int),
      f"(got {d and d['price']!r})")

# Y2: garbage price -> None (never crashes the report loop)
for garbage in ("abc", [], {}):
    d = yw.parse_listing(listing(price=garbage), "rent")
    check(f"Y2 garbage price {garbage!r} -> None",
          d is not None and d["price"] is None, f"(got {d and d['price']!r})")

# Y2b: float price truncates to int like squareMeter does — acceptable, pinned
d = yw.parse_listing(listing(price=4200.5), "rent")
check("Y2b float price truncates to int",
      d is not None and d["price"] == 4200 and isinstance(d["price"], int),
      f"(got {d and d['price']!r})")

# Y3: normal int price passes through; missing price -> None
d = yw.parse_listing(listing(price=8_400_000), "forsale")
check("Y3 int price passes through", d is not None and d["price"] == 8_400_000,
      f"(got {d and d['price']!r})")
d = yw.parse_listing(listing(price=None), "rent")
check("Y3 missing price -> None", d is not None and d["price"] is None,
      f"(got {d and d['price']!r})")

# Y4: behavior pins on the refactor (filters + derived fields unchanged)
check("Y4 wrong neighborhood filtered",
      yw.parse_listing(listing(nb=100), "rent") is None)
check("Y4 non-keep property type filtered",
      yw.parse_listing(listing(prop="דירה 4"), "rent") is None)
d = yw.parse_listing(listing(), "rent")
check("Y4 street/rooms/sqm/section identical to legacy shape",
      d is not None and d["street"] == "בן גוריון 5"
      and d["rooms"] == "4 חדרים" and d["rnum"] == 4.0 and d["sqm"] == 120
      and d["section"] == "rent" and d["ptype"] == "בית פרטי"
      and d["url"].endswith("/tok1"),
      f"(got {d})")

# --- summary ---
print(f"\n{len(FAILS)} failure(s)" if FAILS else "\nAll checks passed")
if FAILS:
    for f in FAILS:
        print(f"  FAILED: {f}")
    sys.exit(1)
sys.exit(0)
