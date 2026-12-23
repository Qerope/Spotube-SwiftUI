"""Run inside the image: docker run --rm -v $PWD/tests:/tests:ro IMAGE sh -c 'pip -q install httpx; python /tests/test_server.py'"""
import json, os, sys, tempfile, threading, time
from http.server import BaseHTTPRequestHandler, HTTPServer
d = tempfile.mkdtemp()
os.environ.update(DATA_DIR=d, SPOTUBE_TOKEN="legacy" * 8, PYD_URL="http://127.0.0.1:28771")
KINDS = {"A" * 43: "app", "L" * 43: "lyd", "Q" * 43: "qued", "M" * 43: "mcp", "R" * 43: "mcp"}
pyd_up = True


class FakePyd(BaseHTTPRequestHandler):
    def do_GET(self):
        tok = self.headers.get("authorization", "")[7:]
        k = KINDS.get(tok)
        self.send_response(200 if k else 401); self.end_headers()
        self.wfile.write(json.dumps({"device": {"kind": k, "mcp_scope": "notify" if tok == "R" * 43 else None}} if k else {}).encode())
    def log_message(self, *a): pass


srv = HTTPServer(("127.0.0.1", 28771), FakePyd)
threading.Thread(target=srv.serve_forever, daemon=True).start()
sys.path.insert(0, os.environ.get("APP", "/app"))
from fastapi.testclient import TestClient
import main

c = TestClient(main.app)
H = lambda t: {"authorization": "Bearer " + t}
assert c.get("/v1/devices", headers=H("legacy" * 8)).status_code == 200, "the shared token still works"
assert c.get("/v1/devices", headers=H("A" * 43)).status_code == 200, "Pyd app token"
assert c.get("/v1/devices", headers=H("L" * 43)).status_code == 200, "Pyd lyd token"
assert c.get("/v1/devices", headers=H("Q" * 43)).status_code == 401, "a qued token is not for Lyd"
assert c.get("/v1/devices", headers=H("X" * 43)).status_code == 401
assert c.get("/v1/devices", headers=H("M" * 43)).status_code == 200, "an mcp token sees devices"
assert c.get("/v1/history", headers=H("M" * 43)).status_code == 200
assert c.post("/v1/sync", headers=H("M" * 43), json={"device": "m", "changes": []}).status_code == 403, "but syncs nothing"
assert c.post("/v1/command", headers=H("M" * 43), json={"target": "nobody", "cmd": "pause"}).status_code == 200
assert c.post("/v1/command", headers=H("R" * 43), json={"target": "nobody", "cmd": "pause"}).status_code == 403, "no music scope"
assert c.get("/v1/devices", headers=H("R" * 43)).status_code == 200
assert c.get("/v1/devices").status_code == 401
# revoked in Pyd: refused once the minute's cache runs out
del KINDS["L" * 43]
main._pyd_ok[main.hashlib.sha256(("L" * 43).encode()).hexdigest()] = (time.time() - 61, time.time() + 86400, "lyd")
assert c.get("/v1/devices", headers=H("L" * 43)).status_code == 401, "revoked"
# Pyd down: a token it accepted recently keeps working, an unknown one does not
srv.shutdown(); srv.server_close()
main._pyd_ok[main.hashlib.sha256(("A" * 43).encode()).hexdigest()] = (time.time() - 61, time.time() + 86400, "app")
assert c.get("/v1/devices", headers=H("A" * 43)).status_code == 200, "Pyd down, known token"
assert c.get("/v1/devices", headers=H("B" * 43)).status_code == 401, "Pyd down, unknown token"
class Busy:   # Pyd answers, but with an error of its own: not a refusal
    def __call__(self, *a, **k): raise urllib.error.HTTPError("", self.code, "", {}, None)
