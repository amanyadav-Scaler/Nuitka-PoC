# How to compile a Python service with Nuitka

A practical runbook for compiling a Python service (FastAPI / Celery / async SQLAlchemy / etc.) into a native binary so customers cannot read the source. Distilled from this PoC. Use this when you want to ship Python code as an opaque artifact.

## Prerequisites

- Docker installed.
- The application you want to compile is in a working state running on plain CPython.
- You know roughly which Python libraries your app imports (you can `pip freeze`).

That's it. You do not need a working Python install on your local machine; everything happens inside Docker.

## What Nuitka is (one paragraph)

Nuitka is a Python-to-C compiler. It translates your Python source to C, then compiles the C to a native binary. The result: an executable that runs your program with no `.py` files anywhere on disk. The binary still calls into the CPython runtime internally, so the language semantics are unchanged — same async behavior, same library compatibility, same memory model. **What you gain is IP protection, not speed.**

## TL;DR — minimum-viable compile

Pick an entrypoint module (say `app/main.py`), then run inside a Linux container:

```
python -m nuitka \
  --standalone \
  --include-package=app \
  --output-filename=server \
  app/main.py
```

That produces a `main.dist/` directory containing the binary (`server`), the Python runtime as shared objects, and every imported module compiled to `.so` files. Ship the directory as-is. Done.

Real-world projects need more flags. The rest of this guide explains which flags, when, and why.

## Files that matter in this PoC (the template you copy)

| File | Purpose |
|---|---|
| `requirements.txt` | Your Python deps. Nuitka itself goes here too (we pin `nuitka==2.5.4`). |
| `Dockerfile` | Two-stage build. Stage 1 compiles with Nuitka; stage 2 is a minimal runtime image that copies the compiled output. |
| `app/` | Your application package. Everything under here gets compiled. |
| `app/worker/main.py` (if applicable) | Separate entrypoint for Celery worker — compiles to its own binary. |
| `migrations/` (if applicable) | Alembic migrations. Shipped as a Nuitka data directory because Alembic discovers them at runtime. |
| `build.sh` | Build the image, scan for `.py` leaks, run the container, hit endpoints. Verification harness. |

If your project doesn't have Celery, drop the worker. If you don't have Alembic, drop migrations. The core pattern is: requirements → Dockerfile → entrypoint → build script.

## Step-by-step migration

### 1. Add Nuitka to your build container

In `requirements.txt`, keep your runtime deps as-is. Add a separate step in the Dockerfile to install Nuitka:

```dockerfile
RUN pip install -r requirements.txt && pip install "nuitka==2.5.4"
```

We pin Nuitka because its CLI flags change between versions. 2.5.4 is what this PoC was validated on; newer versions usually work but verify before upgrading.

### 2. Use a two-stage Dockerfile, pin BOTH stages to the same Debian release

This is the single most-common foot-gun:

```dockerfile
# Stage 1: compile
FROM python:3.12-slim-bookworm AS builder
RUN apt-get install -y build-essential ccache patchelf
# ... pip install, copy source, run nuitka ...

# Stage 2: runtime
FROM debian:bookworm-slim
COPY --from=builder /build/out/main.dist/ /app/
```

Both stages MUST be the same Debian release (`bookworm` here). If you write `python:3.12-slim` (no Debian pin) for the builder, it eventually drifts to a newer Debian release with a newer glibc, and the binary then refuses to start on the older runtime image:

```
/app/server: /lib/aarch64-linux-gnu/libm.so.6: version `GLIBC_2.38' not found
```

We hit this. The fix is `python:3.12-slim-bookworm` explicitly.

### 3. Pick the right Nuitka flags for your stack

The minimum-viable invocation rarely works on a real project because of dynamic imports. Below are the patterns we validated in this PoC. Pick the ones that match your stack.

**Always include:**

```
--standalone                          # bundle Python runtime + deps so binary is self-contained
--assume-yes-for-downloads            # don't prompt for ccache / dependency downloads
--enable-plugin=anti-bloat            # trim known-bulky imports (test frameworks, etc.)
--include-package=<your_app>          # force-include your own code
--remove-output                       # delete intermediate .c / .o files (smaller image)
--no-progressbar                      # cleaner CI logs
--output-filename=<binary_name>       # name the resulting executable
--output-dir=<path>                   # where to write the .dist directory
```

**FastAPI + Uvicorn** — Uvicorn's protocol handlers are loaded dynamically, so declare them explicitly:

```
--include-module=uvicorn.protocols.http.h11_impl
--include-module=uvicorn.protocols.websockets.wsproto_impl
--include-module=uvicorn.lifespan.on
--include-module=uvicorn.loops.asyncio
```

**SQLAlchemy** — dialect loaders use string-based imports Nuitka can't see statically. Add what you use:

```
# async Postgres
--include-module=sqlalchemy.dialects.postgresql.asyncpg
--include-module=asyncpg.pgproto

