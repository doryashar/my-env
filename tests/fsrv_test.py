#!/usr/bin/env python3
"""Integration tests for scripts/fleet/fsrv.py — real server, ephemeral port.

Covers the validated parsing/state defects: substring query "parsing",
empty-name crash, GET ?query 404s, and concurrent same-name uploads
interleaving writes into one file handle. Dirs are overridden to a temp
dir (hermetic — never touches /tmp/fsrv or /tmp/fsrv-up contents).
Exits 1 if any check fails (safe for tests/run_all_tests.sh).
"""
import http.server, importlib.util, os, sys, tempfile, threading
import urllib.error, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location(
    "fsrv", os.path.join(HERE, "..", "scripts", "fleet", "fsrv.py"))
fsrv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fsrv)

TMP = tempfile.mkdtemp(prefix="fsrv-test-")
fsrv.FSRV = os.path.join(TMP, "fsrv")     # hermetic overrides
fsrv.UP = os.path.join(TMP, "up")
os.makedirs(fsrv.FSRV, exist_ok=True)
os.makedirs(fsrv.UP, exist_ok=True)

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), fsrv.H)
PORT = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()
BASE = f"http://127.0.0.1:{PORT}"

FAILS = []


def check(name, cond, extra=""):
    print(f"{name}:", "PASS" if cond else f"FAIL {extra}")
    if not cond:
        FAILS.append(name)


def post(path, body=b"hello", headers=None):
    req = urllib.request.Request(BASE + path, data=body, method="POST",
                                 headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


def get(path):
    try:
        with urllib.request.urlopen(BASE + path, timeout=10) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
    except Exception as e:   # crashed handler = dropped connection
        return None, repr(e).encode()


# E1 baseline: simple named upload works
st, _ = post("/up?name=a.txt", b"hello-a")
check("E1 simple named upload -> 200 + saved",
      st == 200 and open(os.path.join(fsrv.UP, "a.txt"), "rb").read() == b"hello-a",
      f"(st={st})")

# E2 the old substring replace() mangled ?filename=x.txt into "filex.txt";
# now unknown params are simply not the name key -> default upload.bin
st, _ = post("/up?filename=x.txt", b"xf")
check("E2 param other than 'name' does not corrupt the filename",
      st == 200 and not os.path.exists(os.path.join(fsrv.UP, "filex.txt"))
      and not os.path.exists(os.path.join(fsrv.UP, "filereport.txt")),
      f"(st={st}, dir={os.listdir(fsrv.UP)})")

# E3 empty ?name= used to open() the upload dir itself -> handler crash
st, raw = post("/up?name=", b"data")
check("E3 empty name -> 400, no crash", st == 400, f"(st={st}, raw={raw!r})")
st, raw = post("/up", b"data")
check("E3b no name at all -> default upload.bin", st == 200,
      f"(st={st}, dir={os.listdir(fsrv.UP)})")

# E4 GET with a query string used to 404 (query never stripped)
with open(os.path.join(fsrv.FSRV, "file.txt"), "wb") as f:
    f.write(b"served")
st, body = get("/file.txt?dl=1")
check("E4 GET ignores query string", st == 200 and body == b"served",
      f"(st={st}, body={body!r})")
st, body = get("/file.txt")
check("E4b plain GET still works", st == 200 and body == b"served", f"(st={st})")

# E5 X-Filename header fallback still honored
st, _ = post("/up", b"hdr", headers={"X-Filename": "h.txt"})
check("E5 X-Filename header honored",
      os.path.exists(os.path.join(fsrv.UP, "h.txt")), f"(dir={os.listdir(fsrv.UP)})")

# E6 path traversal stays blocked
st, _ = post("/up?name=../../evil", b"nope")
check("E6 traversal name basenamed",
      not os.path.exists(os.path.join(TMP, "evil"))
      and os.path.exists(os.path.join(fsrv.UP, "evil")),
      f"(dir={os.listdir(fsrv.UP)})")

# E7 concurrent same-name uploads must not interleave in one file handle
# (old code: two open(dest,'wb') writers on ThreadingHTTPServer threads)
PAY = {i: (b"PK" + bytes([i])) * 131072 for i in range(4)}   # 256KB each
barrier = threading.Barrier(4)
errs = []


def upload(i):
    barrier.wait()
    try:
        post("/up?name=shared.bin", PAY[i])
    except Exception as e:
        errs.append(repr(e))


threads = [threading.Thread(target=upload, args=(i,)) for i in range(4)]
for t in threads:
    t.start()
for t in threads:
    t.join()
data = open(os.path.join(fsrv.UP, "shared.bin"), "rb").read()
intact = any(data == p for p in PAY.values())
check("E7 concurrent same-name uploads -> one intact payload",
      intact and not errs, f"(len={len(data)}, errs={errs[:2]})")

srv.shutdown()

# --- summary ---
print(f"\n{len(FAILS)} failure(s)" if FAILS else "\nAll checks passed")
if FAILS:
    for f in FAILS:
        print(f"  FAILED: {f}")
    sys.exit(1)
sys.exit(0)