import urllib.error, urllib.request
real_open, busy = urllib.request.urlopen, Busy(); urllib.request.urlopen = busy
for busy.code, want in ((429, 200), (502, 200), (403, 401)):
    main._pyd_ok[main.hashlib.sha256(("A" * 43).encode()).hexdigest()] = (time.time() - 61, time.time() + 86400, "app")
    assert c.get("/v1/devices", headers=H("A" * 43)).status_code == want, busy.code
urllib.request.urlopen = real_open
main._pyd_ok[main.hashlib.sha256(("A" * 43).encode()).hexdigest()] = (time.time() + 3600, time.time() + 86400, "app")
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
with TestClient(main.app) as started:   # runs startup, which reads the yt-dlp version
    assert started.get("/health").json()["ytdlp"]
# long poll: with `since` it answers at once when the caller is behind, and old callers still get a list
behind = c.get("/v1/commands/wait?device=w1&timeout=1&since=0&devices=-1", headers=H("A" * 43)).json()
assert set(behind) == {"commands", "seq", "devices"} and behind["seq"] > 0, behind
assert isinstance(c.get("/v1/commands/wait?device=w1&timeout=1", headers=H("A" * 43)).json(), list)
t0 = time.time(); cur = c.get(f"/v1/commands/wait?device=w1&timeout=1&since={behind['seq']}&devices={behind['devices']}", headers=H("A" * 43)).json()
assert cur["commands"] == [] and time.time() - t0 >= 0.9, "up to date: it waits"
# the devices revision moves when a device changes song or pauses, not when only the position moves
c.post("/v1/hello", json={"id": "w2", "name": "P", "platform": "iOS", "appVersion": "1"}, headers=H("A" * 43))
r0 = main.rev["devices"]
st = lambda tid, playing, pos: {"device": "w2", "state": {"queue": [{"id": tid}], "index": 0, "playing": playing, "position": pos}}
c.put("/v1/state", json=st("s1", True, 1), headers=H("A" * 43)); assert main.rev["devices"] == r0 + 1
c.put("/v1/state", json=st("s1", True, 9), headers=H("A" * 43)); assert main.rev["devices"] == r0 + 1
c.put("/v1/state", json=st("s1", False, 9), headers=H("A" * 43)); assert main.rev["devices"] == r0 + 2
# warm-up: most-played songs that aren't cached, skipping ones that failed today
for i, (tid, vid, n) in enumerate([("t1", "aaaaaaaaaaa", 3), ("t2", "bbbbbbbbbbb", 5), ("t3", "ccccccccccc", 1)]):
    main.db.q("INSERT INTO entities(kind,key,value,updated_at) VALUES('plugin',?,?,0)", (f"youtube/m2:{tid}", json.dumps(vid)))
    for j in range(n):
        main.db.q("INSERT INTO plays(uid,track_id,device_id,started_at) VALUES(?,?,?,?)", (f"w{i}{j}", tid, "d", main.now()))
(main.CACHE / "aaaaaaaaaaa.m4a").write_bytes(b"x")
main.db.q("INSERT INTO audio_log(video_id,device_id,at,cache_hit,ms,error) VALUES('ccccccccccc','d',?,0,0,'refused')", (main.now(),))
assert main.top_uncached(10) == ["bbbbbbbbbbb"], main.top_uncached(10)
# where songs came from: a cache hit, a live fetch (logged once, at its first stream), a failure; old rows without a source
import asyncio
(main.CACHE / "ddddddddddd.m4a").write_bytes(b"x" * 20)
async def fake_dl(vid):
    (main.CACHE / f"{vid}.m4a").write_bytes(b"y" * 20); main.fetched_by[vid] = "live"; return main.CACHE / f"{vid}.m4a"
