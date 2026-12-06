#!/usr/bin/env python3
"""Safety behaviour of three tools, each with its dependencies stubbed.

- Camoufox mirror installer: nothing is installed unless the archive was
  verified against a digest (the real library is replaced by a stub).
- Yad2 watcher: state is saved only after the report was printed.
- Log sentinel: a second run, while one is still going, steps aside.

Hermetic: temporary directories, stub modules, no network. Exit 1 on failure.
"""
import asyncio
import contextlib
import fcntl
import importlib.util
import io
import json
import os
import runpy
import shutil
import subprocess
import sys
import tempfile
import types

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.join(HERE, "..")
FAILED = []
DIRS = []


def check(name, ok, detail=""):
    suffix = f" ({detail})" if detail and not ok else ""
    print(f"{name}: {'PASS' if ok else 'FAIL'}{suffix}")
    if not ok:
        FAILED.append(name)


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def tmpdir():
    d = tempfile.mkdtemp(prefix="ops-tools-test.")
    DIRS.append(d)
    return d


# --- Camoufox mirror installer -------------------------------------------------
class CorruptedDownload(Exception):
    pass


VERIFY_CALLS = []


def fake_verify(buffer, expected, desc="asset"):
    """Stands in for the library's check: 'good' is the only accepted digest."""
    VERIFY_CALLS.append(expected)
    if expected != "good":
        raise CorruptedDownload("digest mismatch")


def run_installer(install_body, mirror_status=200):
    """Run the installer once with every library it imports stubbed."""
    pkgman = types.ModuleType("camoufox.pkgman")
    pkgman.CorruptedDownload = CorruptedDownload
    pkgman.verify_sha256 = fake_verify
    multiversion = types.ModuleType("camoufox.multiversion")
    multiversion.verify_sha256 = fake_verify      # bound here by a from-import
    requests = types.ModuleType("requests")
    gets = []

    def fake_get(url, **kw):
        gets.append(url)
        if url.startswith("https://ghfast.top/"):   # one mirror that never answers
            raise OSError("mirror down")
        return types.SimpleNamespace(status_code=mirror_status)

    requests.get = fake_get
    pkgman.requests = requests
    camoufox = types.ModuleType("camoufox")
    camoufox.pkgman = pkgman

    class Fetcher:
        def set_version(self, version):
            self.version = version

        def install(self):
            install_body(pkgman, multiversion)

    pkgman.CamoufoxFetcher = Fetcher
    for name, module in (("camoufox", camoufox), ("camoufox.pkgman", pkgman),
                         ("camoufox.multiversion", multiversion), ("requests", requests)):
        sys.modules[name] = module
    argv = sys.argv
    sys.argv = ["camoufox_fetch_mirror.py"]
    try:
        runpy.run_path(os.path.join(REPO, "scripts/tools/camoufox_fetch_mirror.py"),
                       run_name="__main__")
    finally:
        sys.argv = argv
        for name in ("camoufox", "camoufox.pkgman", "camoufox.multiversion", "requests"):
            sys.modules.pop(name, None)
    return requests, gets


def raises_corrupted(body):
    try:
        run_installer(body)
    except CorruptedDownload:
        return True
    except Exception as e:  # any other failure means the test is wrong
        raise
    return False


print("--- camoufox mirror installer")
VERIFY_CALLS.clear()
check("V1 no published digest refuses the install (called through multiversion)",
      raises_corrupted(lambda pm, mv: mv.verify_sha256(b"archive", None, desc="Camoufox v1")))
check("V1 no published digest refuses the install (called through pkgman)",
      raises_corrupted(lambda pm, mv: pm.verify_sha256(b"archive", None, desc="Camoufox v1")))
try:
    run_installer(lambda pm, mv: mv.verify_sha256(b"archive", "good", desc="Camoufox v1"))
    v2 = True
except CorruptedDownload:
    v2 = False
check("V2 a matching digest installs as before", v2)
check("V2 the library's own check still runs",
      raises_corrupted(lambda pm, mv: mv.verify_sha256(b"archive", "wrong", desc="Camoufox v1")))

requests, gets = run_installer(lambda pm, mv: None)
requests.get("https://github.com/daijro/camoufox/releases/download/v1/x.zip")
github_calls = [u for u in gets if u.startswith("https://ghproxy.net/")]
check("V4 a github.com download goes to the mirrors first",
      gets and gets[0] == "https://ghproxy.net/https://github.com/daijro/camoufox/releases/download/v1/x.zip",
      str(gets[:2]))
