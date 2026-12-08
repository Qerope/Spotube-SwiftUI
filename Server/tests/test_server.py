"""Run inside the image: docker run --rm -v $PWD/tests:/tests:ro IMAGE sh -c 'pip -q install httpx; python /tests/test_server.py'"""
import json, os, sys, tempfile, threading, time
from http.server import BaseHTTPRequestHandler, HTTPServer
d = tempfile.mkdtemp()
os.environ.update(DATA_DIR=d, SPOTUBE_TOKEN="legacy" * 8, PYD_URL="http://127.0.0.1:18771")
KINDS = {"A" * 43: "app", "L" * 43: "lyd", "Q" * 43: "qued"}
pyd_up = True


class FakePyd(BaseHTTPRequestHandler):
    def do_GET(self):
        k = KINDS.get(self.headers.get("authorization", "")[7:])
        self.send_response(200 if k else 401); self.end_headers()
        self.wfile.write(json.dumps({"device": {"kind": k}} if k else {}).encode())
    def log_message(self, *a): pass


srv = HTTPServer(("127.0.0.1", 18771), FakePyd)
threading.Thread(target=srv.serve_forever, daemon=True).start()
sys.path.insert(0, "/app")
from fastapi.testclient import TestClient
import main

c = TestClient(main.app)
H = lambda t: {"authorization": "Bearer " + t}
assert c.get("/v1/devices", headers=H("legacy" * 8)).status_code == 200, "the shared token still works"
assert c.get("/v1/devices", headers=H("A" * 43)).status_code == 200, "Pyd app token"
assert c.get("/v1/devices", headers=H("L" * 43)).status_code == 200, "Pyd lyd token"
assert c.get("/v1/devices", headers=H("Q" * 43)).status_code == 401, "a qued token is not for Lyd"
assert c.get("/v1/devices", headers=H("X" * 43)).status_code == 401
assert c.get("/v1/devices").status_code == 401
# revoked in Pyd: refused once the minute's cache runs out
del KINDS["L" * 43]
main._pyd_ok[main.hashlib.sha256(("L" * 43).encode()).hexdigest()] = (time.time() - 61, time.time() + 86400)
assert c.get("/v1/devices", headers=H("L" * 43)).status_code == 401, "revoked"
# Pyd down: a token it accepted recently keeps working, an unknown one does not
srv.shutdown(); srv.server_close()
main._pyd_ok[main.hashlib.sha256(("A" * 43).encode()).hexdigest()] = (time.time() - 61, time.time() + 86400)
assert c.get("/v1/devices", headers=H("A" * 43)).status_code == 200, "Pyd down, known token"
assert c.get("/v1/devices", headers=H("B" * 43)).status_code == 401, "Pyd down, unknown token"
# a device clock in the future is pulled back to server time
far = main.now() + 10 * 86_400_000
r = c.post("/v1/sync", headers=H("legacy" * 8), json={"device": "d", "changes": [{"kind": "like", "key": "x", "value": 1, "updatedAt": far}]}).json()
assert r["changes"][0]["updatedAt"] <= main.now() + 60_000, r
r = c.post("/v1/sync", headers=H("legacy" * 8), json={"device": "e", "changes": [{"kind": "like", "key": "x", "value": 2, "updatedAt": main.now() + 61_000}]}).json()
assert r["applied"] == 1, "a later edit from a correct clock still wins"
# dashboard: only through nginx's Pyd sign-in
assert c.get("/dashboard").status_code == 401
assert c.get("/dashboard?k=" + "legacy" * 8).status_code == 401, "the token in the URL no longer opens it"
r = c.get("/dashboard", headers={"x-pyd-user": "abc"})
assert r.status_code == 200 and "<title>Lyd Server</title>" in r.text and "refreshes every" not in r.text
assert "letterpress" in r.text.lower() or "--accent" in r.text, "kit stylesheet inlined"
open("/tmp/dash.html", "w").write(r.text)
with TestClient(main.app) as started:   # runs startup, which reads the yt-dlp version
    assert started.get("/health").json()["ytdlp"]
print("PASS")