real_dl, main._download = main._download, fake_dl
A = H("A" * 43)
assert c.get("/v1/audio/ddddddddddd?d=t", headers=A).status_code == 200
assert c.post("/v1/audio/eeeeeeeeeee/prefetch?wait=1&d=t", headers=A).json()["ready"]
assert c.get("/v1/audio/eeeeeeeeeee?d=t", headers=A).status_code == 200
assert c.get("/v1/audio/eeeeeeeeeee?d=t", headers=A).status_code == 200
main._download = real_dl
src = [r["source"] for r in main.db.q("SELECT source FROM audio_log WHERE device_id='t' ORDER BY id")]
assert src == ["cache", "live", "cache"], src
today = main.dashboard_data()["sources"][0]
assert today["cache"] >= 2 and today["live"] >= 1 and today["failed"] >= 1, today
assert "Where songs came from" in c.get("/dashboard", headers={"x-pyd-user": "me"}).text

# year in music: plays count in the year of the listener's local time; streaks, months, busiest day
import calendar
ms = lambda y, mo, d, h=12: calendar.timegm((y, mo, d, h, 0, 0)) * 1000
main.db.q("INSERT INTO tracks(id,title,artist,album) VALUES('r1','Song A','Ann, Bo','Alb'),('r2','Song B','Cy','Alb2')")
for i, (t, at, tz) in enumerate([("r1", ms(2024, 3, 1), 0), ("r1", ms(2024, 3, 2), 0), ("r1", ms(2024, 3, 3), 0), ("r2", ms(2024, 7, 9), 0),
                                 ("r2", ms(2024, 12, 31, 23), 3600), ("r2", ms(2023, 12, 31, 23), 3600)]):
    main.db.q("INSERT INTO plays(uid,track_id,device_id,started_at,listened,tz_offset) VALUES(?,?,?,?,?,?)", (f"y{i}", t, "d", at, 600, tz))
y = main.recap_data(2024)
assert y["plays"] == 5 and y["streak"] == 3 and y["byMonth"][:3] == [10, 0, 30] and y["byMonth"][6] == 10 and y["daysListened"] == 5, y["byMonth"]
assert y["topTracks"][0]["track"]["title"] == "Song A" and y["topArtists"][0]["name"] == "Ann"
assert main.recap_data(2025)["plays"] == 1 and main.recap_data(2023)["plays"] == 0   # 23:00 UTC + 1 h is the next year
assert c.get("/recap?year=2024").status_code == 401
r = c.get("/recap?year=2024", headers={"x-pyd-user": "me"})
assert r.status_code == 200 and "2024 in music" in r.text and "Song A" in r.text and "?year=2023" in r.text, r.text[:300]
assert c.get("/v1/recap?year=2024", headers=A).json()["streak"] == 3
assert c.get("/v1/stats?days=0", headers=A).json()["days"] == 0
assert "/lyd/recap" in c.get("/dashboard", headers={"x-pyd-user": "me"}).text

# plays: not skips, not a few seconds, not a preview of a longer song; the minutes and the history keep them all
main.db.q("INSERT INTO tracks(id,title,artist,album) VALUES('pc','Counted','Dee','Alb3')")
for i, (listened, dur, skipped, src) in enumerate([(200, 200, 0, "Server"), (12, 20, 0, "Cached"), (30, 30, 0, "iTunes (previews)"),
                                                   (30, 200, 0, "iTunes (previews)"), (8, 200, 1, "Server"), (10, 200, 0, "Server")]):
    main.db.q("INSERT INTO plays(uid,track_id,device_id,started_at,listened,duration,skipped,source) VALUES(?,'pc','d',?,?,?,?,?)", (f"pc{i}", ms(2022, 5, 1), listened, dur, skipped, src))
one = next(x for x in c.get("/v1/plays/tracks", headers=A).json() if x["track"]["id"] == "pc")
assert one["plays"] == 3 and one["skips"] == 1, one
y = main.recap_data(2022); assert y["plays"] == y["topTracks"][0]["plays"] == y["topArtists"][0]["plays"] == 3 and y["topTracks"][0]["minutes"] == round(290 / 60, 1), y["topTracks"]