check("V4 and stops at the first mirror that answers",
      len(gets) == 1 and gets[0].startswith("https://ghproxy.net/https://github.com/"), str(gets))
GITHUB_URL = "https://github.com/daijro/camoufox/releases/download/v1/x.zip"
MIRROR_ORDER = ["ghproxy.net", "gh-proxy.com", "ghfast.top", "github.moeyy.xyz", "hub.gitmirror.com"]
requests, gets = run_installer(lambda pm, mv: None, mirror_status=503)
requests.get(GITHUB_URL)
tried = [g.split("/")[2] for g in gets]
check("V4 when a mirror fails, every mirror is tried in order",
      tried == MIRROR_ORDER + ["github.com"], str(tried))
check("V4 the direct URL is the last resort",
      gets[-1] == GITHUB_URL and gets.count(GITHUB_URL) == 1, str(gets[-1:]))
n = len(gets)
requests.get("https://api.github.com/repos/daijro/camoufox/releases")
check("V4 other hosts (the API that publishes the digests) are never mirrored",
      len(gets) == n + 1 and gets[-1] == "https://api.github.com/repos/daijro/camoufox/releases",
      str(gets[-1:]))

# --- Yad2 watcher: save after the report --------------------------------------
print("--- yad2 watcher")
yad2 = load("yad2_ra_watch", os.path.join(REPO, "scripts/yad2_ra_watch.py"))
LISTING = {"ptype": "בית פרטי", "section": "buy", "price": 100, "street": "s",
           "rnum": 2, "sqm": 20, "rooms": 5, "url": "http://example.invalid/x",
           "agency": "a"}


def run_watcher(current, kill_in_snapshots=False):
    """One run of main() with scrape, snapshots and save replaced by recorders."""
    d = tmpdir()
    state = os.path.join(d, "state.json")
    with open(state, "w", encoding="utf-8") as f:
        json.dump({"seen": {"old1": dict(LISTING, rnum=1)}, "archive": {}}, f)
    yad2.STATE_FILE = state
    events = []

    async def fake_scrape():
        return current, False

    async def fake_snapshots(lids):
        if kill_in_snapshots:
            raise SystemExit(9)   # the cron's kill lands in the slow phase
        return {}

    yad2.scrape = fake_scrape
    yad2.fetch_snapshots = fake_snapshots
    yad2.save_state = lambda st: events.append("save")
    yad2.print = lambda *a, **k: events.append("print")
    with contextlib.redirect_stdout(io.StringIO()):
        try:
            yad2.main()
        except SystemExit as e:
            events.append(f"killed({e.code})")
    return events


events = run_watcher({"new1": dict(LISTING)})
check("Y1 a new listing is reported, THEN the state is saved", events == ["print", "save"],
      str(events))
events = run_watcher({"new1": dict(LISTING)}, kill_in_snapshots=True)
check("Y2 a run killed before the report has not saved the state",
      events == ["killed(9)"], str(events))
events = run_watcher({"old1": dict(LISTING, rnum=1)})
check("Y3 nothing to report: the state is saved and nothing is printed", events == ["save"],
      str(events))

# --- Log sentinel run lock -----------------------------------------------------
print("--- log sentinel run lock")
d = tmpdir()
state = os.path.join(d, "log-sentinel-state.json")
lock = open(state + ".lock", "w")
fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)   # as a still-running tick holds it
p = subprocess.run([sys.executable, os.path.join(REPO, "scripts/log_sentinel.py"), "check"],
                   env=dict(os.environ, LOG_SENTINEL_STATE=state),
                   capture_output=True, text=True, timeout=120)
check("L1 a second run exits 0 while a run is still going", p.returncode == 0,
      f"rc={p.returncode} {p.stderr[-200:]}")
check("L1 it prints nothing for cron", p.stdout == "", repr(p.stdout[:120]))
check("L1 it says why on stderr", "another run is still going" in p.stderr, p.stderr[-200:])
check("L1 it does not touch the state", not os.path.exists(state))
lock.close()

for d in DIRS:
    shutil.rmtree(d, ignore_errors=True)

print()
if FAILED:
    print(f"{len(FAILED)} failed: " + ", ".join(FAILED))
    sys.exit(1)
print("all checks passed")
