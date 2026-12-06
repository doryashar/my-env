#!/usr/bin/env python3
"""Behaviour tests for the Assi escalation gate (plans/assi-escalation-gate-review.py).

Hermetic: every file the gate reads or writes lives in a temporary directory.
The gate's paths are module attributes, so the test points them there after
loading the module. Exit 1 when any check fails.

ASSI_GATE_PATH runs the checks against another copy of the gate.
"""
import atexit
import contextlib
import importlib.util
import io
import json
import os
import shutil
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
GATE = os.environ.get(
    "ASSI_GATE_PATH",
    os.path.join(HERE, "..", "plans", "assi-escalation-gate-review.py"))

spec = importlib.util.spec_from_file_location("assi_gate", GATE)
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)

FAILED = []
DIRS = []  # temporary directories, removed when the test ends


def _remove_dirs():
    for d in DIRS:
        shutil.rmtree(d, ignore_errors=True)


atexit.register(_remove_dirs)

def check(name, ok, detail=""):
    suffix = f" ({detail})" if detail and not ok else ""
    print(f"{name}: {'PASS' if ok else 'FAIL'}{suffix}")
    if not ok:
        FAILED.append(name)


def run_gate(escalations, events, raw=None):
    """One gate run on fresh files. Returns (exit code, entries, approved, dir)."""
    d = tempfile.mkdtemp(prefix="assi-gate-test.")
    DIRS.append(d)
    esc_path = os.path.join(d, "escalations.json")
    with open(esc_path, "w", encoding="utf-8") as f:
        if raw is not None:
            f.write(raw)
        else:
            json.dump(escalations, f)
    with open(os.path.join(d, "events.jsonl"), "w", encoding="utf-8") as f:
        for ev in events:
            f.write(json.dumps(ev) + "\n")
    gate.ESC = esc_path
    gate.EVENTS = os.path.join(d, "events.jsonl")
    gate.APPROVED_DIR = d
    gate.APPROVED = os.path.join(d, "approved.json")
    with contextlib.redirect_stdout(io.StringIO()):
        rc = gate.main()
    entries = None
    if raw is None:
        with open(esc_path, encoding="utf-8") as f:
            entries = json.load(f)
    approved = None
    if os.path.exists(gate.APPROVED):
        with open(gate.APPROVED, encoding="utf-8") as f:
            approved = json.load(f)
    return rc, entries, approved, d


def has_stamp(entry):
    return "origin_verified" in entry or "verified_task" in entry


def event(mid, me=True, text="restart the thing", chat="chat-1"):
    return {"id": mid, "is_me": me, "text": text, "chat": chat}


# G1: a stamp on an entry that claims nothing is a forgery; it must not survive
rc, entries, approved, _ = run_gate(
    [{"id": "f1", "origin_verified": True, "verified_task": "made up by the agent"}], [])
check("G1 forged stamp is removed", not has_stamp(entries[0]), str(entries[0]))
check("G1 forged entry is not approved", approved == [], str(approved))
check("G1 run exits 0", rc == 0, f"rc={rc}")

# G2: the case named in the security review: a forged stamp on a DONE entry
rc, entries, approved, _ = run_gate(
    [{"id": "f2", "done": True, "origin_verified": True, "verified_task": "made up"}], [])
check("G2 forged stamp on a done entry is removed", not has_stamp(entries[0]), str(entries[0]))
check("G2 done entry is not approved", approved == [], str(approved))

# G3: a real request is approved with the DAEMON's text, not the entry's own
legit = {"id": "ok", "is_me": True, "msg_id": "m1", "text": "something else entirely"}
rc, entries, approved, _ = run_gate([legit], [event("m1", text="  restart the thing  ")])
check("G3 real request is stamped", entries[0].get("origin_verified") is True, str(entries[0]))
check("G3 approved task is the daemon's text",
      entries[0].get("verified_task") == "restart the thing", str(entries[0]))
