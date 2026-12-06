#!/usr/bin/env python3
"""Unit tests for log_sentinel.

Hermetic: loads the module directly from the repo and points STATE_FILE at a
fixture in a temp dir — the live ~/.hermes state is never read or written.
Exits 1 if any check fails (safe for tests/run_all_tests.sh).
"""
import importlib.util, io, json, os, subprocess, sys, tempfile
from contextlib import redirect_stderr, redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location(
    "ls", os.path.join(HERE, "..", "scripts", "log_sentinel.py"))
ls = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ls)

TMP = tempfile.mkdtemp(prefix="sentinel-test-")
STATE = os.path.join(TMP, "state.json")
ls.STATE_FILE = STATE          # hermetic — never touch live state

FAILS = []


def check(name, cond, extra=""):
    print(f"{name}:", "PASS" if cond else f"FAIL {extra}")
    if not cond:
        FAILS.append(name)


def write_state(st):
    with open(STATE, "w") as f:
        json.dump(st, f)


def fresh_state(**over):
    st = {"initialized": True, "pending_crit": [], "sigs": {},
          "digest": {}, "restarts": {}, "agent_review_queue": [],
          "agent_arrivals": [], "consec_fails": 0, "last_running": []}
    st.update(over)
    write_state(st)
    return st


# --- ported from the original scripts/sentinel_unit_test.py ---
fresh_state()
s = ls.Sentinel()
check("T1 initialized state is not first_run", not s.first_run)
s.record("test", "crit", "Traceback (most recent call last) totally-fake-error-xyz")
check("T1 new crit fires", len(s.crit_out) == 1)

s.record("test", "minor", "level=error fake-minor-line-xyz")
check("T2 minor accumulates for digest",
      any("fake-minor-line-xyz" in e["line"] for e in s.st["digest"].values()))

buf = io.StringIO()
with redirect_stdout(buf):
    s.run_digest()
out = buf.getvalue()
check("T2c digest cleared", s.st["digest"] == {})

s2 = ls.Sentinel()
s2.tick_fail(); s2.tick_fail(); s2.tick_fail()
check("T5 all-fail counters detectable",
      s2.fails == 3 and s2.total == 3)

s3 = ls.Sentinel()
s3.crit_out.clear()   # pending_crit from T1's save is re-emitted on load
for i in range(6):
    tok = "abcdefghijklmnop"[: i + 4]          # unique LETTER tokens (hex normalize can't merge)
    s3.record("spammy", "crit", f"case-{tok} error line")
check("T6 crit budget caps at 3/tick", len(s3.crit_out) == 3,
      f"(got {len(s3.crit_out)})")

s4 = ls.Sentinel()
s4.record("t7", "minor", "level=error same-line-xyz")
s4.record("t7", "minor", "level=error same-line-xyz")
e = [e for e in s4.st["digest"].values() if "same-line" in e["line"]]
check("T7 minor dup counts", bool(e) and e[0]["count"] == 2)

import hashlib
a = ls.normalize("task 01dbfd77a9b3 raised")
b = ls.normalize("task 32f628db4c15 raised")
check("T8 hex normalized", a == b)

# T9: a corrupt state file must be quarantined LOUDLY (stderr warning +
# .corrupt backup), never silently replaced with {} — a silent {} here wipes
# agent_review_queue/sigs/cooldowns with no trace.
fresh_state()
with open(STATE, "w") as f:
    f.write("{corrupt json!!")
err = io.StringIO()
with redirect_stderr(err):
    s5 = ls.Sentinel()
check("T9 corrupt state quarantined",
      os.path.exists(STATE + ".corrupt") and "unreadable" in err.getvalue(),
      f"(backup={os.path.exists(STATE + '.corrupt')}, stderr={err.getvalue()!r})")

# T10: _save_state fallback must be LIVE: if the state file becomes corrupt
# mid-tick, this tick's queue (in-memory view + pending adds) must survive —
# the disk-wins reload alone would drop everything.
fresh_state(agent_review_queue=[{"ts": 1, "src": "assi-box",
                                 "line": "queued before corruption", "count": 1}])
s6 = ls.Sentinel()
check("T10 setup: in-memory view loaded", len(s6.agent_q) == 1)
with open(STATE, "w") as f:
    f.write("NOT JSON AT ALL{{")
s6.queue_agent_error("agent.tool_executor returned error Traceback boom")
err6 = io.StringIO()
with redirect_stderr(err6):
    s6._save_state()
st = json.load(open(STATE))
lines = [e["line"] for e in st.get("agent_review_queue", [])]
check("T10 save fallback keeps queued entries",
      "queued before corruption" in lines
      and any("tool_executor" in ln for ln in lines),
      f"(saved={lines}, stderr={err6.getvalue()!r})")
check("T10 fallback says so on stderr", "falling back" in err6.getvalue(),
      f"(stderr={err6.getvalue()!r})")

# T11: the FIRST hang happens under the initial 25s timeout — the crit must
# report that actual value, not the fail-fast tmo=8 that the code reassigns
# before building the message.
fresh_state(restarts={"c1": 0}, last_running=["c1"])


def fake_run(cmd, timeout=60, **kw):
    head = " ".join(cmd[:2])
    if head == "docker ps" and "--format" in cmd:
        return subprocess.CompletedProcess(cmd, 0, stdout="c1\n", stderr="")
    if head == "docker ps":
        return subprocess.CompletedProcess(cmd, 0, stdout="id1\n", stderr="")
    if head == "docker inspect":
        return subprocess.CompletedProcess(cmd, 0, stdout="c1|0\n", stderr="")
    if head == "docker logs":
        raise subprocess.TimeoutExpired(cmd=cmd, timeout=timeout)
    return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")


orig_run = ls.run
ls.run = fake_run
try:
    s7 = ls.Sentinel()
    s7.check_docker()
finally:
    ls.run = orig_run
crit_msg = " ".join(s7.crit_out)
check("T11 first-hang crit reports actual timeout",
      "timed out 25s" in crit_msg and "timed out 8s" not in crit_msg,
      f"(crit={s7.crit_out!r})")

# --- summary ---
print(f"\n{len(FAILS)} failure(s)" if FAILS else "\nAll checks passed")
if FAILS:
    for f in FAILS:
        print(f"  FAILED: {f}")
    sys.exit(1)
sys.exit(0)
