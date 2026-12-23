#!/bin/bash
# The player, downloads and pairing against made-up plugins and a local server (macOS, about a minute, muted).
# Runs in a home folder and with settings of its own, so the real app's library isn't touched.
set -euo pipefail
cd "$(dirname "$0")/.."
defaults delete lydtest 2>/dev/null || true   # settings go by the program's name, not the home folder
T=$(mktemp -d); trap 'defaults delete lydtest 2>/dev/null || true; rm -f ~/Library/Preferences/lydtest.plist; kill $(jobs -p) 2>/dev/null || true; rm -rf "$T"' EXIT
P="$T/home/Library/Application Support/Plugins"; mkdir -p "$P" "$T/www" "$T/home/Library/Application Support/SpotubeLite" "$T/home/Library/Preferences"
python3 - "$T" <<'PY'
import math, struct, sys, wave
for name, hz in (("a", 220), ("b", 330), ("new", 440), ("preview", 550)):
    w = wave.open(f"{sys.argv[1]}/{name}.wav", "wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(22050)
    w.writeframes(b"".join(struct.pack("<h", int(3000 * math.sin(6.283 * hz * i / 22050))) for i in range(22050 * 40)))
PY
for f in a b new preview; do afconvert -f m4af -d aac "$T/$f.wav" "$T/www/$f.m4a"; done
cat > "$P/yt.js" <<'JS'
const plugin = { name: "Whole", version: "1", abilities: ["audio", "metadata"],
  async stream(t) {
    if (localStorage.getItem("down:" + t.id)) throw new Error("down");
    const f = localStorage.getItem("file:" + t.id) || t.extra.file;
    return { url: `http://127.0.0.1:28790/${f}.m4a`, key: "yt-" + t.id + f };
  },
  async matched(t) { return t.id + (localStorage.getItem("file:" + t.id) || t.extra.file); },
  async radio(t) { return localStorage.getItem("radio") ? [{ id: "radio1", title: "R", artist: "R", extra: { file: "b" } }] : []; } };
JS
cat > "$P/itunes.js" <<'JS'
const plugin = { name: "iTunes (previews)", version: "1", abilities: ["audio"], async stream() { return "http://127.0.0.1:28790/preview.m4a"; } };
JS
cat > "$T/serve.py" <<'PY'
import http.server, os, re, sys
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def do_GET(self):
        p = sys.argv[1] + "/www" + self.path
        if not os.path.exists(p): self.send_response(404); self.send_header("Content-Length", "0"); self.end_headers(); return
        d = open(p, "rb").read(); m = re.match(r"bytes=(\d+)-(\d*)", self.headers.get("Range", ""))
        a, b = (int(m[1]), min(int(m[2] or len(d) - 1), len(d) - 1)) if m else (0, len(d) - 1)
        self.send_response(206 if m else 200); self.send_header("Accept-Ranges", "bytes"); self.send_header("Content-Type", "audio/mp4")
        if m: self.send_header("Content-Range", f"bytes {a}-{b}/{len(d)}")
        self.send_header("Content-Length", str(b - a + 1)); self.end_headers()
        try: self.wfile.write(d[a:b + 1])
        except OSError: pass
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(("127.0.0.1", 28790), H).serve_forever()
PY
python3 "$T/serve.py" "$T" &
swiftc -swift-version 5 -o "$T/lydtest" Sources/{Models,Cloud,Library,Media,Player,Plugin}.swift scripts/test-app/main.swift 2>&1 | grep "error:" || true
CFFIXED_USER_HOME="$T/home" WWW="$T/www" "$T/lydtest" -debugMute YES
