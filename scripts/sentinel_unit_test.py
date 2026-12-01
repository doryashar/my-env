#!/usr/bin/env python3
"""Unit tests for log_sentinel GLM-5.4 review fixes (run against a state copy)."""
import importlib.util, json, shutil, io, sys
from contextlib import redirect_stdout

spec = importlib.util.spec_from_file_location("ls", "/home/ubuntu/env/scripts/log_sentinel.py")
ls = importlib.util.module_from_spec(spec); spec.loader.exec_module(ls)
shutil.copy(ls.STATE_FILE, "/tmp/sentinel-test-state.json")
_st = json.load(open("/tmp/sentinel-test-state.json")); _st["initialized"] = True
_st["pending_crit"] = []   # live state may carry delivered crits — don't seed them into tests
json.dump(_st, open("/tmp/sentinel-test-state.json", "w"))
ls.STATE_FILE = "/tmp/sentinel-test-state.json"

s = ls.Sentinel()
assert not s.first_run, "test state should not be first_run"
s.record("test", "crit", "Traceback (most recent call last) totally-fake-error-xyz")
print("T1 new crit fires:", "PASS" if len(s.crit_out) == 1 else "FAIL")

s.record("test", "minor", "level=error fake-minor-line-xyz")
t2 = any("fake-minor-line-xyz" in e["line"] for e in s.st["digest"].values())
print("T2 minor accumulates for digest:", "PASS" if t2 else "FAIL")

buf = io.StringIO()
t2_before = any("fake-minor-line-xyz" in e["line"] for e in s.st["digest"].values())
with redirect_stdout(buf):
    s.run_digest()
out = buf.getvalue()
print("T2b digest accumulates before print:", "PASS" if t2_before else "FAIL")
print("T2c digest cleared:", "PASS" if s.st["digest"] == {} else "FAIL")

s2 = ls.Sentinel()
s2.tick_fail(); s2.tick_fail(); s2.tick_fail()
print("T5 all-fail counters detectable:", "PASS" if (s2.fails == 3 and s2.total == 3) else "FAIL")

s3 = ls.Sentinel()
s3.crit_out.clear()   # T1's save seeded pending_crit into this instance
for i in range(6):
    tok = "abcdefghijklmnop"[: i + 4]          # unique LETTER tokens (hex normalize can't merge)
    s3.record("spammy", "crit", f"case-{tok} error line")
print("T6 crit budget caps at 3/tick:", "PASS" if len(s3.crit_out) == 3 else f"FAIL ({len(s3.crit_out)})")

# T7: same minor twice -> count accumulates in digest, still silent
s4 = ls.Sentinel()
s4.record("t7", "minor", "level=error same-line-xyz")
s4.record("t7", "minor", "level=error same-line-xyz")
e = [e for e in s4.st["digest"].values() if "same-line" in e["line"]]
print("T7 minor dup counts:", "PASS" if e and e[0]["count"] == 2 else "FAIL")

# T8: normalize() collapses hex tokens into one signature
import hashlib
a = ls.normalize("task 01dbfd77a9b3 raised")
b = ls.normalize("task 32f628db4c15 raised")
print("T8 hex normalized:", "PASS" if a == b else "FAIL")

ok = all("PASS" in l for l in out.splitlines() if l.startswith("T")) if False else None
print("DONE")
