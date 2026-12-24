"""Requests sealed between a client and this server: whatever opens the TLS on the way (Cloudflare, a proxy) sees
only sealed bytes. The same file runs in Pyd and Lyd; clients: Seal.swift, cli/pyd.py.

A client makes a one-off X25519 key per request and combines it with the server's lasting one, which it has built in.
Header X-Seal: base64 of the one-off public key. A frame is a 4-byte length and a ChaCha20-Poly1305 box; the nonce is
the frame's number and whether it is the last one, so frames can't be cut off, dropped or reordered.
Up:   {"ts","m","p","h"} then the body.   Down: {"s","h"} then the body.
WebSockets: the first frame up is in X-Seal-Hello (base64), then each message is one box: a type byte and the data.
"""
import base64
import json
import time
from urllib.parse import unquote

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

SKEW = 600
MAX_FRAME = 4 << 20
CHUNK = 256 << 10
# What a sealed request may say about itself. Anything nginx vouches for (addresses, who is signed in) comes from outside.
INNER = {"authorization", "content-type", "content-length", "range", "accept", "if-none-match", "if-modified-since", "if-range",
         "idempotency-key", "x-pyd-app", "x-pyd-proof", "x-qued-version"}
OUTER = {b"host", b"x-real-ip", b"x-forwarded-for", b"x-forwarded-proto", b"x-request-id", b"user-agent", b"cf-ipcountry"}


class Box:
    def __init__(self, key):
        self.c, self.n = ChaCha20Poly1305(key), 0

    def _nonce(self, last):
        self.n += 1
        return (self.n - 1).to_bytes(11, "big") + bytes([last])

    def seal(self, data, last=False):
        return self.c.encrypt(self._nonce(last), bytes(data), None)

    def frame(self, data, last=False):
        b = self.seal(data, last)
        return len(b).to_bytes(4, "big") + b

    def open(self, box, last=False):
        return self.c.decrypt(self._nonce(last), bytes(box), None)

    def open_any(self, box):
        """(data, last): the frame says which it is by the nonce it opens with."""
        n = self.n
        try:
            return self.open(box), False
        except Exception:
            self.n = n
            return self.open(box, True), True


