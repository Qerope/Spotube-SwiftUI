"""Lyd server: device sync, listening history/stats and a yt-dlp audio cache.

Everything lives in one SQLite database (DATA_DIR/db/spotube.db) so it can be mined later:
  devices      every device that ever connected + its latest player state (handoff)
  tracks       catalog of every track the apps have seen
  plays        one row per listen (who/where/how long/skipped/context), the basis for stats
  entities     synced documents: likes, playlists, saved albums/artists, plugin data (matches, logins), settings
  searches     search history
  cache_files  audio cache index (LRU by last stream)
  audio_log    every audio request (cache hit, latency, errors)
  commands     remote commands between devices (e.g. "pause" when another device takes over)
"""
import asyncio
import hashlib
import json
import logging
import os
import re
import secrets
import shutil
import sqlite3
import threading
import time
import urllib.parse
from collections import Counter, defaultdict
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any, Optional

from fastapi import BackgroundTasks, Depends, FastAPI, HTTPException, Request
from fastapi.responses import FileResponse, HTMLResponse, Response
from pydantic import BaseModel

import seal

VERSION = os.environ.get("LYD_VERSION") or "1.1.0"   # git describe, baked in by deploy.sh
STARTED = time.time()
DATA = Path(os.environ.get("DATA_DIR", "/data"))
CACHE = DATA / "cache"
DBDIR = DATA / "db"
TOKEN = os.environ.get("SPOTUBE_TOKEN", "")
# Pyd device tokens (kinds app and lyd) work here too, checked against Pyd's /v1/me on the shared docker network.
PYD = os.environ.get("PYD_URL", "").rstrip("/")
CACHE_LIMIT = int(float(os.environ.get("CACHE_LIMIT_GB", "0")) * 1e9)
MIN_FREE = int(float(os.environ.get("MIN_FREE_GB", "2")) * 1e9)
ACCEL = os.environ.get("ACCEL_PREFIX")  # nginx internal location serving CACHE, e.g. /spotube-cache/
YTDLP = os.environ.get("YTDLP", "yt-dlp")
# YouTube bot-checks datacenter IPs. YTDLP_PROXY: one or more proxies, comma-separated, tried in order (the first that
# accepts a connection is used; none reachable = direct). E.g. remote-browser's mac-exit SOCKS proxies on your home
# Macs over ZeroTier (socks5://10.147.20.98:1080,...), so downloads come from your home IP, or Cloudflare WARP.
PROXIES = [p.strip() if "://" in p else "socks5://" + p.strip() for p in os.environ.get("YTDLP_PROXY", "").split(",") if p.strip()]


def pick_proxy() -> str:
    import socket, urllib.parse
    for p in PROXIES:
        u = urllib.parse.urlsplit(p)
        try:
            socket.create_connection((u.hostname, u.port or 1080), 1.5).close()
            return p
        except OSError:
            continue
    return ""
COOKIES = DATA / "cookies.txt"            # optional Netscape cookies file for yt-dlp
HELPER_WAIT = 45                           # seconds to wait for a Mac helper to fetch a song YouTube refused us
STREAM_KEY = hashlib.sha256(f"{TOKEN}:audio".encode()).hexdigest()[:32] if TOKEN else ""
VID = re.compile(r"^[A-Za-z0-9_-]{11}$")

log = logging.getLogger("spotube")
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
now = lambda: int(time.time() * 1000)

for d in (CACHE, DBDIR):
    d.mkdir(parents=True, exist_ok=True)
os.chmod(DBDIR, 0o700)

SCHEMA = """
PRAGMA journal_mode=WAL;
CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE IF NOT EXISTS devices(id TEXT PRIMARY KEY, name TEXT, platform TEXT, app_version TEXT,
  first_seen INTEGER, last_seen INTEGER, last_ip TEXT, state TEXT, state_at INTEGER);
CREATE TABLE IF NOT EXISTS tracks(id TEXT PRIMARY KEY, title TEXT, artist TEXT, album TEXT, art TEXT, duration REAL,
  extra TEXT, first_seen INTEGER, last_seen INTEGER);
CREATE TABLE IF NOT EXISTS plays(id INTEGER PRIMARY KEY AUTOINCREMENT, uid TEXT UNIQUE, track_id TEXT, device_id TEXT,
  started_at INTEGER, ended_at INTEGER, listened REAL, duration REAL, completed INTEGER, skipped INTEGER, source TEXT,
  context_id TEXT, context_title TEXT, context_art TEXT, shuffle INTEGER, repeat TEXT, autoplay INTEGER, tz_offset INTEGER);
CREATE INDEX IF NOT EXISTS plays_started ON plays(started_at);
CREATE INDEX IF NOT EXISTS plays_track ON plays(track_id);
CREATE TABLE IF NOT EXISTS entities(kind TEXT, key TEXT, value TEXT, updated_at INTEGER, deleted INTEGER DEFAULT 0,
  seq INTEGER, device_id TEXT, PRIMARY KEY(kind, key));
CREATE INDEX IF NOT EXISTS entities_seq ON entities(seq);
CREATE TABLE IF NOT EXISTS searches(id INTEGER PRIMARY KEY AUTOINCREMENT, q TEXT, device_id TEXT, at INTEGER);
CREATE TABLE IF NOT EXISTS cache_files(video_id TEXT PRIMARY KEY, bytes INTEGER, created_at INTEGER, last_access INTEGER, hits INTEGER DEFAULT 0);
CREATE TABLE IF NOT EXISTS audio_log(id INTEGER PRIMARY KEY AUTOINCREMENT, video_id TEXT, device_id TEXT, at INTEGER,
  cache_hit INTEGER, ms INTEGER, error TEXT);
CREATE TABLE IF NOT EXISTS commands(id INTEGER PRIMARY KEY AUTOINCREMENT, device_id TEXT, cmd TEXT, args TEXT,
  from_device TEXT, created_at INTEGER, done INTEGER DEFAULT 0);
"""


class DB:
    def __init__(self, path: Path):
        self.c = sqlite3.connect(path, check_same_thread=False, isolation_level=None)
        self.c.row_factory = sqlite3.Row
        self.lock = threading.RLock()
        self.c.executescript(SCHEMA)

    def q(self, sql: str, args=()) -> list[sqlite3.Row]:
        with self.lock:
            return self.c.execute(sql, args).fetchall()

    def one(self, sql: str, args=()) -> Optional[sqlite3.Row]:
        r = self.q(sql, args)
        return r[0] if r else None

    def tx(self):
        return _Tx(self)

    def next_seq(self) -> int:
        r = self.one("SELECT value FROM meta WHERE key='seq'")
        s = (int(r["value"]) if r else 0) + 1
        self.c.execute("INSERT OR REPLACE INTO meta VALUES('seq', ?)", (str(s),))
        return s


class _Tx:
    def __init__(self, db: DB):
        self.db = db

    def __enter__(self):
        self.db.lock.acquire()
        self.db.c.execute("BEGIN IMMEDIATE")
        return self.db.c

    def __exit__(self, et, *_):
        self.db.c.execute("ROLLBACK" if et else "COMMIT")
        self.db.lock.release()


db = DB(DBDIR / "spotube.db")
if "helper" not in [r["name"] for r in db.q("PRAGMA table_info(devices)")]:
    db.q("ALTER TABLE devices ADD COLUMN helper INTEGER DEFAULT 0")
if "source" not in [r["name"] for r in db.q("PRAGMA table_info(audio_log)")]:
    db.q("ALTER TABLE audio_log ADD COLUMN source TEXT")   # cache, live (server yt-dlp), helper (a Mac), failed
# video id -> "live" or "helper" until its first stream is logged (the app prefetches, then streams)
fetched_by: dict[str, str] = {}


def upsert_track(c, t: dict):
    if not isinstance(t, dict) or not t.get("id"):
        return
    ts = now()
    c.execute("""INSERT INTO tracks(id,title,artist,album,art,duration,extra,first_seen,last_seen) VALUES(?,?,?,?,?,?,?,?,?)
      ON CONFLICT(id) DO UPDATE SET title=excluded.title, artist=excluded.artist, album=coalesce(excluded.album, album),
      art=coalesce(excluded.art, art), duration=coalesce(excluded.duration, duration), extra=coalesce(excluded.extra, extra),
      last_seen=excluded.last_seen""",
              (t["id"], t.get("title"), t.get("artist"), t.get("album"), t.get("art"), t.get("duration"),
               json.dumps(t.get("extra")) if t.get("extra") else None, ts, ts))


# ---------------------------------------------------------------- auth / app

_pyd_ok: dict[str, tuple] = {}   # sha256(token) -> (last checked, accepted until if Pyd is unreachable, kind)
# Pyd MCP tokens (agents) see the devices and listening history and send play/pause/next; nothing else.
MCP_ROUTES = {("GET", "/v1/devices"), ("GET", "/v1/history"), ("POST", "/v1/command")}


