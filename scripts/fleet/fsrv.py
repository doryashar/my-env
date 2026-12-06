#!/usr/bin/env python3
"""Fleet file server (recreated after the 24.11 reboot wiped /tmp).
GET  /<name>  -> serves /tmp/fsrv/<name>
POST /up      -> saves body to /tmp/fsrv-up/<name> (query ?name= or X-Filename header)
Listens 0.0.0.0:8021 (LAN + ZeroTier reach).
"""
import http.server, os, tempfile, urllib.parse

FSRV = "/tmp/fsrv"
UP = "/tmp/fsrv-up"
os.makedirs(UP, exist_ok=True)

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        # strip the query string — /file.txt?dl=1 must serve file.txt, not 404
        name = urllib.parse.unquote(self.path.split("?", 1)[0].lstrip("/")) or "index"
        path = os.path.join(FSRV, os.path.basename(name))
        if not os.path.isfile(path):
            self.send_error(404, "not found")
            return
        data = open(path, "rb").read()
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        if not self.path.startswith("/up"):
            self.send_error(404)
            return
        # REAL query parsing — replace("name=", "") mangled ?filename=x.txt
        # into "filex.txt" and could leave an empty name (open() on the dir)
        qs = urllib.parse.parse_qs(self.path.split("?", 1)[1],
                                   keep_blank_values=True) \
            if "?" in self.path else {}
        raw = (qs.get("name") or [None])[0]
        if raw is not None and not raw.strip():
            # explicitly ?name= (empty) is a client error, not a default case
            self.send_error(400, "bad or missing name")
            return
        name = raw or self.headers.get("X-Filename") or "upload.bin"
        name = os.path.basename(urllib.parse.unquote(name))
        if not name or name in (".", ".."):
            self.send_error(400, "bad or missing name")
            return
        dest = os.path.join(UP, name)
        # upload to a unique tmp file, then atomic-replace: concurrent
        # same-name POSTs each get their own inode — no interleaved writes
        # into one open(dest, "wb") handle, GETs never see a partial file
        clen = int(self.headers.get("Content-Length") or 0)
        fd, tmp = tempfile.mkstemp(dir=UP, prefix=".upload-")
        n = 0
        try:
            with os.fdopen(fd, "wb") as f:
                # honor Content-Length: reading to EOF deadlocks ordinary
                # HTTP clients (they hold the connection open awaiting the
                # response); EOF-loop only for half-closing raw clients
                remaining = clen
                while clen <= 0 or remaining > 0:
                    chunk = self.rfile.read(
                        65536 if clen <= 0 else min(65536, remaining))
                    if not chunk:
                        break
                    f.write(chunk)
                    n += len(chunk)
                    remaining -= len(chunk)
            os.replace(tmp, dest)
        except Exception:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"ok")
        print(f"saved {dest} ({n} bytes)", flush=True)

    def log_message(self, *a):
        pass

if __name__ == "__main__":
    http.server.ThreadingHTTPServer(("0.0.0.0", 8021), H).serve_forever()
