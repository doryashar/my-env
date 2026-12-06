#!/usr/bin/env python3
"""Contract tests for scripts/tools/captcha_solver.py.

Contract (module docstring): output is a single JSON line
{"answer","backend","ok","latency_ms","raw"}; exit 0 on solve attempt
(ok may be false), 2 on usage/config error — for EVERY backend, including
a hanging cmd-template solver.
Exits 1 if any check fails (safe for tests/run_all_tests.sh).
"""
import importlib.util, json, os, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location(
    "cs", os.path.join(HERE, "..", "scripts", "tools", "captcha_solver.py"))
cs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cs)

TMP = tempfile.mkdtemp(prefix="captcha-test-")
IMG = os.path.join(TMP, "captcha.png")
with open(IMG, "wb") as f:
    f.write(b"\x89PNG\r\n\x1a\n fake")   # never parsed by the cmd backend

FAILS = []


def check(name, cond, extra=""):
    print(f"{name}:", "PASS" if cond else f"FAIL {extra}")
    if not cond:
        FAILS.append(name)


# C1 happy path: last non-empty stdout line is the answer, contract shape
res = cs.solve_cmd(IMG, "prompt", "echo hello; echo AB12")
check("C1 cmd answer is last stdout line", res.get("answer") == "AB12",
      f"(got {res.get('answer')!r})")
check("C1 contract keys + ok", res.get("ok") is True and res.get("backend") == "cmd"
      and "latency_ms" in res and "raw" in res, f"(got {res})")
try:
    json.dumps(res)
    ok_json = True
except (TypeError, ValueError):
    ok_json = False
check("C1 result JSON-serializable", ok_json)

# C2 slow solver: must NOT raise — must return the contract JSON with
# ok=false (a raw TimeoutExpired traceback breaks json.loads(stdout)
# callers and violates "exit 0 on solve attempt").
raised = None
res2 = None
try:
    res2 = cs.solve_cmd(IMG, "prompt", "sleep 5", timeout=1)
except Exception as e:
    raised = e
check("C2 timeout does not raise", raised is None, f"(raised {raised!r})")
timeout_msg = (str(res2.get("raw", "")) + str(res2.get("error", ""))).lower()
check("C2 timeout returns ok=false contract",
      res2 is not None and res2.get("ok") is False
      and ("timeout" in timeout_msg or "timed out" in timeout_msg)
      and res2.get("answer") == "",
      f"(got {res2})")
try:
    json.dumps(res2)
    ok_json2 = True
except (TypeError, ValueError):
    ok_json2 = False
check("C2 timeout result JSON-serializable", ok_json2)

# C3 _clean must strip a literal "json" PREFIX, not the charset {j,o,s,n}
check("C3 fenced json prefix stripped",
      cs._clean("```json\n42") == "42", f"(got {cs._clean('```json\n42')!r})")
check("C3 no charset mangling of non-json fence",
      cs._clean("```output 42") == "output 42",
      f"(got {cs._clean('```output 42')!r})")
check("C3 quoted answer",
      cs._clean('"AB12"') == "AB12", f"(got {cs._clean('\"AB12\"')!r})")


class _FakeResp:
    def __init__(self, body=None, read_raises=None):
        self._body = body
        self._raises = read_raises

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False

    def read(self):
        if self._raises is not None:
            raise self._raises
        return self._body


def _openai_body(content):
    return json.dumps({"choices": [{"message": {"content": content}}]}).encode()


def _with_urlopen(monkey, *a, **kw):
    orig = cs.urllib.request.urlopen
    cs.urllib.request.urlopen = monkey
    try:
        return cs.solve_openai(IMG, "prompt", "http://x", "m", "", timeout=5)
    finally:
        cs.urllib.request.urlopen = orig


# C4 mid-read transport errors must return the contract, not raise
res4 = _with_urlopen(lambda req, timeout=None: _FakeResp(
    read_raises=ConnectionResetError("reset during read")))
check("C4 ConnectionResetError -> ok:false contract",
      isinstance(res4, dict) and res4.get("ok") is False and res4.get("answer") == "",
      f"(got {res4!r})")

import http.client
res4b = _with_urlopen(lambda req, timeout=None: _FakeResp(
    read_raises=http.client.IncompleteRead(b"partial")))
check("C4 IncompleteRead -> ok:false contract",
      isinstance(res4b, dict) and res4b.get("ok") is False,
      f"(got {res4b!r})")

# C5 non-string content (typed part list, some proxies) -> ok:false, no crash
res5 = _with_urlopen(lambda req, timeout=None: _FakeResp(
    body=_openai_body([{"type": "text", "text": "42"}])))
check("C5 list content -> ok:false contract",
      isinstance(res5, dict) and res5.get("ok") is False and res5.get("answer") == "",
      f"(got {res5!r})")

# C6 sanity: normal string content still solves
res6 = _with_urlopen(lambda req, timeout=None: _FakeResp(body=_openai_body("AB12")))
check("C6 string content still solves",
      isinstance(res6, dict) and res6.get("ok") is True and res6.get("answer") == "AB12",
      f"(got {res6!r})")


# C7 the image path is ONE shell word: a file name cannot add commands of its own
import shutil, subprocess
tmpdir7 = tempfile.mkdtemp(prefix="captcha-c7.")
evil = os.path.join(tmpdir7, "a;touch PWNED.png")
with open(evil, "w") as f:
    f.write("AB12")
cwd0 = os.getcwd()
os.chdir(tmpdir7)  # a planted command would land here
try:
    res7 = cs.solve_cmd(evil, "prompt", "cat {image}")
    planted = os.path.exists(os.path.join(tmpdir7, "PWNED.png"))
finally:
    os.chdir(cwd0)
    shutil.rmtree(tmpdir7, ignore_errors=True)
check("C7 command hidden in a file name does not run", not planted)
check("C7 the path still reaches the solver as one word",
      isinstance(res7, dict) and res7.get("answer") == "AB12" and res7.get("ok") is True,
      f"(got {res7!r})")

# C8 the key is never a command-line flag (it would show in the process list)
out8 = subprocess.run([sys.executable, cs.__file__, "solve", IMG, "--api-key", "SECRET"],
                      capture_output=True, text=True)
check("C8 --api-key is refused (environment only)",
      out8.returncode == 2 and "unrecognized" in out8.stderr, f"(rc={out8.returncode})")

# --- summary ---
print(f"\n{len(FAILS)} failure(s)" if FAILS else "\nAll checks passed")
if FAILS:
    for f in FAILS:
        print(f"  FAILED: {f}")
    sys.exit(1)
sys.exit(0)