# sync Postgres (for Alembic, sync Celery DB access)
--include-module=sqlalchemy.dialects.postgresql.psycopg2

# async SQLite (if you use it for testing/dev)
--include-module=sqlalchemy.dialects.sqlite.aiosqlite
--include-module=aiosqlite
```

**Celery / Kombu / Redis** — broker transports and result backends are loaded by URL scheme at runtime:

```
--include-package=celery
--include-package=kombu
--include-package=redis
--include-module=celery.backends.redis
--include-module=kombu.transport.redis
```

If you use RabbitMQ, swap `redis` for `pyamqp`.

**boto3 / botocore** — these contain JSON service definitions that ship as data files, not Python:

```
--include-package-data=botocore
```

**Alembic** — migrations are discovered from `migrations/versions/*.py` at runtime. Ship them as a data directory (schema isn't typically IP anyway):

```
--include-package=alembic
--include-data-dir=/build/migrations=migrations
```

Then in your app, run migrations on startup:

```python
from alembic import command as alembic_command
from alembic.config import Config as AlembicConfig
from pathlib import Path
import sys

def _migrations_dir() -> str:
    # The binary's directory is sys.argv[0]'s parent. migrations/ is shipped alongside.
    return str(Path(sys.argv[0]).resolve().parent / "migrations")

def run_migrations(database_url: str) -> None:
    cfg = AlembicConfig()
    cfg.set_main_option("script_location", _migrations_dir())
    cfg.set_main_option("sqlalchemy.url", database_url)
    alembic_command.upgrade(cfg, "head")
```

**LiteLLM / other heavy LLM SDKs** — see "Known gotchas" below; do NOT use `--include-package=litellm` blindly.

### 4. Celery worker: compile as a separate binary, bypass autodiscovery and the CLI

Celery's `autodiscover_tasks()` and the `celery worker` CLI both do runtime `importlib` lookups that Nuitka can't follow statically. The pattern that works:

In `app/worker/main.py`:

```python
from app.worker import tasks  # noqa: F401  -- explicit task registration
from app.worker.celery_app import celery_app

def run() -> None:
    worker = celery_app.Worker(
        loglevel="info",
        concurrency=2,
        queues=["default"],
    )
    worker.start()

if __name__ == "__main__":
    run()
```

Two rules:
1. **Import every task module explicitly.** Do not use `celery_app.autodiscover_tasks([...])`.
2. **Start the worker via `app.Worker(...).start()`**, not `app.worker_main(argv=[...])` or the `celery` CLI. `worker_main` routes through the click-based CLI which does dynamic entry-point loading.

Then in your Dockerfile, run Nuitka a second time targeting the worker entrypoint:

```dockerfile
RUN python -m nuitka $NUITKA_COMMON \
        --include-package=app.worker \
        --output-filename=server-worker \
        --output-dir=/build/worker \
        app/worker/main.py
```

You'll end up with two `.dist` directories. Copy both into the runtime image:

```dockerfile
COPY --from=builder /build/api/main.dist/ /app/api/
COPY --from=builder /build/worker/main.dist/ /app/worker/
CMD ["/app/api/server-api"]
# Run the worker via:  docker run ... image /app/worker/server-worker
```

Build economics: the second binary is much faster than the first thanks to ccache. We measured ~12 min for the first binary cold-cache, ~3 min for the second.

### 5. Replace gunicorn with `uvicorn --workers N`

Gunicorn's pre-fork model is notoriously cranky under any Python-compilation tool because the post-fork worker re-imports modules from a path that doesn't exist the same way after compilation. Symptom: workers start, immediately crash on import errors, supervisor restarts them, repeat forever.

Uvicorn has had production-grade multi-process support since 0.30. Use:

```
uvicorn app.main:app --host 0.0.0.0 --port 8000 --workers 4
```

Trade-off: you lose gunicorn's graceful-restart semantics and some tuning knobs. Usually acceptable.

### 6. Write a verification script

After every build, prove the source is actually gone. Run these inside the compiled image:

```bash
# Should print nothing — no .py source of your code
docker run --rm --entrypoint sh "$IMAGE" -c \
  "find /app -name 'main.py' -o -name 'tasks.py'"

# Should print 0 — no .py files at all (except data-dir files like Alembic versions)
docker run --rm --entrypoint sh "$IMAGE" -c \
  "find /app -name '*.py' ! -path '*/migrations/*' | wc -l"

# Should print nothing — no .pyc bytecode either
docker run --rm --entrypoint sh "$IMAGE" -c "find /app -name '*.pyc'"
```

Add a runtime check: have your `/healthz` endpoint return a flag:

```python
@app.get("/healthz")
async def healthz():
    return {"compiled": "__compiled__" in globals()}
```

`__compiled__` is a sentinel Nuitka injects into every compiled module. If the endpoint returns `{"compiled": true}`, the running process is the binary. If it returns `false`, you're running interpreted Python and the binary you built is not actually being executed.

For Celery tasks, return the same flag from inside the task body — that proves the worker is also compiled, not just the API.

## Known gotchas

### Dynamic imports Nuitka can't see

Anything that does `importlib.import_module("foo")` with a runtime-computed argument is invisible to Nuitka's static analysis. Symptoms: build succeeds, runtime fails with `ModuleNotFoundError`.

Fix: add `--include-module=foo` (or `--include-package=foo` for whole subtrees) for every offender. The common ones for a typical web stack are listed above. For your project, run the compiled binary against your full test suite and add modules as failures surface.

### `__file__` doesn't always exist for compiled modules

Code like this:

```python
templates_dir = Path(__file__).resolve().parent / "templates"
```

…breaks under Nuitka because compiled modules may not have a meaningful `__file__`. The pattern that works:

```python
binary_dir = Path(sys.argv[0]).resolve().parent
templates_dir = binary_dir / "templates"
```

…combined with `--include-data-dir=templates=templates` to ship the templates alongside the binary.

### `inspect.getsource` returns empty

Any tool that does `inspect.getsource(func)` returns `''` for compiled functions. Most apps don't care, but some debuggers, test frameworks, or AI-introspection tools do. Surface these by running your test suite against a compiled build.

### LiteLLM (and other heavy LLM SDKs) bloat the binary

If you `--include-package=litellm` you bundle every provider implementation (Anthropic, OpenAI, Gemini, Bedrock, Vertex, …) and LiteLLM's proxy module. On aarch64, the binary can exceed the 26-bit branch-instruction reach (~128 MB) and fail to link with:

```
relocation truncated to fit: R_AARCH64_CALL26
```

Two mitigations:
1. **Build for `linux/amd64`** — x86_64 has 32-bit branches (~2 GB reach), so this doesn't happen there. If your production target is x86_64 (usually true for servers), build for it via `docker buildx --platform linux/amd64`.
2. **Trim LiteLLM to the providers you actually use:**
   ```
   --include-module=litellm.main
   --include-module=litellm.llms.vertex_ai   # or whichever provider
   --nofollow-import-to=litellm.proxy
   --nofollow-import-to=litellm.tests
   --nofollow-import-to=litellm.integrations
   ```

The same pattern applies to any other "kitchen-sink" SDK (huge model libraries, framework cores with many sub-packages).

### Stack traces from compiled code don't include source listings

Line numbers come through, but the listing portion (the `>>>>` arrow pointing at the offending line) is empty because there's no `.py` file to read from. Mitigation: rely on log lines and structured error messages instead. Any code that parses tracebacks for source content will need adjustment.

### Sentry / OpenFeature / similar plugin-style integrations

Libraries that auto-detect installed packages and enable integrations at runtime may need `--include-package=<lib>.integrations` (Sentry) or explicit imports of your provider modules (OpenFeature). Verify in your test suite.

### Building for the wrong architecture

If you build on Apple Silicon and ship to x86_64 servers (or vice versa), the binary will not run. Always pin the build platform in CI:

```
docker buildx build --platform linux/amd64 -t myimage:latest --load .
```

If your dev machine is Apple Silicon, this build will use qemu emulation and take ~2× longer than native. Acceptable for testing; real CI on x86_64 Linux runners is native and fast.

## What to expect from build times

Single binary, cold cache, our stack (FastAPI + SQLAlchemy + boto3): ~12 minutes on Apple Silicon, ~6-8 minutes on x86_64 Linux CI runners.

Adding a second binary (Celery worker): +3 minutes thanks to ccache hits on ~99% of shared C files.

Adding LiteLLM (full bundle): +15-20 minutes and may overflow aarch64.

Recommendation: run the full compile on release tags only. PRs use interpreted Python for fast iteration. Production builds go through a Linux x86_64 CI runner where each release takes ~10-15 minutes.

## What to verify before shipping

1. Both `docker run --rm IMAGE find /app -name '*.py'` and `find /app -name '*.pyc'` return nothing of yours.
2. `/healthz` (or equivalent) returns `compiled: true`.
3. If you have a Celery worker, an end-to-end task round-trip returns `compiled: true` from inside the task body.
4. Your full test suite passes against the compiled image. This is the only way to catch the long tail of `__file__` / dynamic-import / introspection gotchas in *your* codebase.
5. The binary boots cleanly under SIGTERM (warm-shutdown drain works for Celery workers).
6. Cold-start time under your real K8s readiness probe is acceptable (bump `initialDelaySeconds` if needed).
7. The image is built for the production architecture (`docker image inspect IMAGE --format '{{.Architecture}}'` returns `amd64` or `arm64` matching your fleet).

## How to verify "the source is actually gone" (for a manager / customer demo)

Hand the image (`docker save IMAGE | gzip > image.tar.gz`) to whoever is reviewing. They can run:

```
docker load < image.tar.gz
docker run --rm --entrypoint sh IMAGE -c "find /app -name '*.py' | wc -l"   # 0
docker run --rm --entrypoint sh IMAGE -c "find /app -name '*.pyc'"          # nothing
docker run --rm --entrypoint sh IMAGE -c "strings /app/server | head"       # leaks strings, not logic
docker run -d -p 8000:8000 IMAGE && curl http://localhost:8000/healthz       # compiled: true
```

That's the proof. No Python source, no bytecode, just the binary plus `.so` shared objects (which are compiled C, not extractable Python).

## When NOT to use Nuitka

- **You ship Python to a managed runtime** (SaaS, internal services). The customer can't see the disk; there's no IP risk. Compilation adds build cost with no benefit.
- **You ship a library** (PyPI package). Users *must* be able to import and call your code; an opaque binary defeats the purpose.
- **You need fast Python startup more than IP protection.** Nuitka makes startup slightly slower, not faster. If you need fast cold start (serverless lambdas), look at alternative deployment models.
- **Your code uses heavy metaprogramming, runtime AST manipulation, or extensive `inspect`-based introspection.** Nuitka handles common patterns but some edge cases break. Validate with your test suite first.

If you're shipping a self-contained Python server to customers who run it on their own infrastructure, Nuitka is the right tool. For most other cases, the cost-benefit doesn't favor it.

## Reference: minimal Dockerfile template

```dockerfile
# syntax=docker/dockerfile:1.7
FROM python:3.12-slim-bookworm AS builder

ENV PYTHONDONTWRITEBYTECODE=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential ccache patchelf \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build

COPY requirements.txt .
RUN pip install -r requirements.txt && pip install "nuitka==2.5.4"

COPY app/ app/

RUN python -m nuitka \
        --standalone \
        --assume-yes-for-downloads \
        --enable-plugin=anti-bloat \
        --include-package=app \
        # ... your stack-specific --include-module flags ...
        --output-filename=server \
        --output-dir=/build/out \
        --remove-output \
        --no-progressbar \
        app/main.py

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY --from=builder /build/out/main.dist/ /app/
EXPOSE 8000
CMD ["/app/server"]
```

Copy, adjust `--include-module` flags for your stack, and you have a working compiled-Python build. The rest is verification.