# ListenBrainz playlists: the newest of each kind becomes a synced playlist; Spotify ids when known; deleted stays deleted
X = "https://musicbrainz.org/doc/jspf#"
def jspf(mb, patch, date, n):
    return {"identifier": f"https://listenbrainz.org/playlist/{mb}", "title": f"{patch} for me", "date": date,
            "extension": {X + "playlist": {"additional_metadata": {"algorithm_metadata": {"source_patch": patch}}}},
            "track": [{"identifier": [f"https://musicbrainz.org/recording/rec{i}"], "title": f"T{i}", "creator": "Fallback", "album": "Al",
                       "duration": 191000, "extension": {X + "track": {"additional_metadata": {"artists": [
                           {"artist_credit_name": "Ann", "join_phrase": " feat. "}, {"artist_credit_name": "Bo", "join_phrase": ""}],
                           "caa_id": 7, "caa_release_mbid": "rel"}}}} for i in range(n)]}
LBP = {"pl-new": jspf("pl-new", "weekly-jams", "2026-12-07T00:00:00", 2), "pl-old": jspf("pl-old", "weekly-jams", "2026-11-30T00:00:00", 1),
       "pl-x": jspf("pl-x", "top-discoveries-of-2025", "2026-12-08T00:00:00", 1), "pl-d": jspf("pl-d", "daily-jams", "2026-12-09T00:00:00", 1)}
class FakeLB(BaseHTTPRequestHandler):
    def _send(self, o):
        self.send_response(200); self.end_headers(); self.wfile.write(json.dumps(o).encode())
    def do_GET(self):
        if self.path.endswith("/validate-token"): return self._send({"valid": True, "user_name": "me"})
        if "/playlists/createdfor" in self.path: return self._send({"playlists": [{"playlist": {k: v for k, v in x.items() if k != "track"}} for x in LBP.values()]})
        self._send({"playlist": LBP[self.path.rsplit("/", 1)[-1]]})
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        self._send([{"recording_mbid": b["recording_mbid"], "spotify_track_ids": ["SP0"] if b["recording_mbid"] == "rec0" else []} for b in body])
    def log_message(self, *a): pass
lbs = HTTPServer(("127.0.0.1", 0), FakeLB); threading.Thread(target=lbs.serve_forever, daemon=True).start()
main.LB_URL = main.LB_LABS = f"http://127.0.0.1:{lbs.server_port}"
assert main.lb_playlists() == 2 and main.lb_playlists() == 0, "unchanged playlists aren't rewritten"
sy = {x["key"]: x for x in c.post("/v1/sync", headers=A, json={"device": "z", "since": 0, "changes": []}).json()["changes"] if x["kind"] == "playlist"}
assert set(sy) == {"lb-weekly-jams", "lb-daily-jams"}, set(sy)
wj = sy["lb-weekly-jams"]["value"]
assert wj["name"] == "Weekly Jams" and wj["notes"] == "weekly-jams for me" and len(wj["items"]) == 2 and isinstance(wj["created"], int)
t0, t1 = wj["items"][0]["track"], wj["items"][1]["track"]
assert t0["id"] == "SP0" and t0["extra"]["uri"] == "spotify:track:SP0" and t1["id"] == "mb:rec1" and "uri" not in t1["extra"]
assert t0["artist"] == "Ann feat. Bo" and t0["duration"] == 191 and t0["art"] == "https://coverartarchive.org/release/rel/7-500.jpg"
assert main.db.one("SELECT title FROM tracks WHERE id='mb:rec1'")["title"] == "T1"
c.post("/v1/sync", headers=A, json={"device": "z", "changes": [{"kind": "playlist", "key": "lb-daily-jams", "value": None, "updatedAt": main.now() + 1, "deleted": True}]})
LBP["pl-d2"] = jspf("pl-d2", "daily-jams", "2026-12-10T00:00:00", 3)
assert main.lb_playlists() == 0 and main.db.one("SELECT deleted FROM entities WHERE key='lb-daily-jams'")["deleted"] == 1

