# syntax=docker/dockerfile:1.7

# ---------- Stage 1: compile with Nuitka ----------
# Pin to bookworm so the binary's glibc matches the runtime stage below.
# (`python:3.12-slim` tracks the latest Debian and will silently drift to trixie / newer glibc.)
FROM python:3.12-slim-bookworm AS builder

ENV PYTHONDONTWRITEBYTECODE=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential \
        ccache \
        patchelf \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build

COPY requirements.txt .
RUN pip install -r requirements.txt && pip install "nuitka==2.5.4"

COPY app/ app/
COPY migrations/ migrations/

# Shared Nuitka flags. Both binaries need celery+kombu+redis bundled because the
# API enqueues tasks (uses celery_app + AsyncResult) and the worker executes them.
# Postgres adds asyncpg (async; FastAPI app) AND psycopg2 (sync; used by Alembic).
# kombu.transport.redis and celery.backends.redis are loaded dynamically by URL scheme.
# alembic loads migrations from a data dir at runtime — ship `migrations/` as data.
# litellm dynamically discovers provider implementations; we include the package
# broadly so its discovery path can find the Gemini provider at runtime.
ARG NUITKA_COMMON="--standalone \
    --assume-yes-for-downloads \
    --enable-plugin=anti-bloat \
    --include-package=app \
    --include-package=celery \
    --include-package=kombu \
    --include-package=redis \
    --include-package=litellm \
    --nofollow-import-to=litellm.proxy \
    --nofollow-import-to=litellm.tests \
    --nofollow-import-to=litellm.experimental_mcp_client \
    --nofollow-import-to=litellm.integrations \
    --include-package=alembic \
    --include-module=celery.backends.redis \
    --include-module=kombu.transport.redis \
    --include-module=sqlalchemy.dialects.postgresql.asyncpg \
    --include-module=sqlalchemy.dialects.postgresql.psycopg2 \
    --include-module=asyncpg.pgproto \
    --include-package-data=botocore \
    --include-data-dir=/build/migrations=migrations \
    --remove-output \
    --no-progressbar"

# ---- API binary (FastAPI under uvicorn) ----
RUN python -m nuitka $NUITKA_COMMON \
        --include-module=uvicorn.protocols.http.h11_impl \
        --include-module=uvicorn.protocols.websockets.wsproto_impl \
        --include-module=uvicorn.lifespan.on \
        --include-module=uvicorn.loops.asyncio \
        --output-filename=server-api \
        --output-dir=/build/api \
        app/main.py

# ---- Worker binary (Celery worker) ----
RUN python -m nuitka $NUITKA_COMMON \
        --include-package=app.worker \
        --output-filename=server-worker \
        --output-dir=/build/worker \
        app/worker/main.py

# ---------- Stage 2: minimal runtime image ----------
FROM debian:bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY --from=builder /build/api/main.dist/ /app/api/
COPY --from=builder /build/worker/main.dist/ /app/worker/

EXPOSE 8000
# Default to the API; override with `docker run ... /app/worker/server-worker` for the worker.
CMD ["/app/api/server-api"]