check("G3 approved list has the task",
      approved == [{"id": "ok", "verified_task": "restart the thing",
                    "verified_from_chat": "chat-1"}], str(approved))

# G4: a claimed request whose message is not recorded as Dor's is rejected
rc, entries, approved, _ = run_gate(
    [{"id": "bad", "is_me": True, "msg_id": "m2"}], [event("m2", me=False)])
check("G4 unproven claim is rejected", entries[0].get("done") is True, str(entries[0]))
check("G4 rejected entry carries no stamp", not has_stamp(entries[0]), str(entries[0]))
check("G4 rejected entry is not approved", approved == [], str(approved))

# G5: a done entry is never approved again, even with a valid message
rc, entries, approved, _ = run_gate(
    [{"id": "d9", "done": True, "is_me": True, "msg_id": "m1"}], [event("m1")])
check("G5 done entry with a valid message is not approved", approved == [], str(approved))

# G6: unreadable input -> exit 1 and an EMPTY approved list (a stale verdict must not survive)
rc, _, approved, _ = run_gate([], [], raw="{not json")
check("G6 unreadable input exits 1", rc == 1, f"rc={rc}")
check("G6 unreadable input approves nothing", approved == [], str(approved))
rc, _, approved, _ = run_gate({"a": "dict, not a list"}, [])
check("G6 non-list input exits 1", rc == 1, f"rc={rc}")
check("G6 non-list input approves nothing", approved == [], str(approved))

# G7: the mode of escalations.json is kept across a rewrite
rc, _, _, d = run_gate([legit], [event("m1")])
os.chmod(gate.ESC, 0o640)
before_mode = os.stat(gate.ESC).st_mode & 0o777
with contextlib.redirect_stdout(io.StringIO()):
    gate.main()
after_mode = os.stat(gate.ESC).st_mode & 0o777
check("G7 file mode is preserved on rewrite", before_mode == after_mode == 0o640,
      f"{oct(before_mode)} -> {oct(after_mode)}")

# G8: a run that changes nothing does not rewrite the file
rc, _, _, d = run_gate([], [])
mtime = os.stat(gate.ESC).st_mtime_ns
with contextlib.redirect_stdout(io.StringIO()):
    rc = gate.main()
check("G8 unchanged file is not rewritten", os.stat(gate.ESC).st_mtime_ns == mtime)
check("G8 still a normal run", rc == 0, f"rc={rc}")

# G9: a file planted at the temporary path is never written through
rc, _, _, d = run_gate([legit], [event("m1")])
victim = os.path.join(d, "victim")
with open(victim, "w") as f:
    f.write("victim content")
os.symlink(victim, gate.ESC + ".tmp")
with open(gate.EVENTS, "w") as f:
    f.write("")  # the stamp must come off now: the file has to be rewritten
with contextlib.redirect_stdout(io.StringIO()):
    rc = gate.main()
with open(victim) as f:
    check("G9 planted symlink target is untouched", f.read() == "victim content")
check("G9 refused write exits 1", rc == 1, f"rc={rc}")
with open(gate.APPROVED) as f:
    check("G9 refused write approves nothing", json.load(f) == [])

# G10: the approved list always reflects the LAST run
rc, entries, approved, d = run_gate([legit], [event("m1")])
check("G10 first run approves one", approved and len(approved) == 1, str(approved))
with open(gate.EVENTS, "w") as f:
    f.write("")  # the message rotated out of the daemon's record
with contextlib.redirect_stdout(io.StringIO()):
    rc = gate.main()
with open(gate.ESC) as f:
    entries = json.load(f)
with open(gate.APPROVED) as f:
    approved = json.load(f)
check("G10 stamp does not outlive the evidence", not has_stamp(entries[0]), str(entries[0]))
check("G10 approved list is empty after the next run", approved == [], str(approved))

print()
if FAILED:
    print(f"{len(FAILED)} failed: " + ", ".join(FAILED))
    sys.exit(1)
print("all checks passed")