# the cookies file's sign-in: its earliest sign-in cookie, ignoring session and unrelated cookies
assert main.cookies_expire() is None
main.COOKIES.write_text("# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t1900000000\tLOGIN_INFO\tx\n"
                        "#HttpOnly_.youtube.com\tTRUE\t/\tTRUE\t1800000000\t__Secure-3PSID\ty\n.youtube.com\tTRUE\t/\tTRUE\t1700000000\tPREF\tz\n"
                        ".youtube.com\tTRUE\t/\tTRUE\t0\tSID\tw\n")
assert main.cookies_expire() == 1800000000 and main.dashboard_data()["youtube"]["cookiesExpire"] == 1800000000
main.COOKIES.unlink()

# ListenBrainz: only real listens go, each once, and a refused batch is sent again later
got, lb_status = [], [200]
class FakeLB(BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        self.send_response(lb_status[0]); self.end_headers(); self.wfile.write(b"{}")
        if lb_status[0] == 200:
            got.append((self.headers["authorization"], body))
    def log_message(self, *a): pass
lbs = HTTPServer(("127.0.0.1", 28772), FakeLB); threading.Thread(target=lbs.serve_forever, daemon=True).start()
main.LB_URL, main.LB_TOKEN = "http://127.0.0.1:28772", "tok"
main.db.q("INSERT INTO meta VALUES('lb_last', (SELECT max(id) FROM plays))")
main.db.q("INSERT OR REPLACE INTO tracks(id,title,artist,album) VALUES('lb1','Song','Band','Record')")
for uid, listened in (("lbA", 200.0), ("lbB", 10.0), ("lbC", 110.0)):
    main.db.q("INSERT INTO plays(uid,track_id,device_id,started_at,listened,duration) VALUES(?,?,?,?,?,?)", (uid, "lb1", "d", 1_700_000_000_000, listened, 210.0))
lb_status[0] = 503
try:
    main.lb_submit(); raise AssertionError("expected an error")
except Exception as e:
    assert "503" in str(e), e
assert not got and len(main.lb_pending()) == 2
lb_status[0] = 200
assert main.lb_submit() == 2 and main.lb_submit() == 0
auth_h, body = got[0]
assert auth_h == "Token tok" and body["listen_type"] == "import" and body["payload"][0]["track_metadata"]["track_name"] == "Song"
assert body["payload"][0]["listened_at"] == 1_700_000_000

# SoundCloud fallback only takes a sure match
C = lambda t, d, u="x": {"title": t, "duration": d, "uploader": u, "webpage_url": t}
m = main.sc_match
assert m("Harder, Better, Faster, Stronger", "Daft Punk", 226.4, [C("Daft Punk - Harder, Better, Faster, Stronger (Far Out Remix)", 228), C("Harder, Better, Faster, Stronger", 226.4, "Daft Punk")])["duration"] == 226.4
assert m("Harder, Better, Faster, Stronger", "Daft Punk", 226.4, [C("Daft Punk - Harder, Better, Faster, Stronger", 233)]) is None    # length
assert m("Harder, Better, Faster, Stronger", "Daft Punk", 226.4, [C("Harder, Better, Faster, Stronger", 226, "Some Fan")]) is None   # who
assert m("Hang On Me - piano version", "St. Vincent", 176, [C("St. Vincent - Hang On Me - piano version", 175)])
assert m("Song", "Band", 200, [C("Band - Song (live)", 200)]) is None

# one listen ListenBrainz refuses doesn't hold up the others
class Picky(FakeLB):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        bad = any(not x["track_metadata"]["track_name"] for x in body["payload"])
        self.send_response(400 if bad else 200); self.end_headers(); self.wfile.write(b"{}")
        if not bad:
            got.extend(x["track_metadata"]["track_name"] for x in body["payload"])
lbs.RequestHandlerClass = Picky; got.clear()
main.db.q("INSERT INTO tracks(id,title,artist) VALUES('lb2','','Band')")
for i, t in enumerate(["lb1", "lb2", "lb1", "lb1"]):
    main.db.q("INSERT INTO plays(uid,track_id,device_id,started_at,listened,duration) VALUES(?,?,?,?,200,210)", (f"p{i}", t, "d", 1_700_000_000_000 + i))
main.lb_submit(); assert got == ["Song"] * 3 and not main.lb_pending(), got

# a play that arrives late doesn't push a newer one out of the history; one without a song doesn't fail the batch
ev = lambda uid, at, **k: {"type": "play", "uid": uid, "device": k.get("dev", "d"), "track": {"id": "hist", "title": "H", "artist": "A"}, "startedAt": at, "contextTitle": uid}
assert c.post("/v1/events", headers=A, json=[ev("new", main.now(), dev="mac"), {"type": "play", "track": {"title": "no id"}}, ev("late", main.now() - 9_000_000)]).status_code == 200
top = c.get("/v1/history?limit=1", headers=A).json()[0]
assert top["track"]["id"] == "hist" and top["device"] == "mac" and top["at"] > main.now() - 60_000, top

# a command goes to the newest wait of a device, not to an old one that gives up
def wait(out, t): out.append(c.get(f"/v1/commands/wait?device=q1&timeout={t}", headers=A).json())
old, new = [], []
a = threading.Thread(target=wait, args=(old, 1)); a.start(); time.sleep(0.3)
b = threading.Thread(target=wait, args=(new, 3)); b.start(); time.sleep(0.2)
main.db.q("INSERT INTO commands(device_id,cmd,args,from_device,created_at) VALUES('q1','pause','{}','x',?)", (main.now(),))
a.join(); b.join(); assert old == [[]] and [x["cmd"] for x in new[0]] == ["pause"], (old, new)

# a disk filled by something else doesn't empty the cache of what was played this week
main.db.q("DELETE FROM cache_files")
for v, age in (("oldoldoldol", 30), ("newnewnewne", 1)):
    (main.CACHE / f"{v}.m4a").write_bytes(b"x"); main.db.q("INSERT INTO cache_files VALUES(?,1,0,?,0)", (v, main.now() - age * 86_400_000))
usage, left = main.shutil.disk_usage, lambda: {r["video_id"] for r in main.db.q("SELECT video_id FROM cache_files")}
main.shutil.disk_usage = lambda p: type("U", (), {"free": main.MIN_FREE - 1})(); main.evict(); assert left() == {"newnewnewne"}, left()
main.shutil.disk_usage = lambda p: type("U", (), {"free": 0})(); main.evict(); assert left() == set()
main.shutil.disk_usage = usage

# yt-dlp gets its own copy of the cookies; renewed ones come back after a run that worked, unless a newer sign-in arrived
import asyncio, stat
fake = main.DATA / "fake-ytdlp"
fake.write_text("""#!/bin/sh
while [ $# -gt 0 ]; do case $1 in --cookies) jar=$2;; -o) out=$2;; esac; shift; done
[ "$jar" != "$COOKIES" ] && [ "$(cat $jar)" = first ] || exit 1
echo renewed > $jar; echo audio > $out
""")
fake.chmod(0o755); main.YTDLP, main.PROXIES = str(fake), []
main.COOKIES.write_text("first"); asyncio.run(main._download("cookiecooki"))
assert main.COOKIES.read_text().strip() == "renewed" and not list(main.CACHE.glob("*.cookies"))
at = main.COOKIES.stat().st_mtime_ns; jar = main.CACHE / "j.dl.cookies"; jar.write_text("stale"); main.keep_cookies(jar, at - 1, 0)
assert main.COOKIES.read_text().strip() == "renewed" and not jar.exists()

print("PASS")