class Sealed:
    def __init__(self, app, key: bytes):
        self.app, self.key, self.seen = app, X25519PrivateKey.from_private_bytes(key), {}
        self.pub = public(key)

    def boxes(self, header: bytes):
        theirs = base64.b64decode(header, validate=True)
        shared = self.key.exchange(X25519PublicKey.from_public_bytes(theirs))
        k = HKDF(hashes.SHA256(), 64, theirs + self.pub, b"seal1").derive(shared)
        return Box(k[:32]), Box(k[32:])

    def fresh(self, header, hello):
        # shortcut: forgotten at a restart, so a request recorded in the 10 minutes before one could run again (Pyd's
        # Idempotency-Key still catches its writes); keep them on disk if that ever matters
        t = time.time()
        if not abs(t - float(hello["ts"])) < SKEW or header in self.seen:
            raise ValueError("stale or repeated")
        if len(self.seen) > 20000:
            self.seen = {k: at for k, at in self.seen.items() if t - at < 2 * SKEW}
        self.seen[header] = t

    def inner(self, scope, hello):
        path, _, query = str(hello["p"]).partition("?")
        if not path.startswith("/"):
            raise ValueError("path")
        h = [(k, v) for k, v in scope["headers"] if k in OUTER]
        h += [(k.lower().encode(), str(v).encode("latin-1")) for k, v in (hello.get("h") or {}).items() if k.lower() in INNER]
        return {**scope, "path": unquote(path), "raw_path": path.encode(), "query_string": query.encode(), "headers": h, "sealed": True}

    async def __call__(self, scope, receive, send):
        header = dict(scope["headers"]).get(b"x-seal") if scope["type"] in ("http", "websocket") else None
        if header is None:
            return await self.app(scope, receive, send)
        await (self.http if scope["type"] == "http" else self.socket)(scope, receive, send, header)

    async def http(self, scope, receive, send, header):
        buf, more = bytearray(), True

        async def frame():
            """The next box, or None when the client went away or stopped short."""
            nonlocal more
            while True:
                if len(buf) >= 4:
                    n = int.from_bytes(buf[:4], "big")
                    if not 16 <= n <= MAX_FRAME:
                        raise ValueError("frame")
                    if len(buf) >= 4 + n:
                        b = bytes(buf[4:4 + n])
                        del buf[:4 + n]
                        return b
                if not more:
                    return None
                m = await receive()
                if m["type"] == "http.disconnect":
                    more = False
                    return None
                buf.extend(m.get("body", b""))
                more = m.get("more_body", False)

        try:
            up, down = self.boxes(header)
            hello = json.loads(up.open(await frame() or b""))
            self.fresh(header, hello)
            inner = {**self.inner(scope, hello), "method": str(hello["m"]).upper()}
        except Exception:   # not for this server's key, or not from now
            await send({"type": "http.response.start", "status": 421, "headers": [(b"content-length", b"0"), (b"cache-control", b"no-store")]})
            return await send({"type": "http.response.body", "body": b""})
        done = False

        async def inner_receive():
            nonlocal done
            if done:
                while (await receive())["type"] != "http.disconnect":
                    pass
                return {"type": "http.disconnect"}
            try:
                b = await frame()
                if b is None:
                    raise ValueError("cut short")
                data, done = up.open_any(b)
            except Exception:
                done = True
                return {"type": "http.disconnect"}
            return {"type": "http.request", "body": data, "more_body": not done}

        async def inner_send(m):
            if m["type"] == "http.response.start":
                head = {"s": m["status"], "h": {k.decode("latin-1"): v.decode("latin-1") for k, v in m.get("headers", [])}}
                await send({"type": "http.response.start", "status": 200, "headers": [
                    (b"content-type", b"application/octet-stream"), (b"cache-control", b"no-store"), (b"x-accel-buffering", b"no")]})
                await send({"type": "http.response.body", "body": down.frame(json.dumps(head).encode()), "more_body": True})
            elif m["type"] == "http.response.body":
                data, last = m.get("body", b""), not m.get("more_body", False)
                parts = [data[i:i + CHUNK] for i in range(0, len(data), CHUNK)] or [b""]
                for i, p in enumerate(parts):
                    end = last and i == len(parts) - 1
                    if p or end:
                        await send({"type": "http.response.body", "body": down.frame(p, end), "more_body": not end})

        # Files go out through `send` here, never by path: extensions would hand the server the plain file.
        inner["extensions"] = {}
        await self.app(inner, inner_receive, inner_send)

    async def socket(self, scope, receive, send, header):
        try:
            up, down = self.boxes(header)
            hello = json.loads(up.open(base64.b64decode(dict(scope["headers"])[b"x-seal-hello"], validate=True)))
            self.fresh(header, hello)
            inner = self.inner(scope, hello)
        except Exception:
            await receive()
            return await send({"type": "websocket.close", "code": 4421})

        async def inner_receive():
            m = await receive()
            if m["type"] != "websocket.receive":
                return m
            try:
                d = up.open(m.get("bytes") or b"")
            except Exception:
                return {"type": "websocket.disconnect", "code": 1008}
            return {"type": "websocket.receive", "text": d[1:].decode()} if d[:1] == b"t" else {"type": "websocket.receive", "bytes": d[1:]}

        async def inner_send(m):
            if m["type"] == "websocket.send":
                d = b"b" + m["bytes"] if m.get("bytes") is not None else b"t" + m["text"].encode()
                m = {"type": "websocket.send", "bytes": down.seal(d)}
            await send(m)

        await self.app(inner, inner_receive, inner_send)


def public(key: bytes) -> bytes:
    return X25519PrivateKey.from_private_bytes(key).public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
