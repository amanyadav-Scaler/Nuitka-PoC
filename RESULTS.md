# Nuitka PoC — Results

A throwaway proof-of-concept that compiles a small FastAPI app with Nuitka and ships it inside a Docker image, to validate that Nuitka can hide our server-side Python source from customers who run the image on their own infrastructure.

## TL;DR

It works. We can ship the server as a compiled binary inside a Docker image; customers get a working FastAPI server and **zero readable Python source for our code**.

| Metric | Value |
|---|---|
| Final image size | **348 MB** |
| Compiled binary size | 81 MB |
| `.so` files in image | 63 (compiled stdlib + deps + our code) |
| `.py` files of our code in image | **0** |
| `.py` files anywhere in image | **0** (entire dep tree was compiled) |
| `.json` files in image | 904 (botocore service descriptors — data, not code) |
| Build time (cold cache) | 8m 32s |
| Build time (Nuitka compile alone) | 7m 18s |
| Endpoints work | yes — `/healthz` and `/db` return correct JSON |
| `compiled: true` flag at runtime | yes — confirms Nuitka path ran |

## What got compiled

Nuitka standalone mode compiled the entire import graph, not just our code:

- our `app/` package
- FastAPI, Starlette, Pydantic (v2)
- SQLAlchemy 2.x async + aiosqlite
- uvicorn, h11, httptools, anyio
- boto3 / botocore (Python compiled; JSON service definitions still ship as data files — they have to)
- the Python standard library

Everything ended up as `.so` shared objects next to the main `server` binary inside `/app/`. No `.py` files of our code or our deps remain — only botocore's required JSON data.

## Verified behaviour

```
GET /healthz → {"status":"ok","version":"0.1.0","compiled":true}
GET /db      → {"answer":42,"driver":"sqlite+aiosqlite"}
```

`compiled: true` is the proof — it's set by checking `"__compiled__" in globals()`, which is only injected by Nuitka. If the binary were running interpreted Python it would read `false`.

## What we hit and how we fixed it

**glibc mismatch between builder and runtime stages.** First build succeeded but the container exited immediately with:

```
/app/server: /lib/aarch64-linux-gnu/libm.so.6: version `GLIBC_2.38' not found
```

Root cause: `python:3.12-slim` had drifted to Debian trixie (glibc 2.38), while the runtime stage used `debian:bookworm-slim` (glibc 2.36). The binary was linked against a newer libc than the runtime image provided.

Fix: pin the builder to `python:3.12-slim-bookworm`. That's now in the `Dockerfile`. Lesson worth carrying forward: **always pin both stages to the same Debian release**, or runtime will silently break the day Docker Hub bumps the default.

## Build recipe (what we shipped)

```
nuitka-poc/
├── app/
│   ├── __init__.py
│   └── main.py        # FastAPI app with /healthz, /db, boto3 import
├── requirements.txt   # FastAPI + uvicorn + pydantic + sqlalchemy + aiosqlite + boto3
├── Dockerfile         # two-stage: bookworm builder → bookworm runtime
├── .dockerignore
└── build.sh           # build, scan image for .py files, run, curl, clean up
```

Nuitka invocation that worked first try (after the glibc fix):

```
python -m nuitka \
    --standalone \
    --assume-yes-for-downloads \
    --enable-plugin=anti-bloat \
    --include-package=app \
    --include-package-data=botocore \
    --include-module=sqlalchemy.dialects.sqlite.aiosqlite \
    --include-module=aiosqlite \
    --include-module=uvicorn.protocols.http.h11_impl \
    --include-module=uvicorn.protocols.websockets.wsproto_impl \
    --include-module=uvicorn.lifespan.on \
    --include-module=uvicorn.loops.asyncio \
    --output-filename=server \
    --output-dir=/build/out \
    --remove-output \
    --no-progressbar \
    app/main.py
```

The `--include-module=...` lines for uvicorn protocol handlers and SQLAlchemy dialects are necessary because those are loaded dynamically at runtime — Nuitka can't see them from static analysis.

## How to reproduce

```
cd nuitka-poc
./build.sh
```

To poke at it interactively:

```
docker run -d --name poc -p 8000:8000 lookout-nuitka-poc:latest
curl http://localhost:8000/healthz
curl http://localhost:8000/db
open http://localhost:8000/docs    # Swagger UI works inside the compiled binary
docker exec poc find /app -name 'main.py'   # prints nothing
docker rm -f poc
```

## Implications for the real server

The patterns we validated cover what `server/` uses today: FastAPI, async SQLAlchemy, Pydantic v2, boto3. Migrating the real server to a Nuitka-built image is now a matter of:

1. Apply the same Dockerfile pattern (multi-stage, same Debian release in both stages).
2. Extend the `--include-module` list — at minimum add `sqlalchemy.dialects.postgresql.asyncpg` (or whichever Postgres driver we use) and any other dynamically-imported modules.
3. Decide how to handle Alembic migrations: either ship them as data files (simplest, schema visible) or compile them as modules (more work, fully hidden). Schema is not IP, so the former is fine.
4. Add a license-check module (signed token validated on startup) — the compiled binary is the right place for it because patching it requires reverse-engineering native code.
5. Wire the compile into CI on release tags. Compile takes ~7 min on this hardware; a Linux x86_64 CI runner will be similar or faster.

## Known limitations (already understood, not blockers)

- **Native code is still reverse-engineerable** with Ghidra/IDA and time, but recovering readable Python from compiled C is effectively impossible. The compiled binary defeats casual inspection and ordinary engineers; a determined reverse-engineering team is a contract problem, not a tooling problem.
- **Memory inspection** at runtime would still reveal in-flight SQL, secrets, request bodies. Mitigation is operational (don't bake secrets in; load from env / customer secret store).
- **Architecture-specific binaries.** This image was built on Apple Silicon (aarch64). Customer servers are almost certainly x86_64 — production CI must build a Linux/amd64 image (or a multi-arch image). This is a CI concern, not an architectural one.
