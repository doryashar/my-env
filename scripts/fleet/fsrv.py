#!/usr/bin/env python3
"""Fleet file server (recreated after the 24.11 reboot wiped /tmp).
GET  /<name>  -> serves /tmp/fsrv/<name>
POST /up      -> saves body to /tmp/fsrv-up/<name> (query ?name= or X-Filename header)
Listens 0.0.0.0:8021 (LAN + ZeroTier reach).
"""
import http.server, os, urllib.parse

FSRV = "/tmp/fsrv"
UP = "/tmp/fsrv-up"
os.makedirs(UP, exist_ok=True)

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        name = urllib.parse.unquote(self.path.lstrip("/")) or "index"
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
        name = os.path.basename(urllib.parse.unquote(self.path.split("?", 1)[1].replace("name=", "")) if "?" in self.path else self.headers.get("X-Filename", "upload.bin"))
        dest = os.path.join(UP, name)
        n = 0
        with open(dest, "wb") as f:
            while True:
                chunk = self.rfile.read(65536)
                if not chunk:
                    break
                f.write(chunk)
                n += len(chunk)
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"ok")
        print(f"saved {dest} ({n} bytes)", flush=True)

    def log_message(self, *a):
        pass

if __name__ == "__main__":
    http.server.ThreadingHTTPServer(("0.0.0.0", 8021), H).serve_forever()