def pyd_token_ok(tok: str, ip: str) -> str | None:
    """The token's Pyd kind when Lyd accepts it, else None."""
    if not PYD or len(tok) < 32:
        return None
    import urllib.error, urllib.request
    h, t = hashlib.sha256(tok.encode()).hexdigest(), time.time()
    checked, until, kind = _pyd_ok.get(h, (0.0, 0.0, None))
    if t < checked + 60:   # a device revoked in Pyd is locked out within a minute
        return kind
    try:
        r = urllib.request.Request(PYD + "/v1/me", headers={"Authorization": "Bearer " + tok, "X-Real-IP": ip})
        with urllib.request.urlopen(r, timeout=5) as resp:
            d = json.load(resp)["device"]
            new = d["kind"]
            if new == "mcp" and d.get("mcp_scope") is not None and "music" not in d["mcp_scope"].split(","):
                new = "mcp-read"   # an agent token without the music family: no commands
    except Exception as e:  # noqa
        if isinstance(e, urllib.error.HTTPError) and e.code in (401, 403):
            _pyd_ok.pop(h, None)
            return None
        # Pyd restarting, down or busy: a token it accepted in the last day keeps working, and isn't asked about for 10 s
        if not kind or t >= until:
            return None
        _pyd_ok[h] = (time.time() - 50, until, kind)
        return kind
    if new not in ("app", "lyd", "mcp", "mcp-read"):
        return None
    _pyd_ok[h] = (t, t + 86400, new)
    return new


def auth(request: Request):
    h = request.headers.get("authorization", "")
    tok = h[7:] if h.lower().startswith("bearer ") else request.query_params.get("k", "")
    if not TOKEN:
        raise HTTPException(401, "server has no token")
    # Audio URLs carry a derived stream key instead of the API token (they end up in logs / player caches).
    if request.url.path.startswith("/v1/audio/") and request.method in ("GET", "HEAD") and secrets.compare_digest(tok, STREAM_KEY):
        return True
    ip = request.headers.get("x-forwarded-for", "").split(",")[-1].strip()   # the last hop is nginx's own view
    if secrets.compare_digest(tok, TOKEN):
        return True
    kind = pyd_token_ok(tok, ip)
    if not kind:
        raise HTTPException(401, "bad token")
    if kind.startswith("mcp") and (request.method, request.url.path) not in MCP_ROUTES - ({("POST", "/v1/command")} if kind == "mcp-read" else set()):
        raise HTTPException(403, "Not allowed")
    return True


ytdlp_version = ""
yt = {"blocked_until": 0.0, "last_ok": 0, "last_error": "", "last_error_at": 0, "server": 0, "helper": 0, "failed": 0, "soundcloud": 0}
BLOCK_SECONDS = 1800  # after YouTube bot-checks the server, go to a Mac helper first for this long


