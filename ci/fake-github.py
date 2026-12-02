#!/usr/bin/env python3
"""A stand-in for api.github.com and release downloads, for ci/test-updates.sh.
   fake-github.py ROOT PORTFILE
GET /a/b/c?x=y answers ROOT/a/b/c.json (application/json) or the file ROOT/a/b/c; anything else is 404 with GitHub's
JSON. With FAKE_PRIVATE=/repos/owner/name, that repository answers 404 unless "Authorization: Bearer test-token" is
sent, as a private repository does; ROOT/redirects.json maps API asset paths to a download URL on another host
(localhost), and /dl/ refuses requests carrying Authorization (400), as GitHub's file storage does. ETags as GitHub's: If-None-Match answers 304 (logged as "304 <path>"). Every request is appended to
ROOT/requests.log. The chosen port is written to PORTFILE."""
import hashlib, http.server, json, os, sys, urllib.parse

ROOT, PORTFILE = sys.argv[1], sys.argv[2]


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path
        with open(os.path.join(ROOT, "requests.log"), "a") as f:
            f.write(self.path + "\n")
        private = os.environ.get("FAKE_PRIVATE")
        if private and path.startswith(private) and self.headers.get("Authorization") != "Bearer test-token":
            return self._json(404, {"message": "Not Found"})
        if path.startswith("/dl/") and private and self.headers.get("Authorization"):
            return self._json(400, {"message": "storage: only one auth mechanism allowed"})
        try:
            redirects = json.load(open(os.path.join(ROOT, "redirects.json")))
        except (OSError, ValueError):
            redirects = {}
        if path in redirects:
            self.send_response(302); self.send_header("Location", redirects[path]); self.end_headers(); return
        p = os.path.normpath(os.path.join(ROOT, path.lstrip("/")))
        if not p.startswith(os.path.abspath(ROOT)):
            return self.send_error(400)
        for f, ctype in ((p + ".json", "application/json"), (p, "application/octet-stream")):
            if os.path.isfile(f):
                data = open(f, "rb").read()
                etag = '"' + hashlib.sha256(data).hexdigest()[:16] + '"'
                if self.headers.get("If-None-Match") == etag:
                    with open(os.path.join(ROOT, "requests.log"), "a") as lf:
                        lf.write("304 " + self.path + "\n")
                    self.send_response(304); self.send_header("ETag", etag); self.end_headers(); return
                self.send_response(200); self.send_header("Content-Type", ctype); self.send_header("ETag", etag)
                self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
                return
        self._json(404, {"message": "Not Found"})

    def _json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

    def log_message(self, *a):
        pass


s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
with open(PORTFILE, "w") as f:
    f.write(str(s.server_address[1]))
s.serve_forever()
