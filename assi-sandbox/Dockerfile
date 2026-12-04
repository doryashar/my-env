# assi-box — Assi's sandbox image (arm64, built on the OCI host 2026-12-04).
# debian-slim + hermes (python 3.14 via uv, exact-pinned deps from uv.lock)
# + himalaya + telethon + google-auth libs + faster-whisper (CPU) + wahermes.
FROM debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    TZ=Asia/Jerusalem \
    UV_PYTHON_INSTALL_DIR=/opt/uv-python

RUN apt-get -o Acquire::Retries=3 update && \
    apt-get -o Acquire::Retries=3 install -y --no-install-recommends \
        ca-certificates tzdata curl git && \
    rm -rf /var/lib/apt/lists/* && \
    curl -fsSL https://astral.sh/uv/install.sh | UV_INSTALL_DIR=/usr/local/bin sh && \
    ln -sf /usr/share/zoneinfo/Asia/Jerusalem /etc/localtime && \
    echo "Asia/Jerusalem" > /etc/timezone

# Hermes source (same tree the host gateway runs; version 0.23.1+272.g6d3f8eb)
COPY hermes-agent /src/hermes-agent
RUN cd /src/hermes-agent && uv sync --frozen --no-dev

# Extra runtime deps for Assi's scripts
RUN cd /src/hermes-agent && uv pip install telethon google-api-python-client google-auth-httplib2 faster-whisper

# himalaya (static aarch64) + wahermes (dynamically linked aarch64 Go, needs glibc >= 2.34)
COPY himalaya /usr/local/bin/himalaya
COPY wahermes /usr/local/bin/wahermes
RUN chmod 755 /usr/local/bin/himalaya /usr/local/bin/wahermes && \
    ln -s /src/hermes-agent/.venv/bin/hermes /usr/local/bin/hermes && \
    echo '#!/bin/sh' > /usr/local/bin/python3 && \
    echo 'exec /src/hermes-agent/.venv/bin/python "$@"' >> /usr/local/bin/python3 && \
    cp /usr/local/bin/python3 /usr/local/bin/python && \
    chmod 755 /usr/local/bin/python3 /usr/local/bin/python && \
    python3 -c "import telethon, faster_whisper; print('python3 wrapper OK')"

CMD ["/usr/local/bin/hermes", "gateway", "run"]
