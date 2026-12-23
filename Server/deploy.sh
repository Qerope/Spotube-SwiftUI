#!/bin/bash
# Deploy the server to the `qerope` ssh host (~/.ssh/config):/opt/spotube and wire it into nginx (idempotent).
set -euo pipefail
HOST=${HOST:-qerope}
cd "$(dirname "$0")"
rsync -az --delete --exclude data --exclude .env --exclude __pycache__ ./ "$HOST:/tmp/spotube-src/"
V=$(git describe --tags --always --dirty 2>/dev/null || echo dev)
ssh "$HOST" LYD_VERSION="$V" bash -s <<'REMOTE'
set -euo pipefail
docker network inspect qerope >/dev/null 2>&1 || docker network create qerope >/dev/null
sudo mkdir -p /opt/spotube && sudo chown ubuntu:ubuntu /opt/spotube
rsync -a --delete --exclude data --exclude .env /tmp/spotube-src/ /opt/spotube/
cd /opt/spotube
[ -f .env ] || { echo "SPOTUBE_TOKEN=$(openssl rand -hex 24)" > .env; chmod 600 .env; }
mkdir -p data/cache data/altstore && chmod 755 data data/cache data/altstore
# The image before this deploy stays as lyd-server:previous (roll back: docker tag lyd-server:previous lyd-server:current && docker compose up -d --no-build)
docker inspect -f '{{.Image}}' spotube >/dev/null 2>&1 && docker tag "$(docker inspect -f '{{.Image}}' spotube)" lyd-server:previous
export YTDLP_VERSION=$(docker exec spotube yt-dlp --version 2>/dev/null || true)   # keep the running yt-dlp; lyd-rebuild moves it on
docker compose up -d --build
docker image prune -f --filter label=app=spotube >/dev/null
sudo install -m 755 lyd-rebuild /usr/local/sbin/lyd-rebuild
sudo install -m 644 lyd-rebuild.service lyd-rebuild.timer /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now lyd-rebuild.timer >/dev/null
sudo cp nginx-spotube.conf /etc/nginx/snippets/spotube.conf
V=/etc/nginx/sites-enabled/qerope.me
# The vhost itself is kept in Hamed-Toolkit/server (mirror of the server config); this only checks it.
grep -q "snippets/spotube.conf" "$V" || { echo "$V does not include snippets/spotube.conf; add it there (see Hamed-Toolkit/server)"; exit 1; }
sudo nginx -t && sudo systemctl reload nginx
for i in $(seq 30); do curl -fs http://127.0.0.1:8770/health && { echo; exit 0; }; sleep 1; done
echo "Lyd doesn't answer after 30 s. Its log:"; docker compose logs --tail 30; exit 1
REMOTE
