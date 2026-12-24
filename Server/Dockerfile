FROM python:3.12-slim
LABEL app=spotube
RUN apt-get update && apt-get install -y --no-install-recommends ffmpeg curl unzip ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && curl -fsSL "https://github.com/denoland/deno/releases/latest/download/deno-$(uname -m)-unknown-linux-gnu.zip" -o /tmp/d.zip \
 && unzip -q /tmp/d.zip -d /usr/local/bin && rm /tmp/d.zip
# yt-dlp is fixed per image (YTDLP_VERSION, latest when empty); lyd-rebuild on the host makes a new image when one is out.
ARG YTDLP_VERSION=
RUN pip install --no-cache-dir "fastapi>=0.115" "uvicorn[standard]>=0.30" "cryptography>=45" "yt-dlp[default]${YTDLP_VERSION:+==$YTDLP_VERSION}"   # [default] brings yt-dlp-ejs, the challenge solver signed-in (cookie) requests need
ARG VERSION=dev
ENV LYD_VERSION=$VERSION
COPY app /app
WORKDIR /app
EXPOSE 8770
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8770", "--proxy-headers", "--forwarded-allow-ips", "*", "--no-access-log"]