async def refresh_ytdlp_version():
    global ytdlp_version
    try:
        p = await asyncio.create_subprocess_exec(YTDLP, "--version", stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
        out, _ = await asyncio.wait_for(p.communicate(), 20)
        ytdlp_version = out.decode().strip()
    except Exception:  # noqa
        pass


@asynccontextmanager
async def lifespan(_):
    # yt-dlp is pinned in the image; /usr/local/sbin/lyd-rebuild on the host rebuilds it nightly when a new one is out.
    await refresh_ytdlp_version()
    # Files on disk but not indexed (e.g. DB reset) get indexed; index rows without files are dropped.
    files = {p.stem: p for p in CACHE.glob("*.m4a") if "." not in p.stem}
    with db.tx() as c:
        for r in c.execute("SELECT video_id FROM cache_files").fetchall():
            if r["video_id"] not in files:
                c.execute("DELETE FROM cache_files WHERE video_id=?", (r["video_id"],))
        for vid, p in files.items():
            c.execute("INSERT OR IGNORE INTO cache_files VALUES(?,?,?,?,0)", (vid, p.stat().st_size, now(), now()))
    for p in [*CACHE.glob("*.dl*"), *CACHE.glob("*.up*")]:
        p.unlink(missing_ok=True)
    global LOOP
    LOOP = asyncio.get_running_loop()
    warm = asyncio.create_task(warm_loop())
    scrobble = asyncio.create_task(lb_loop()) if LB_TOKEN else None
    lbpl = asyncio.create_task(lb_playlists_loop()) if LB_TOKEN else None
    yield
    warm.cancel()
    for t in (scrobble, lbpl):
        if t:
            t.cancel()


app = FastAPI(title="Lyd server", version=VERSION, lifespan=lifespan)


@app.get("/health")
def health():
    return {"ok": True, "version": VERSION, "ytdlp": ytdlp_version}


# ---------------------------------------------------------------- devices / handoff

class Hello(BaseModel):
    id: str
    name: str = ""
    platform: str = ""
    appVersion: str = ""


@app.post("/v1/hello", dependencies=[Depends(auth)])
def hello(h: Hello, request: Request):
    ip = request.headers.get("x-forwarded-for", request.client.host if request.client else "").split(",")[0].strip()
    ts = now()
    new = not db.one("SELECT 1 FROM devices WHERE id=?", (h.id,))
    with db.tx() as c:
        c.execute("""INSERT INTO devices(id,name,platform,app_version,first_seen,last_seen,last_ip) VALUES(?,?,?,?,?,?,?)
          ON CONFLICT(id) DO UPDATE SET name=excluded.name, platform=excluded.platform, app_version=excluded.app_version,
          last_seen=excluded.last_seen, last_ip=excluded.last_ip""", (h.id, h.name, h.platform, h.appVersion, ts, ts, ip))
    if new:
        rev["devices"] += 1
        notify_all(skip=h.id)
    return {"time": ts, "version": VERSION, "streamKey": STREAM_KEY, "commands": take_commands(h.id), "devices": devices_list(), "cache": cache_info()}


def devices_list():
    out = []
    for r in db.q("SELECT * FROM devices ORDER BY last_seen DESC"):
        d = dict(r)
        d["state"] = json.loads(d["state"]) if d["state"] else None
        out.append(d)
    return out


@app.get("/v1/devices", dependencies=[Depends(auth)])
def devices():
    return devices_list()


class StateIn(BaseModel):
    device: str
    state: dict


@app.put("/v1/state", dependencies=[Depends(auth)])
def put_state(s: StateIn):
    def headline(st):   # what other devices show: the song and whether it plays (not the position)
        q, i = (st or {}).get("queue") or [], (st or {}).get("index") or 0
        cur = q[i] if isinstance(q, list) and 0 <= i < len(q) and isinstance(q[i], dict) else {}
        return cur.get("id") or (cur.get("track") or {}).get("id"), bool((st or {}).get("playing"))
    with db.tx() as c:
        old = c.execute("SELECT state FROM devices WHERE id=?", (s.device,)).fetchone()
        c.execute("UPDATE devices SET state=?, state_at=?, last_seen=? WHERE id=?", (json.dumps(s.state), now(), now(), s.device))
    if headline(json.loads(old["state"]) if old and old["state"] else None) != headline(s.state):
        rev["devices"] += 1
        notify_all(skip=s.device)
    return {"ok": True}


class Command(BaseModel):
    target: str
    cmd: str
    args: dict = {}
    sender: str = ""


@app.post("/v1/command", dependencies=[Depends(auth)])
def command(c: Command):
    with db.tx() as x:
        x.execute("INSERT INTO commands(device_id,cmd,args,from_device,created_at) VALUES(?,?,?,?,?)",
                  (c.target, c.cmd, json.dumps(c.args), c.sender, now()))
    notify(c.target)
    return {"ok": True}


waiters: dict[str, asyncio.Event] = {}
LOOP: asyncio.AbstractEventLoop | None = None    # set at startup; sync routes run in worker threads
rev = {"devices": 0}                             # bumped when a device starts, stops or changes song


def notify(device: str):
    if device in waiters and LOOP:
        try:
            LOOP.call_soon_threadsafe(waiters[device].set)
        except RuntimeError:       # that loop is gone (only in tests, where each request gets its own)
            waiters.pop(device, None)


def notify_all(skip: str = ""):
    for d in list(waiters):
        if d != skip:
            notify(d)


def current_seq() -> int:
    r = db.one("SELECT value FROM meta WHERE key='seq'")
    return int(r["value"]) if r else 0


def take_commands(device: str) -> list[dict]:
    with db.tx() as c:
        rows = [dict(r) for r in c.execute("SELECT id, cmd, args, from_device, created_at FROM commands WHERE device_id=? AND done=0 AND created_at>?",
                                           (device, now() - 120_000)).fetchall()]
        c.execute("UPDATE commands SET done=1 WHERE device_id=? AND done=0", (device,))
    for r in rows:
        r["args"] = json.loads(r["args"]) if r["args"] else {}
    return rows


@app.get("/v1/commands/wait", dependencies=[Depends(auth)])
async def wait_commands(request: Request, device: str, timeout: int = 25, helper: bool = False, since: int = -1, devices: int = -1):
    """Long-poll: returns as soon as a command for `device` arrives (or after `timeout` s with []).
    With `since` (the caller's sync position) it also returns when another device synced a change or `devices` (the
    caller's devices revision) is out of date, as {"commands", "seq", "devices"}; apps then sync instead of polling."""
    db.q("UPDATE devices SET last_seen=?, helper=? WHERE id=?", (now(), int(helper), device))
    global LOOP
    LOOP = asyncio.get_running_loop()
    ev = waiters[device] = asyncio.Event()      # the newest wait for a device is the one that gets woken
    stale = lambda: since >= 0 and (current_seq() > since or (devices >= 0 and devices != rev["devices"]))
    if not (cmds := take_commands(device)) and not stale():
        try:
            await asyncio.wait_for(ev.wait(), min(timeout, 50))
        except asyncio.TimeoutError:
            pass
        # Taking marks them done: only the wait that can still deliver them may (not one whose app left or asked again).
        if waiters.get(device) is ev and not await request.is_disconnected():
            cmds = take_commands(device)
    db.q("UPDATE devices SET last_seen=? WHERE id=?", (now(), device))
    return {"commands": cmds, "seq": current_seq(), "devices": rev["devices"]} if since >= 0 else cmds


# ---------------------------------------------------------------- sync (last-writer-wins documents)

class Change(BaseModel):
    kind: str
    key: str
    value: Any = None
    updatedAt: int
    deleted: bool = False


class SyncIn(BaseModel):
    device: str
    since: int = 0
    changes: list[Change] = []


@app.post("/v1/sync", dependencies=[Depends(auth)])
def sync(s: SyncIn):
    applied, latest = 0, now() + 60_000
    with db.tx() as c:
        for ch in s.changes:
            ch.updatedAt = min(ch.updatedAt, latest)   # a device clock running ahead can't win every later conflict
            cur = c.execute("SELECT updated_at FROM entities WHERE kind=? AND key=?", (ch.kind, ch.key)).fetchone()
            if cur and cur["updated_at"] > ch.updatedAt:
                continue  # we already have something newer
            seq = db.next_seq()
            c.execute("INSERT OR REPLACE INTO entities(kind,key,value,updated_at,deleted,seq,device_id) VALUES(?,?,?,?,?,?,?)",
                      (ch.kind, ch.key, json.dumps(ch.value), ch.updatedAt, int(ch.deleted), seq, s.device))
            if isinstance(ch.value, dict):
                upsert_track(c, ch.value.get("track"))
                for t in ch.value.get("tracks") or []:
                    upsert_track(c, t)
            applied += 1
        rows = c.execute("SELECT * FROM entities WHERE seq>? ORDER BY seq", (s.since,)).fetchall()
        top = c.execute("SELECT value FROM meta WHERE key='seq'").fetchone()
    if applied:
        notify_all(skip=s.device)
    return {
        "seq": int(top["value"]) if top else 0, "applied": applied,
        "changes": [{"kind": r["kind"], "key": r["key"], "value": json.loads(r["value"]) if r["value"] else None,
                     "updatedAt": r["updated_at"], "deleted": bool(r["deleted"])} for r in rows],
    }


# ---------------------------------------------------------------- events / history / stats

class Event(BaseModel):
    type: str
    uid: str = ""
    device: str = ""
    track: Optional[dict] = None
    startedAt: int = 0
    endedAt: int = 0
    listened: float = 0
    duration: float = 0
    completed: bool = False
    skipped: bool = False
    source: str = ""
    contextId: str = ""
    contextTitle: str = ""
    contextArt: str = ""
    shuffle: bool = False
    repeat: str = ""
    autoplay: bool = False
    tzOffset: int = 0
    q: str = ""


@app.post("/v1/events", dependencies=[Depends(auth)])
def events(evs: list[Event]):
    with db.tx() as c:
        for e in evs:
            if e.type == "play" and e.track and e.track.get("id"):   # one without a song can't be kept, and mustn't fail the rest
                upsert_track(c, e.track)
                c.execute("""INSERT OR IGNORE INTO plays(uid,track_id,device_id,started_at,ended_at,listened,duration,completed,skipped,
                  source,context_id,context_title,context_art,shuffle,repeat,autoplay,tz_offset) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                          (e.uid or secrets.token_hex(8), e.track["id"], e.device, e.startedAt, e.endedAt, e.listened, e.duration,
                           int(e.completed), int(e.skipped), e.source, e.contextId, e.contextTitle, e.contextArt, int(e.shuffle),
                           e.repeat, int(e.autoplay), e.tzOffset))
            elif e.type == "search" and e.q.strip():
                c.execute("INSERT INTO searches(q,device_id,at) VALUES(?,?,?)", (e.q.strip(), e.device, e.startedAt or now()))
    return {"ok": True, "count": len(evs)}


# A play is a listen that wasn't skipped, of 30 s or half the song. A 30 s preview standing in for a longer song isn't one.
IS_PLAY = """(coalesce(p.skipped, 0) = 0 AND coalesce(p.listened, 0) >= min(30, coalesce(nullif(p.duration, 0), 60) / 2)
    AND NOT (coalesce(p.source, '') LIKE 'iTunes%' AND coalesce(p.duration, 0) > 31))"""


def track_row(r) -> dict:
    return {"id": r["id"], "title": r["title"], "artist": r["artist"], "album": r["album"], "art": r["art"],
            "duration": r["duration"], "extra": json.loads(r["extra"]) if r["extra"] else None}


@app.get("/v1/plays/tracks", dependencies=[Depends(auth)])
def track_plays():
    """Per-song listening summary for every song ever played (smart playlists, sorting by plays)."""
    rows = db.q(f"""SELECT t.*, sum({IS_PLAY}) plays, coalesce(sum(p.skipped),0) skips, max(p.started_at) last, min(p.started_at) first
        FROM plays p JOIN tracks t ON t.id=p.track_id GROUP BY p.track_id""")
    return [{"track": track_row(r), "plays": r["plays"], "skips": r["skips"], "last": r["last"], "first": r["first"]} for r in rows]


@app.get("/v1/history", dependencies=[Depends(auth)])
def history(limit: int = 100):
    """Most recent listens across all devices, one row per track (latest first)."""
    # by time, not id: a device that was offline sends its plays late (with max(), SQLite takes the other columns from that row)
    rows = db.q("""SELECT t.*, max(p.started_at) started_at, p.device_id, p.context_id, p.context_title, p.context_art FROM plays p
      JOIN tracks t ON t.id=p.track_id GROUP BY p.track_id ORDER BY max(p.started_at) DESC LIMIT ?""", (min(limit, 1000),))
    return [{"track": track_row(r), "at": r["started_at"], "device": r["device_id"],
             "context": {"id": r["context_id"], "title": r["context_title"], "art": r["context_art"]} if r["context_id"] else None}
            for r in rows]


@app.get("/v1/searches", dependencies=[Depends(auth)])
def searches(limit: int = 20):
    return [r["q"] for r in db.q("SELECT q, max(at) a FROM searches GROUP BY lower(q) ORDER BY a DESC LIMIT ?", (limit,))]


@app.get("/v1/stats", dependencies=[Depends(auth)])
def stats(days: int = 30):
    return {"days": days, **listening(now() - days * 86400_000 if days > 0 else 0)}


def listening(since, until=None, year=None):
    """Totals and top lists for plays from `since` (ms) to `until`; with `year`, only plays in that year of the
    listener's local time (each play keeps its own UTC offset)."""
    rows = db.q(f"""SELECT p.*, {IS_PLAY} counts, t.title, t.artist, t.album, t.art, t.duration AS tdur, t.extra FROM plays p
      LEFT JOIN tracks t ON t.id=p.track_id WHERE p.started_at>=? AND p.started_at<? ORDER BY p.started_at""",
                (since, until or 2**62))
    if year:
        rows = [r for r in rows if time.gmtime((r["started_at"] or 0) / 1000 + (r["tz_offset"] or 0)).tm_year == year]
    tracks, artists, albums = defaultdict(lambda: [0, 0.0]), defaultdict(lambda: [0, 0.0]), defaultdict(lambda: [0, 0.0])
    meta, art_of, by_hour, by_day, by_device, by_weekday = {}, {}, [0.0] * 24, Counter(), Counter(), [0.0] * 7
    total, skips = 0.0, 0
    for r in rows:
        mins = (r["listened"] or 0) / 60
        total += mins
        skips += r["skipped"] or 0
        tracks[r["track_id"]][0] += r["counts"]
        tracks[r["track_id"]][1] += mins
        meta[r["track_id"]] = r
        a = (r["artist"] or "").split(", ")[0]
        if a:
            artists[a][0] += r["counts"]
            artists[a][1] += mins
            ex = json.loads(r["extra"]) if r["extra"] else {}
            if ex.get("artistUri"):
                art_of[a] = ex["artistUri"]
        if r["album"]:
            k = (r["album"], a)
            albums[k][0] += r["counts"]
            albums[k][1] += mins
        local = (r["started_at"] or 0) / 1000 + (r["tz_offset"] or 0)
        tm = time.gmtime(local)
        by_hour[tm.tm_hour] += mins
        by_weekday[tm.tm_wday] += mins
        by_day[time.strftime("%Y-%m-%d", tm)] += mins
        by_device[r["device_id"] or "?"] += mins
    names = {r["id"]: r["name"] for r in db.q("SELECT id, name FROM devices")}
    top = lambda d, n: sorted(d.items(), key=lambda kv: (-kv[1][1], -kv[1][0]))[:n]
    return {
        "minutes": round(total, 1), "plays": sum(r["counts"] for r in rows), "uniqueTracks": len(tracks), "uniqueArtists": len(artists),
        "skipRate": round(skips / len(rows), 3) if rows else 0,
        "topTracks": [{"track": track_row({**dict(meta[k]), "id": k, "duration": meta[k]["tdur"]}), "plays": v[0], "minutes": round(v[1], 1)}
                      for k, v in top(tracks, 50)],
        "topArtists": [{"name": k, "id": art_of.get(k), "plays": v[0], "minutes": round(v[1], 1)} for k, v in top(artists, 25)],
        "topAlbums": [{"title": k[0], "artist": k[1], "plays": v[0], "minutes": round(v[1], 1),
                       "art": next((m["art"] for m in meta.values() if m["album"] == k[0]), None)} for k, v in top(albums, 25)],
        "byHour": [round(x, 1) for x in by_hour], "byWeekday": [round(x, 1) for x in by_weekday],
        "byDay": [{"day": d, "minutes": round(m, 1)} for d, m in sorted(by_day.items())],
        "byDevice": [{"device": names.get(d, d), "minutes": round(m, 1)} for d, m in by_device.most_common()],
    }


# ---------------------------------------------------------------- audio cache

inflight: dict[str, asyncio.Task] = {}


def cache_info():
    r = db.one("SELECT count(*) n, coalesce(sum(bytes),0) b FROM cache_files")
    free = shutil.disk_usage(CACHE).free
    # No fixed cap: the cache may grow into all free disk space except MIN_FREE.
    room = r["b"] + max(0, free - MIN_FREE)
    limit = min(CACHE_LIMIT, room) if CACHE_LIMIT else room
    return {"files": r["n"], "bytes": r["b"], "limit": limit, "diskFree": free}


def evict(keep: str = ""):
    """Drop least-recently-streamed files until under the cap and the disk keeps MIN_FREE free. When something else
    fills the disk, songs streamed in the last week stay, until it's nearly full."""
    total = db.one("SELECT coalesce(sum(bytes),0) b FROM cache_files")["b"]
    for r in db.q("SELECT video_id, bytes, last_access FROM cache_files ORDER BY last_access ASC"):
        if not CACHE_LIMIT or total <= CACHE_LIMIT:
            free = shutil.disk_usage(CACHE).free
            if free >= MIN_FREE or (free >= MIN_FREE / 4 and (r["last_access"] or 0) > now() - 7 * 86_400_000):
                break
        if r["video_id"] == keep or r["video_id"] in inflight:
            continue
        (CACHE / f"{r['video_id']}.m4a").unlink(missing_ok=True)
        db.q("DELETE FROM cache_files WHERE video_id=?", (r["video_id"],))
        total -= r["bytes"]
        log.info("evicted %s (%d bytes)", r["video_id"], r["bytes"])


def keep_cookies(jar: Path, at: int, code: Optional[int]):
    """Cookies YouTube renewed during a run that worked replace the file, unless a newer sign-in arrived meanwhile."""
    try:
        if code == 0 and jar.stat().st_size and COOKIES.stat().st_mtime_ns == at:
            shutil.move(jar, COOKIES)
    except OSError:
        pass
    jar.unlink(missing_ok=True)


async def _download(vid: str) -> Path:
    """Server yt-dlp first; when YouTube refuses the server (datacenter IPs get bot-checked), any online
    Mac helper fetches the song and uploads it. While blocked, helpers are asked first to save the wait."""
    dst, tmp = CACHE / f"{vid}.m4a", CACHE / f"{vid}.dl.m4a"
    if time.time() < yt["blocked_until"] and await via_helper(vid):
        yt["helper"] += 1
        fetched_by[vid] = "helper"
        return dst
    proxy = await asyncio.to_thread(pick_proxy)
    # yt-dlp rewrites its cookies file when it ends: each run gets a copy, or two at once read a half-written one
    jar, jar_at = CACHE / f"{vid}.dl.cookies", 0
    try:
        jar_at = COOKIES.stat().st_mtime_ns
        jar.touch(0o600)
        shutil.copyfile(COOKIES, jar)
    except OSError:
        jar.unlink(missing_ok=True)
    extra = (["--proxy", proxy] if proxy else []) + (["--cookies", str(jar)] if jar.exists() else [])
    p = await asyncio.create_subprocess_exec(
        YTDLP, "-q", "--no-warnings", "--no-playlist", "--no-part", "--force-overwrites", "-N", "4", *extra,
        "-f", "bestaudio[ext=m4a]/bestaudio[acodec^=mp4a]", "--ppa", "FixupM4a:-movflags +faststart",
        "-o", str(tmp), f"https://www.youtube.com/watch?v={vid}",
        stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.PIPE)
    try:
        _, err = await asyncio.wait_for(p.communicate(), 150)
    except asyncio.TimeoutError:
        p.kill()
        err = b"ERROR: yt-dlp timed out"
    finally:
        keep_cookies(jar, jar_at, p.returncode)
    if p.returncode != 0 or not tmp.exists():
        msg = [l for l in err.decode(errors="replace").splitlines() if "ERROR" in l]
        tmp.unlink(missing_ok=True)
        detail = (msg[-1] if msg else f"yt-dlp exit {p.returncode}")[:300]
        yt["last_error"], yt["last_error_at"] = detail, now()
        if "not a bot" in detail or "Sign in" in detail or "HTTP Error 429" in detail:
            yt["blocked_until"] = time.time() + BLOCK_SECONDS
        if dst.exists() or await via_helper(vid):
            yt["helper"] += 1
            fetched_by[vid] = "helper"
            return dst
        if await soundcloud(vid, tmp):
            tmp.replace(dst)
            index(vid, dst)
            yt["soundcloud"] += 1
            fetched_by[vid] = "soundcloud"
            return dst
        yt["failed"] += 1
        raise HTTPException(502, detail + ("" if helpers_online() else " (no Mac helper online)"))
    tmp.replace(dst)
    index(vid, dst)
    fetched_by[vid] = "live"
    yt["server"] += 1
    yt["last_ok"] = now()
    yt["blocked_until"] = 0
    return dst


ALT_WORDS = re.compile(r"\b(remix|cover|live|edit|mix|sped|slowed|reverb|instrumental|karaoke|acoustic|version|bootleg|mashup|nightcore|8d)\b")


def _norm(x: str) -> str:
    return " ".join(re.sub(r"[^\w]+", " ", (x or "").lower()).split())


def sc_match(title: str, artist: str, duration: float, cands: list[dict]) -> Optional[dict]:
    """The SoundCloud result that is this song for sure: same length (±3 s), same title once the artist is taken off,
    the artist in the title or as the uploader, and no remix/cover/live words the song itself doesn't have."""
    t, a = _norm(title), _norm(artist)
    for c in cands:
        ct, up = _norm(c.get("title")), _norm(c.get("uploader"))
        bare = ct.removeprefix(a).strip() if ct.startswith(a) else ct
        if (abs((c.get("duration") or 0) - duration) <= 3 and bare == t and (ct.startswith(a) or a == up or a in up)
                and set(ALT_WORDS.findall(ct)) <= set(ALT_WORDS.findall(t))):
            return c
    return None


async def soundcloud(vid: str, out: Path) -> bool:
    """Last resort when YouTube and every Mac helper fail: the same recording from SoundCloud, only on a sure match.
    Saved as m4a like everything else; a 30-second preview (SoundCloud Go tracks) is thrown away."""
    r = db.one("""SELECT t.title, t.artist, t.duration FROM entities e JOIN tracks t ON e.key = 'youtube/m2:' || t.id
                  WHERE e.kind = 'plugin' AND e.deleted = 0 AND e.value = ?""", (json.dumps(vid),))
    if not r or not r["title"] or not r["artist"] or not r["duration"]:
        return False

    async def run(*args, timeout=120):
        p = await asyncio.create_subprocess_exec(*args, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
        try:
            o, _ = await asyncio.wait_for(p.communicate(), timeout)
        except asyncio.TimeoutError:
            p.kill(); return 1, b""
        return p.returncode, o
    try:
        code, o = await run(YTDLP, "-q", "--no-warnings", "-j", f"scsearch5:{r['artist']} {r['title']}")
        cands = [json.loads(l) for l in o.decode(errors="replace").splitlines() if l.startswith("{")]
        c = sc_match(r["title"], r["artist"], r["duration"], cands)
        if not c:
            return False
        raw = out.with_suffix(".sc")
        code, _ = await run(YTDLP, "-q", "--no-warnings", "--no-part", "--force-overwrites", "-f", "bestaudio", "-o", str(raw), c["webpage_url"], timeout=150)
        if code != 0 or not raw.exists():
            return False
        code, _ = await run("ffmpeg", "-v", "error", "-y", "-i", str(raw), "-vn", "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart", "-f", "mp4", str(out))
        raw.unlink(missing_ok=True)
        code2, d = await run("ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", str(out), timeout=30)
        if code != 0 or code2 != 0 or abs(float(d.strip() or 0) - r["duration"]) > 3:
            out.unlink(missing_ok=True)
            return False
        log.info("soundcloud: %s from %s", vid, c["webpage_url"])
        return True
    except Exception as e:  # noqa
        log.info("soundcloud %s: %s", vid, e)
        out.unlink(missing_ok=True)
        return False


def index(vid: str, dst: Path):
    db.q("INSERT OR REPLACE INTO cache_files VALUES(?,?,?,?,0)", (vid, dst.stat().st_size, now(), now()))
    evict(keep=vid)


PREFETCH_TOP = int(os.environ.get("PREFETCH_TOP", "200"))
warm_failed: dict[str, int] = {}    # video id -> when the warm-up last failed on it


def top_uncached(n: int) -> list[str]:
    """Video ids of the most-played songs (of the top PREFETCH_TOP) that aren't cached and didn't fail in the last day."""
    rows = db.q("""SELECT e.value v, count(*) n FROM plays p JOIN entities e ON e.kind='plugin' AND e.deleted=0
        AND e.key='youtube/m2:'||p.track_id GROUP BY p.track_id ORDER BY n DESC LIMIT ?""", (PREFETCH_TOP,))
    failed = {r["video_id"] for r in db.q("SELECT video_id FROM audio_log WHERE error IS NOT NULL AND at>?", (now() - 86_400_000,))}
    failed |= {v for v, t in warm_failed.items() if now() - t < 86_400_000}
    out = []
    for r in rows:
        try:
            vid = json.loads(r["v"])
        except ValueError:
            continue
        if isinstance(vid, str) and VID.match(vid) and vid not in failed and vid not in inflight and not (CACHE / f"{vid}.m4a").exists():
            out.append(vid)
    return out[:n]


async def warm_loop():
    """Keeps the most-played songs cached, so they still play when no home exit or Mac helper is up. It only fetches
    while a home exit answers (YouTube refuses the server's own address), at most 10 songs an hour."""
    await asyncio.sleep(300)
    while True:
        try:
            if PREFETCH_TOP and PROXIES and await asyncio.to_thread(pick_proxy):
                for vid in top_uncached(10):
                    try:
                        await ensure(vid)
                        fetched_by.pop(vid, None)   # cached ahead of time: its first stream is a cache hit
                        log.info("warmed %s", vid)
                    except Exception as e:  # noqa
                        # a refusal (often YouTube's bot check) ends this run: more requests now would only
                        # make it likelier the exit gets flagged for the songs people are actually playing
                        warm_failed[vid] = now()
                        log.info("warm-up stopped at %s: %s", vid, str(getattr(e, "detail", e))[:200])
                        break
        except Exception as e:  # noqa
            log.warning("warm loop: %s", e)
        await asyncio.sleep(3600)


LB_TOKEN = os.environ.get("LISTENBRAINZ_TOKEN", "")
LB_URL = os.environ.get("LISTENBRAINZ_URL", "https://api.listenbrainz.org")
lb = {"sent": 0, "last_error": "", "last_ok": 0}


def lb_pending(limit: int = 100) -> list[sqlite3.Row]:
    """Plays not sent yet that count as a listen (ListenBrainz's rule: 4 minutes, or half the song, at least 30 s)."""
    done = int((db.one("SELECT value FROM meta WHERE key='lb_last'") or {"value": 0})["value"])
    return db.q("""SELECT p.id, p.started_at, t.title, t.artist, t.album, p.duration FROM plays p JOIN tracks t ON t.id = p.track_id
        WHERE p.id > ? AND t.title IS NOT NULL AND t.artist IS NOT NULL AND coalesce(p.listened, 0) >= 30
        AND p.listened >= min(240, coalesce(p.duration, 0) / 2) ORDER BY p.id LIMIT ?""", (done, limit))


def lb_submit() -> int:
    """Sends the next batch of listens; returns how many. The position only moves past listens ListenBrainz took, or
    refused one by one (one it doesn't like must not hold up all the later ones)."""
    rows = lb_pending()
    if rows:
        lb_send(rows)
    return len(rows)


def lb_send(rows: list[sqlite3.Row]):
    import urllib.error, urllib.request
    payload = [{"listened_at": int((r["started_at"] or 0) // 1000), "track_metadata": {
        "artist_name": r["artist"], "track_name": r["title"], **({"release_name": r["album"]} if r["album"] else {}),
        "additional_info": {"media_player": "Lyd", **({"duration_ms": int(r["duration"] * 1000)} if r["duration"] else {})}}} for r in rows]
    req = urllib.request.Request(f"{LB_URL}/1/submit-listens", method="POST", data=json.dumps(
        {"listen_type": "import" if len(rows) > 1 else "single", "payload": payload}).encode(),
        headers={"Authorization": f"Token {LB_TOKEN}", "Content-Type": "application/json"})
    sent = len(rows)
    try:
        urllib.request.urlopen(req, timeout=30).read()
    except urllib.error.HTTPError as e:
        if e.code != 400:
            raise
        if len(rows) > 1:
            lb_send(rows[:len(rows) // 2])
            lb_send(rows[len(rows) // 2:])
            return
        sent = 0
        log.warning("listenbrainz refused play %s: %s", rows[0]["id"], e.read()[:200])
    db.q("INSERT OR REPLACE INTO meta VALUES('lb_last', ?)", (str(rows[-1]["id"]),))
    lb["sent"] += sent; lb["last_ok"] = now(); lb["last_error"] = ""


async def lb_loop():
    """Scrobbles finished plays to ListenBrainz when LISTENBRAINZ_TOKEN is set; history first, then every 2 minutes."""
    while True:
        try:
            while await asyncio.to_thread(lb_submit) == 100:
                await asyncio.sleep(2)
            wait = 120
        except Exception as e:  # noqa
            lb["last_error"] = str(e)[:200]
            log.warning("listenbrainz: %s", e)
            wait = 3600 if "401" in str(e) else 600
        await asyncio.sleep(wait)


LB_LABS = os.environ.get("LISTENBRAINZ_LABS_URL", "https://labs.api.listenbrainz.org")
LB_PATCHES = {"daily-jams": "Daily Jams", "weekly-jams": "Weekly Jams", "weekly-exploration": "Weekly Exploration"}


def _lb_get(url, data=None, auth=True):
    import urllib.request
    h = {"User-Agent": f"Lyd/{VERSION}", **({"Authorization": f"Token {LB_TOKEN}"} if auth else {}),
         **({"Content-Type": "application/json"} if data is not None else {})}
    with urllib.request.urlopen(urllib.request.Request(url, json.dumps(data).encode() if data is not None else None, h), timeout=30) as r:
        return json.load(r)


def lb_track(t: dict, spotify: dict) -> dict:
    """A Lyd Track from a JSPF track: the Spotify id when ListenBrainz knows it (so likes and stats match songs from
    Spotify), else mb:<recording id>. Audio is found by title and artist either way."""
    mbid = (t["identifier"][0] if isinstance(t["identifier"], list) else t["identifier"]).rsplit("/", 1)[-1]
    meta = (t.get("extension") or {}).get("https://musicbrainz.org/doc/jspf#track", {}).get("additional_metadata") or {}
    artist = "".join(a.get("artist_credit_name", "") + a.get("join_phrase", "") for a in meta.get("artists") or []) or t.get("creator", "")
    sid = spotify.get(mbid)
    art = f"https://coverartarchive.org/release/{meta['caa_release_mbid']}/{meta['caa_id']}-500.jpg" if meta.get("caa_id") and meta.get("caa_release_mbid") else None
    return {"id": sid or f"mb:{mbid}", "title": t.get("title", ""), "artist": artist, "album": t.get("album"), "art": art,
            "duration": t["duration"] / 1000 if t.get("duration") else None,
            "extra": {"mbid": mbid, **({"uri": f"spotify:track:{sid}"} if sid else {})}}


def lb_playlists() -> int:
    """Copies the newest ListenBrainz playlist of each kind in LB_PATCHES into Lyd's synced playlists (lb-<kind>);
    returns how many changed. One that was deleted in Lyd stays deleted."""
    user = _lb_get(f"{LB_URL}/1/validate-token")["user_name"]
    lists = _lb_get(f"{LB_URL}/1/user/{urllib.parse.quote(user)}/playlists/createdfor?count=50")["playlists"]
    newest = {}
    for x in lists:
        j = x["playlist"]
        patch = (j.get("extension") or {}).get("https://musicbrainz.org/doc/jspf#playlist", {}).get("additional_metadata", {}) \
            .get("algorithm_metadata", {}).get("source_patch")
        if patch in LB_PATCHES and (patch not in newest or j["date"] > newest[patch]["date"]):
            newest[patch] = j
    changed = 0
    for patch, j in newest.items():
        mb = j["identifier"].rsplit("/", 1)[-1]
        key, seen = f"lb-{patch}", db.one("SELECT value FROM meta WHERE key=?", (f"lb_pl_{patch}",))
        cur = db.one("SELECT deleted FROM entities WHERE kind='playlist' AND key=?", (key,))
        if (seen and seen["value"] == mb) or (cur and cur["deleted"]):
            continue
        tracks = _lb_get(f"{LB_URL}/1/playlist/{mb}")["playlist"].get("track") or []
        mbids = [(t["identifier"][0] if isinstance(t["identifier"], list) else t["identifier"]).rsplit("/", 1)[-1] for t in tracks]
        spotify = {}
        for i in range(0, len(mbids), 100):
            try:
                for r in _lb_get(f"{LB_LABS}/spotify-id-from-mbid/json", [{"recording_mbid": m} for m in mbids[i:i + 100]], auth=False):
                    if r.get("spotify_track_ids"):
                        spotify[r["recording_mbid"]] = r["spotify_track_ids"][0]
            except Exception as e:  # noqa: the playlist still works with mb: ids
                log.warning("listenbrainz labs: %s", e)
        ts = now()
        items = [{"track": lb_track(t, spotify), "added": ts} for t in tracks if t.get("title")]
        value = {"id": key, "name": LB_PATCHES[patch], "notes": j.get("title"), "items": items, "created": ts, "updated": ts}
        with db.tx() as c:
            c.execute("INSERT OR REPLACE INTO entities(kind,key,value,updated_at,deleted,seq,device_id) VALUES('playlist',?,?,?,0,?,'server')",
                      (key, json.dumps(value), ts, db.next_seq()))
            for it in items:
                upsert_track(c, it["track"])
            c.execute("INSERT OR REPLACE INTO meta VALUES(?, ?)", (f"lb_pl_{patch}", mb))
        changed += 1
    if changed:
        notify_all()
    return changed


async def lb_playlists_loop():
    await asyncio.sleep(60)
    while True:
        try:
            if n := await asyncio.to_thread(lb_playlists):
                log.info("listenbrainz: %d playlists updated", n)
        except Exception as e:  # noqa
            log.warning("listenbrainz playlists: %s", e)
        await asyncio.sleep(6 * 3600)


def helpers_online() -> list[str]:
    """Macs that can run yt-dlp and are long-polling right now, most recently seen first."""
    return [r["id"] for r in db.q("SELECT id FROM devices WHERE helper=1 AND last_seen>? ORDER BY last_seen DESC", (now() - 90_000,))]


async def via_helper(vid: str) -> bool:
    """YouTube refused the server (datacenter IP): ask an online Mac to fetch the song and upload it."""
    dst = CACHE / f"{vid}.m4a"
    helpers = helpers_online()
    if not helpers:
        return False
    with db.tx() as c:
        for h in helpers:
            c.execute("INSERT INTO commands(device_id,cmd,args,from_device,created_at) VALUES(?,?,?,?,?)",
                      (h, "fetch", json.dumps({"videoId": vid}), "server", now()))
    for h in helpers:
        notify(h)
    for _ in range(HELPER_WAIT * 4):
        if dst.exists():
            return True
        await asyncio.sleep(0.25)
    return False


@app.put("/v1/audio/{vid}", dependencies=[Depends(auth)])
async def upload(vid: str, request: Request):
    """A device that fetched a song itself (Mac with yt-dlp) shares it with the server cache."""
    if not VID.match(vid):
        raise HTTPException(400, "bad video id")
    dst = CACHE / f"{vid}.m4a"
    if dst.exists():
        return {"stored": False, "reason": "exists"}
    tmp = CACHE / f"{vid}.up{secrets.token_hex(4)}.m4a"
    size = 0
    try:
        with open(tmp, "wb") as f:
            async for chunk in request.stream():
                size += len(chunk)
                if size > 80_000_000:
                    raise HTTPException(413, "too large")
                f.write(chunk)
    except BaseException:   # also a Mac that went to sleep halfway
        tmp.unlink(missing_ok=True)
        raise
    with open(tmp, "rb") as f:
        head = f.read(12)
    if size < 10_000 or head[4:8] != b"ftyp":
        tmp.unlink(missing_ok=True)
        raise HTTPException(400, "not an m4a file")
    tmp.replace(dst)
    index(vid, dst)
    return {"stored": True, "bytes": size}


@app.get("/v1/audio/{vid}/exists", dependencies=[Depends(auth)])
def exists(vid: str):
    return {"exists": VID.match(vid) is not None and (CACHE / f"{vid}.m4a").exists()}


async def ensure(vid: str) -> tuple[Path, bool]:
    dst = CACHE / f"{vid}.m4a"
    if dst.exists():
        return dst, True
    t = inflight.get(vid)
    if not t:
        t = asyncio.create_task(_download(vid))
        inflight[vid] = t
        t.add_done_callback(lambda _: inflight.pop(vid, None))
    return await asyncio.shield(t), False


@app.api_route("/v1/audio/{vid}", methods=["GET", "HEAD"], dependencies=[Depends(auth)])
async def audio(vid: str, request: Request, d: str = ""):
    if not VID.match(vid):
        raise HTTPException(400, "bad video id")
    t0 = time.time()
    rng = request.headers.get("range", "")
    first = not rng or rng.startswith("bytes=0-")
    try:
        path, hit = await ensure(vid)
    except HTTPException as e:
        db.q("INSERT INTO audio_log(video_id,device_id,at,cache_hit,ms,error,source) VALUES(?,?,?,?,?,?,'failed')",
             (vid, d, now(), 0, int((time.time() - t0) * 1000), str(e.detail)))
        raise
    if first:
        db.q("UPDATE cache_files SET last_access=?, hits=hits+1 WHERE video_id=?", (now(), vid))
        db.q("INSERT INTO audio_log(video_id,device_id,at,cache_hit,ms,source) VALUES(?,?,?,?,?,?)",
             (vid, d, now(), int(hit), int((time.time() - t0) * 1000), fetched_by.pop(vid, "cache")))
    if ACCEL and not request.scope.get("sealed"):   # nginx would send the plain file
        return Response(headers={"X-Accel-Redirect": f"{ACCEL}{vid}.m4a", "Content-Type": "audio/mp4",
                                 "Cache-Control": "private, max-age=86400"})
    return FileResponse(path, media_type="audio/mp4")


@app.post("/v1/audio/{vid}/prefetch", dependencies=[Depends(auth)], status_code=202)
async def prefetch(vid: str, bg: BackgroundTasks, wait: bool = False, d: str = ""):
    """Warm the cache. With wait=1 it returns once the file is ready (or the real error), so the
    player can stream it instantly afterwards instead of timing out inside AVPlayer."""
    if not VID.match(vid):
        raise HTTPException(400, "bad video id")
    if wait:
        t0 = time.time()
        try:
            path, hit = await ensure(vid)
        except HTTPException as e:
            db.q("INSERT INTO audio_log(video_id,device_id,at,cache_hit,ms,error,source) VALUES(?,?,?,?,?,?,'failed')",
                 (vid, d, now(), 0, int((time.time() - t0) * 1000), str(e.detail)))
            raise
        return {"ready": True, "bytes": path.stat().st_size, "cached": hit}

    async def run():
        try:
            await ensure(vid)
        except Exception as e:  # noqa
            log.info("prefetch %s failed: %s", vid, e)
    bg.add_task(run)
    return {"queued": True}


@app.get("/v1/cache", dependencies=[Depends(auth)])
def cache():
    return cache_info()


# ---------------------------------------------------------------- dashboard (https://qerope.me/lyd/dashboard, Pyd sign-in)

def _ago(ms) -> str:
    if not ms:
        return "never"
    s = max(0, (now() - int(ms)) / 1000)
    return "just now" if s < 45 else f"{int(s // 60)} min ago" if s < 3600 else f"{int(s // 3600)} h ago" if s < 86400 else f"{int(s // 86400)} d ago"


def _gb(b) -> str:
    return f"{b / 1e9:.2f} GB" if b >= 1e8 else f"{b / 1e6:.1f} MB"


def _e(x) -> str:
    import html
    return html.escape(str(x if x is not None else ""))


AUTH_COOKIES = {"SID", "__Secure-1PSID", "__Secure-3PSID", "SAPISID", "LOGIN_INFO"}


def cookies_expire() -> Optional[int]:
    """When the sign-in in the yt-dlp cookies file runs out (the earliest of its sign-in cookies), as epoch seconds."""
    try:
        lines = COOKIES.read_text(errors="replace").splitlines()
    except OSError:
        return None
    ends = []
    for l in lines:
        f = l.removeprefix("#HttpOnly_").split("\t")
        if len(f) == 7 and f[5] in AUTH_COOKIES and f[4].isdigit() and int(f[4]) > 0 and ("youtube" in f[0] or "google" in f[0]):
            ends.append(int(f[4]))
    return min(ends) if ends else None


def cached_songs() -> list[dict]:
    """Cached files with the song they belong to (via the synced YouTube matches), most recently streamed first."""
    titles = {}
    for r in db.q("""SELECT e.value v, t.title, t.artist FROM entities e JOIN tracks t ON e.key = 'youtube/m2:' || t.id
                     WHERE e.kind='plugin' AND e.key LIKE 'youtube/m2:%' AND e.deleted=0"""):
        try:
            titles.setdefault(json.loads(r["v"]), (r["title"], r["artist"]))
        except Exception:  # noqa
            pass
    return [{**dict(r), "title": titles.get(r["video_id"], (None, None))[0], "artist": titles.get(r["video_id"], (None, None))[1]}
            for r in db.q("SELECT video_id, bytes, created_at, last_access, hits FROM cache_files ORDER BY last_access DESC")]


def dashboard_data() -> dict:
    day, week = now() - 86_400_000, now() - 7 * 86_400_000
    c = cache_info()
    disk = shutil.disk_usage(CACHE)
    online = set(helpers_online())
    devs = []
    for d in devices_list():
        st = d.get("state") or {}
        cur = st.get("current") or {}
        devs.append({"name": d["name"] or d["id"], "platform": d["platform"], "version": d["app_version"], "ip": d["last_ip"],
                     "seen": d["last_seen"], "online": (d["last_seen"] or 0) > now() - 90_000, "helper": d["id"] in online,
                     "playing": bool(st.get("playing")) and (d.get("state_at") or 0) > now() - 600_000,
                     "track": f"{cur.get('title', '')} — {cur.get('artist', '')}" if cur else ""})
    a = db.one("SELECT count(*) n, sum(cache_hit) hits, avg(ms) ms, sum(error IS NOT NULL) errs FROM audio_log WHERE at>?", (day,))
    return {
        "cache": c, "disk": {"total": disk.total, "used": disk.used, "free": disk.free},
        "devices": devs,
        "audio24": {"requests": a["n"], "hits": a["hits"] or 0, "avgMs": int(a["ms"] or 0), "errors": a["errs"] or 0},
        "sources": [dict(r) for r in db.q("""SELECT date(at / 1000, 'unixepoch', 'localtime') day,
            sum(src = 'cache') cache, sum(src IN ('live', 'soundcloud')) live, sum(src = 'helper') helper, sum(src = 'failed') failed
            FROM (SELECT at, coalesce(source, CASE WHEN error IS NOT NULL THEN 'failed' WHEN cache_hit THEN 'cache' ELSE 'live' END) src
                  FROM audio_log WHERE at > ?) GROUP BY day ORDER BY day DESC""", (now() - 14 * 86_400_000,))],
        "audioLog": [dict(r) for r in db.q("""SELECT l.video_id, l.at, l.cache_hit, l.ms, l.error, coalesce(d.name, l.device_id) dev
            FROM audio_log l LEFT JOIN devices d ON d.id=l.device_id ORDER BY l.id DESC LIMIT 25""")],
        "plays": {"day": db.one(f"SELECT count(*) n FROM plays p WHERE started_at>? AND {IS_PLAY}", (day,))["n"],
                  "week": db.one(f"SELECT count(*) n FROM plays p WHERE started_at>? AND {IS_PLAY}", (week,))["n"],
                  "total": db.one(f"SELECT count(*) n FROM plays p WHERE {IS_PLAY}")["n"],
                  "hoursWeek": round((db.one("SELECT coalesce(sum(listened),0) s FROM plays WHERE started_at>?", (week,))["s"]) / 3600, 1)},
        "recentPlays": [dict(r) for r in db.q("""SELECT p.started_at, p.listened, p.skipped, t.title, t.artist, coalesce(d.name, p.device_id) dev
            FROM plays p LEFT JOIN tracks t ON t.id=p.track_id LEFT JOIN devices d ON d.id=p.device_id ORDER BY p.started_at DESC LIMIT 15""")],
        "topWeek": [dict(r) for r in db.q(f"""SELECT t.title, t.artist, count(*) n FROM plays p JOIN tracks t ON t.id=p.track_id
            WHERE p.started_at>? AND {IS_PLAY} GROUP BY p.track_id ORDER BY n DESC LIMIT 10""", (week,))],
        "entities": {r["kind"]: r["n"] for r in db.q("SELECT kind, count(*) n FROM entities WHERE deleted=0 GROUP BY kind")},
        "db": sum(p.stat().st_size for p in DBDIR.glob("*")),
        "cached": cached_songs(),
        "youtube": {**yt, "blocked": time.time() < yt["blocked_until"], "ytdlp": ytdlp_version, "proxy": bool(PROXIES), "cookies": COOKIES.exists(),
                    "cookiesExpire": cookies_expire()},
        "server": {"version": VERSION, "uptime": int(time.time() - STARTED)},
        "listenbrainz": {**lb, "on": bool(LB_TOKEN)},
    }


def recap_data(year):
    """A year in music: listening() for the year plus months, busiest day, longest daily streak and firsts."""
    since = int(time.mktime((year, 1, 1, 0, 0, 0, 0, 0, 0)) - time.timezone - 86400) * 1000   # a day either side: plays carry their own offset
    until = since + (366 + 2) * 86400_000
    d = listening(since, until, year)
    months = [0.0] * 12
    for x in d["byDay"]:
        months[int(x["day"][5:7]) - 1] += x["minutes"]
    days = sorted(x["day"] for x in d["byDay"] if x["minutes"] > 0)
    streak = best = 0
    prev = None
    for day in days:
        t = time.mktime(time.strptime(day, "%Y-%m-%d"))
        streak = streak + 1 if prev is not None and round((t - prev) / 86400) == 1 else 1
        best, prev = max(best, streak), t
    busiest = max(d["byDay"], key=lambda x: x["minutes"], default=None)
    return {**d, "year": year, "byMonth": [round(m, 1) for m in months], "busiestDay": busiest, "daysListened": len(days),
            "streak": best, "topHour": max(range(24), key=lambda h: d["byHour"][h]) if d["minutes"] else None}


def recap_years():
    """Years with plays, newest first (by UTC; fine at a year's edge since the page just lists them)."""
    return [int(r["y"]) for r in db.q("SELECT DISTINCT strftime('%Y', started_at / 1000, 'unixepoch') y FROM plays WHERE started_at > 0 ORDER BY y DESC")]


@app.get("/v1/recap", dependencies=[Depends(auth)])
def recap_json(year: int = 0):
    return recap_data(year or time.gmtime().tm_year)


@app.get("/recap", response_class=HTMLResponse)
def recap(request: Request, year: int = 0):
    if not request.headers.get("x-pyd-user"):
        return HTMLResponse("Not signed in", status_code=401)
    years = recap_years()
    year = year if 2000 <= year <= 2100 else (years[0] if years else time.gmtime().tm_year)
    d = recap_data(year)
    hrs = lambda m: f"{m / 60:,.0f}" if m >= 600 else f"{m / 60:,.1f}"
    rows = lambda items, f: "".join(f(i, x) for i, x in enumerate(items, 1)) or "<tr><td class=muted colspan=9>No plays this year</td></tr>"
    song_rows = rows(d["topTracks"][:10], lambda i, x: f"<tr><td class='muted num'>{i}</td><td>{_e(x['track'].get('title'))}"
                     f"<div class=muted>{_e(x['track'].get('artist'))}</div></td><td class='r num'>{x['plays']}</td></tr>")
    artist_rows = rows(d["topArtists"][:10], lambda i, x: f"<tr><td class='muted num'>{i}</td><td>{_e(x['name'])}</td>"
                       f"<td class='r num'>{hrs(x['minutes'])} h</td></tr>")
    album_rows = rows(d["topAlbums"][:10], lambda i, x: f"<tr><td class='muted num'>{i}</td><td>{_e(x['title'])}<div class=muted>{_e(x['artist'])}</div></td>"
                      f"<td class='r num'>{x['plays']}</td></tr>")
    top = max(d["byMonth"]) or 1
    month_rows = "".join(f"<tr><td class=nw>{time.strftime('%B', (2000, m + 1, 1, 0, 0, 0, 0, 1, 0))}</td><td class=bar>"
                         f"<div class=progress role=progressbar aria-valuenow={round(100 * v / top)} aria-valuemin=0 aria-valuemax=100>"
                         f"<i style='width:{round(100 * v / top)}%'></i></div></td><td class='r num'>{hrs(v)} h</td></tr>"
                         for m, v in enumerate(d["byMonth"]))
    nav = "".join(f"<a href='?year={y}'{' aria-current=page' if y == year else ''}>{y}</a>" for y in years)
    b = d["busiestDay"]
    busy = time.strftime("%-d %B", time.strptime(b["day"], "%Y-%m-%d")) if b else "–"
    sec = lambda n, label: f"<div class=sh><span class=no>{n:02d}</span><span class=label>{label}</span></div>"
    hour = f"{d['topHour']:02d}:00" if d["topHour"] is not None else "–"
    return f"""<!doctype html><html><head><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1">
<title>{year} in music · Lyd</title>{_FAVICON}<style>{_LP_CSS}{_LYD_CSS}
.years a {{ margin-right: 16px; }} .years a[aria-current] {{ color: var(--ink); text-decoration: none; font-weight: 600; }}
td.bar {{ width: 60%; vertical-align: middle; }} td.bar .progress {{ margin: 0; }}</style></head><body>
<header class=nav><div class=wrap><a class=brand href="dashboard"><span class=mark>{_MARK}</span>Lyd</a><span class="years num">{nav}</span></div></header>
<main class=wrap>
<h1 class="title">{year} in music</h1>
<div class=stats>
 <div class="stat key"><span class=label>Listened</span><div class=big>{hrs(d["minutes"])} <small class=muted>hours</small></div><div class=delta>{d["plays"]:,} plays · {d["daysListened"]} days</div></div>
 <div class=stat><span class=label>Songs</span><div class=big>{d["uniqueTracks"]:,}</div><div class=delta>by {d["uniqueArtists"]:,} artists · {round(100 * d["skipRate"])}% skipped</div></div>
 <div class=stat><span class=label>Longest streak</span><div class=big>{d["streak"]} <small class=muted>days</small></div><div class=delta>most often at {hour}</div></div>
 <div class=stat><span class=label>Busiest day</span><div class=big>{busy}</div><div class=delta>{hrs(b["minutes"]) if b else 0} hours</div></div>
</div>
<div class=two><div>{sec(1, "Top songs")}<table class=table>{song_rows}</table></div><div>{sec(2, "Top artists")}<table class=table>{artist_rows}</table></div></div>
<div class=two><div>{sec(3, "Top albums")}<table class=table>{album_rows}</table></div><div>{sec(4, "By month")}<table class=table>{month_rows}</table></div></div>
</main></body></html>"""


@app.get("/v1/dashboard", dependencies=[Depends(auth)])
def dashboard_json():
    return dashboard_data()


_HERE = Path(__file__).parent
_LP_CSS = (_HERE / "letterpress.css").read_text()   # the Letterpress kit (hamed-uikit), copied in by its sync.py
_MARK = (_HERE / "mark-L.svg").read_text().strip()
_FAVICON = '<link rel="icon" type="image/svg+xml" href="data:image/svg+xml,' + urllib.parse.quote((_HERE / "favicon-L.svg").read_text().strip()) + '">'
_LYD_CSS = """
td.muted:first-child, td.r, td.nw { white-space: nowrap; }
.nav .wrap { min-height: 64px; flex-wrap: wrap; gap: 4px 24px; }
main.wrap { padding-bottom: 72px; }
h1.title { font-size: clamp(44px, 7vw, 72px); margin: 48px 0 32px; }
.stats { display: grid; grid-template-columns: repeat(auto-fit, minmax(230px, 1fr)); gap: 24px 32px; border-top: 2px solid var(--ink); padding-top: 16px; margin-bottom: 32px; }
.stats .big { font-size: clamp(30px, 3.4vw, 42px); }
.stats .progress { margin: 10px 0 6px; }
.big small { font: 400 16px var(--serif); }
.r { text-align: right; white-space: nowrap; }
.table td { vertical-align: top; }
.two { display: grid; gap: 0 48px; grid-template-columns: repeat(auto-fit, minmax(min(100%, 440px), 1fr)); }
.sh { margin-top: 48px; }
.foot { margin-top: 48px; }
.signed-out { padding-top: 96px; display: grid; justify-items: start; gap: 20px; }
"""


_FONTS = {f.name for f in (_HERE / "fonts").glob("lp-*.woff2")}


@app.get("/fonts/{name}", include_in_schema=False)   # the kit's CSS loads fonts/ relative to the dashboard
def lp_font(name: str):
    if name not in _FONTS:
        raise HTTPException(404)
    return FileResponse(_HERE / "fonts" / name, media_type="font/woff2", headers={"Cache-Control": "public, max-age=604800"})


@app.get("/dashboard", response_class=HTMLResponse)
def dashboard(request: Request):
    # nginx signs the browser in through Pyd (auth_request) and sets X-Pyd-User; the rest of /spotube/ clears it.
    if not request.headers.get("x-pyd-user"):
        return HTMLResponse(f"""<!doctype html><html><head><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1">
<title>Lyd Server</title>{_FAVICON}<style>{_LP_CSS}{_LYD_CSS}</style></head><body><main class="wrap signed-out">
<span class="mark lg">{_MARK}</span><h1>Not signed in</h1><a class="btn primary" href="/spotube/dashboard">Try again</a></main></body></html>""", status_code=401)
    d = dashboard_data()
    c, dk, y, a, pl = d["cache"], d["disk"], d["youtube"], d["audio24"], d["plays"]
    pct = lambda x, t: min(100, round(100 * x / t)) if t else 0
    up = d["server"]["uptime"]
    hit = f"{round(100 * a['hits'] / a['requests'])}%" if a["requests"] else "–"
    helpers = sum(1 for x in d["devices"] if x["helper"])
    if y["blocked"]:
        yts, ytc = f"Blocked on server · {'using ' + str(helpers) + ' Mac helper' + ('s' if helpers != 1 else '') if helpers else 'no Mac helper online'}", "warn" if helpers else "bad"
    else:
        yts, ytc = ("OK · last server download " + _ago(y["last_ok"])) if y["last_ok"] else "Not tried yet", ""
    rows = lambda items, f: "".join(f(i) for i in items) or "<tr><td class=muted colspan=9>Nothing yet</td></tr>"
    dev_rows = rows(d["devices"], lambda x: f"""<tr><td><span class='dot {"ok" if x["online"] else ""}'></span> {_e(x["name"])}</td>
        <td class=muted>{_e(x["platform"])} {_e(x["version"])}</td><td>{"<span class='tag accent'>helper</span>" if x["helper"] else ""}</td>
        <td>{("▶ " if x["playing"] else "") + _e(x["track"])}</td><td class='muted r'>{_ago(x["seen"])}</td></tr>""")
    log_rows = rows(d["audioLog"], lambda r: f"""<tr><td class=muted>{_ago(r["at"])}</td><td><a href='https://youtu.be/{_e(r["video_id"])}'>{_e(r["video_id"])}</a></td>
        <td>{_e(r["dev"])}</td><td>{"<span class='tag bad'>error</span> " + _e(r["error"]) if r["error"] else ("<span class=tag>cache</span>" if r["cache_hit"] else "<span class='tag warn'>fetched</span>")}</td>
        <td class='muted r'>{r["ms"]} ms</td></tr>""")
    play_rows = rows(d["recentPlays"], lambda r: f"""<tr><td class=muted>{_ago(r["started_at"])}</td><td>{_e(r["title"])}<div class=muted>{_e(r["artist"])}</div></td>
        <td class=nw>{_e(r["dev"])}</td><td class='muted r'>{int((r["listened"] or 0) // 60)}:{int((r["listened"] or 0) % 60):02d}{" · skipped" if r["skipped"] else ""}</td></tr>""")
    cache_rows = rows(d["cached"], lambda r: f"""<tr><td>{_e(r["title"] or "Unknown song")}<div class=muted>{_e(r["artist"] or "")}
        <a class=muted href='https://youtu.be/{_e(r["video_id"])}'>{_e(r["video_id"])}</a></div></td>
        <td class='muted r'>{_gb(r["bytes"])}</td><td class='muted r'>{r["hits"]} plays</td><td class='muted r'>{_ago(r["last_access"])}</td></tr>""")
    src_rows = rows(d["sources"], lambda r: f"""<tr><td class=muted>{_e(r["day"])}</td><td class=r>{r["cache"]}</td><td class=r>{r["live"]}</td>
        <td class=r>{r["helper"]}</td><td class=r>{r["failed"]}</td><td class=r><b>{pct(r["cache"], r["cache"] + r["live"] + r["helper"] + r["failed"])}%</b></td></tr>""")
    top_rows = rows(d["topWeek"], lambda r: f"<tr><td>{_e(r['title'])}<div class=muted>{_e(r['artist'])}</div></td><td class='r'>{r['n']}</td></tr>")
    ent = " · ".join(f"{v} {_e(k)}" for k, v in sorted(d["entities"].items())) or "none"
    meter = lambda v: f"<div class=progress role=progressbar aria-valuenow={v} aria-valuemin=0 aria-valuemax=100><i style='width:{v}%'></i></div>"
    sec = lambda n, label: f"<div class=sh><span class=no>{n:02d}</span><span class=label>{label}</span></div>"
    return f"""<!doctype html><html><head><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1">
<meta http-equiv=refresh content=20><title>Lyd Server</title>{_FAVICON}<style>{_LP_CSS}{_LYD_CSS}</style></head><body>
<header class=nav><div class=wrap><span class=brand><span class=mark>{_MARK}</span>Lyd</span><a href="/lyd/recap">Year in music</a><span class="muted num">{_e(VERSION)} · up {up // 86400}d {up % 86400 // 3600}h {up % 3600 // 60}m · yt-dlp {_e(y["ytdlp"])}</span></div></header>
<main class=wrap>
<h1 class=title>Server</h1>
<div class=stats>
 <div class="stat key"><span class=label>Music cache</span><div class=big>{_gb(c["bytes"])}</div>{meter(pct(c["bytes"], c["limit"]))}<div class=delta>{c["files"]} songs · room for {_gb(c["limit"])} (disk minus {_gb(MIN_FREE)} reserve)</div></div>
 <div class=stat><span class=label>Disk</span><div class=big>{_gb(dk["free"])} free</div>{meter(pct(dk["used"], dk["total"]))}<div class=delta>{_gb(dk["used"])} of {_gb(dk["total"])} used · DB {_gb(d["db"])}</div></div>
 <div class=stat><span class=label>Streaming · 24 h</span><div class=big>{a["requests"]}</div><div class=delta>requests · {hit} from cache · avg {a["avgMs"]} ms · {a["errors"]} errors</div></div>
 <div class=stat><span class=label>Listening</span><div class=big>{pl["day"]} <small class=muted>today</small></div><div class=delta>{pl["week"]} plays · {pl["hoursWeek"]} h this week · {pl["total"]} all time</div></div>
</div>
<div class="alert {ytc or 'ok'}"><span class=label>YouTube</span><span class=msg>{_e(yts)}</span><span class="act muted small">{y["server"]} by server · {y["helper"]} by Mac helpers{f" · {y['soundcloud']} from SoundCloud" if y["soundcloud"] else ""} · {y["failed"]} failed since restart{" · cookies until " + time.strftime("%-d %b %Y", time.gmtime(y["cookiesExpire"])) if y["cookiesExpire"] else ""}</span></div>
{f'<p class="muted small">Last error {_ago(y["last_error_at"])}: {_e(y["last_error"][:140])}</p>' if y["last_error"] else ""}
{(f'<p class="muted small">ListenBrainz: {d["listenbrainz"]["sent"]} sent since restart' + (f', last error: {_e(d["listenbrainz"]["last_error"][:140])}' if d["listenbrainz"]["last_error"] else "") + "</p>") if d["listenbrainz"]["on"] else ""}
{sec(1, "Devices")}<table class=table>{dev_rows}</table>
<div class=two><div>{sec(2, "Recent plays")}<table class=table>{play_rows}</table></div><div>{sec(3, "Top songs · 7 days")}<table class=table>{top_rows}</table></div></div>
{sec(4, "Audio requests")}<table class=table>{log_rows}</table>
{sec(5, "Where songs came from · 14 days")}<table class=table><thead><tr><th>Day</th><th class=r>Cache</th><th class=r>Live</th><th class=r>Mac helper</th><th class=r>Failed</th><th class=r>From cache</th></tr></thead>{src_rows}</table>
{sec(6, f"Cached songs · {c['files']}")}<table class=table>{cache_rows}</table>
<p class="muted small foot">Synced data: {ent}</p>
</main></body></html>"""


def _seal_key() -> bytes:
    """Lasting: the apps have its public half built in, so a lost key means a new release of each."""
    p = DATA / "seal.key"
    try:
        with open(os.open(p, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as f:
            f.write(secrets.token_bytes(32))
    except FileExistsError:
        pass
    return p.read_bytes()


# Last, so it opens sealed requests before anything else here sees them.
app.add_middleware(seal.Sealed, key=_seal_key())
