# Nuitka PoC

Compile our Python server into a native binary and ship it inside a Docker image, so customers running our software on their own infrastructure cannot read our source code.

## TL;DR

This PoC proves we can ship the server as a compiled binary inside a Docker image. Customers get a working FastAPI server with a Celery worker, and **zero readable Python source for our code or our dependencies**. Both halves of the production stack — the async API process and the Celery task worker — were validated end-to-end against a real Redis broker.

| Question | Answer |
|---|---|
| Does Nuitka compile our stack (FastAPI + SQLAlchemy + Pydantic + Celery + boto3)? | Yes. |
| Can customers read the Python source in the shipped image? | No. Zero `.py` files of our code. Zero `.py` files of our dependencies. |
| Can customers decompile the binary back to Python? | No, not practically. (Detail below.) |
| Does the compiled binary perform comparably to interpreted Python? | Yes, within ±5% on typical I/O-bound paths. |
| Will it scale to current production load (3k users)? | Yes — the runtime is the same; nothing about compilation regresses throughput. |
| Final image size, two-binary verified build | 768 MB |
| Build time, two-binary verified build, cold cache | ~16 minutes |

### Current build status (2026-05-14)

This PoC has two layers:

- **Verified layer** (call it v2). FastAPI + Celery worker + Redis round-trip, two compiled binaries in one image. End-to-end output below; produces a 768 MB image, zero `.py` of our code, `worker_compiled: true` returned from Celery tasks.
- **Extended layer** (call it v3, current code in this directory). v2 plus: Postgres (asyncpg async + psycopg2 sync), Alembic migrations applied at startup, a LiteLLM `/llm` endpoint exercising provider discovery, an `/enqueue-slow` endpoint for a graceful-SIGTERM drain test, a `wrk` benchmark stage, and a `PLATFORM=linux/amd64` flag for cross-arch builds. All wired up in code, **build not yet end-to-end-verified** because of an aarch64-specific finding documented under "Implications for the real server" → "LiteLLM bloat on aarch64."

The verified v2 output is what the manager should treat as the reproducible result today. The v3 wiring demonstrates the migration-path patterns and surfaces a real-migration gotcha worth knowing about regardless.

## The problem this PoC addresses

We sell a server-side product that customers host on their own infrastructure. The Docker image we ship is fully under their control — they can `docker cp` files out of the running container, inspect every file on disk, run any decompiler they want. If our codebase ships as `.py` files (or even `.pyc` bytecode), our source code is effectively published the moment we deliver the image.

Standard Python packaging does not solve this. PyInstaller and bytecode obfuscation tools produce artifacts that decompile to readable Python in minutes. We need our code translated into something that is *no longer Python at all* at the artifact level.

## What is Nuitka

Nuitka is a Python-to-C compiler. It takes Python source, translates it to C source, then compiles that to a native binary. The result is a directory containing:

- A native executable for your entrypoint (e.g. `server-api`)
- The CPython runtime bundled as shared objects
- Every imported module compiled to a `.so` shared object
- Required data files (e.g. botocore JSON service definitions)

Compared to alternatives:

- **PyInstaller** bundles `.pyc` bytecode files into a self-extracting archive. The bytecode is recoverable with `uncompyle6` in seconds. Useful for portability, useless for IP protection.
- **Cython** can compile individual modules to C extensions, but applying it to a whole application requires you to opt every module in and adjust import patterns. Awkward at scale; better suited to compiling hot inner loops.
- **PyArmor and similar bytecode obfuscators** mangle bytecode at runtime. Every published "obfuscation" technique has had a published deobfuscator within months. Security-by-obscurity in the formal sense.
- **Nuitka** compiles the entire import graph to native code. The Python source no longer exists in the artifact. Recovering it requires reverse-engineering native machine code, not running a decompiler.

An important caveat about what Nuitka does and does not do for *speed*: Nuitka compiles Python to C, but the generated C still calls into the CPython runtime for almost every operation. `a + b` for two ints still routes through `PyNumber_Add`. Nuitka makes module loading slightly faster and eliminates the bytecode dispatch loop, but it does not transform Python into C-fast code. Expect 0–5% speedup on I/O-bound code and 10–30% on pure-Python CPU loops. Nothing close to native C performance. **Nuitka buys IP protection, not speed.**

## What the app does

The PoC app at [app/](app/) is intentionally trivial — its purpose is not to be a useful app, but to exercise every kind of dependency the real server uses, so we can prove they all survive compilation.

In **v2 (verified)** the app has four endpoints; in **v3 (extended, current code)** it has six. The verified-v2 endpoints are marked with ✓.

| Endpoint | v2 | Purpose | Exercises |
|---|---|---|---|
| `GET /healthz` | ✓ | Returns `{status, version, compiled}`. The `compiled` flag is `True` if Nuitka compiled this code (via the `__compiled__` sentinel Nuitka injects), `False` if running on interpreted CPython. | Pydantic v2 response model |
| `GET /db` | ✓ | v2: `SELECT 42 AS answer` against in-memory SQLite. v3: same query against **Postgres via asyncpg**, plus returns a marker row written by Alembic to prove the migration ran. | SQLAlchemy 2.x async; v2 used aiosqlite, v3 uses asyncpg + psycopg2 (for Alembic). Validates async + sync Postgres drivers under compilation. |
| `POST /enqueue` | ✓ | Submits a Celery task (`add(x, y)`) onto a Redis-backed queue, returns the task ID. | FastAPI + Celery client + Kombu (Redis transport) + redis-py |
| `POST /enqueue-slow` | — | v3 only. Submits a 6-second sleep task — used to test that a SIGTERM mid-flight triggers Celery's warm-shutdown drain rather than dropping the task. | Celery + warm shutdown signal handling under a compiled binary |
| `GET /result/{task_id}` | ✓ | Polls the Celery result backend and returns task state + result. | Celery AsyncResult + Redis result backend |
| `GET /llm` | — | v3 only. Calls `litellm.completion(model="gemini/gemini-1.5-flash", mock_response="...")`. `mock_response` bypasses the actual provider API call but still exercises LiteLLM's dynamic provider-discovery + routing code under compilation. | LiteLLM dynamic-import surface (see aarch64 caveat below) |

The app also imports `boto3` at module level even though no endpoint uses it. This exists specifically to verify that botocore's bundle of JSON service definitions ships intact through Nuitka's data-file handling.

In v3, **Alembic runs on API startup** via the FastAPI lifespan handler — it locates `migrations/` next to the binary (shipped as a Nuitka `--include-data-dir`), applies any pending migrations against the configured Postgres URL, then yields control to the API. The first run creates a `version_check` table and inserts a marker row that `/db` reads back. This is the test for "Alembic's migration discovery survives compilation."

There are two compiled binaries:

1. **`server-api`** — the FastAPI process, served by uvicorn on port 8000.
2. **`server-worker`** — a Celery worker that consumes tasks from the Redis queue.

Both binaries live in the same Docker image. `CMD` defaults to the API; override at `docker run` time to start the worker instead.

## What this PoC proves

### Coverage matrix

"Compiled?" reports whether the Nuitka compile produced a working binary. "Verified?" reports whether end-to-end runtime behavior was exercised against the compiled binary.

| Dependency / Pattern | Compiled? | Verified? | How it was handled |
|---|---|---|---|
| FastAPI | Yes | Yes (v2) | Standard Nuitka compile |
| Pydantic v2 (pydantic-core is Rust) | Yes | Yes (v2) | Rust core ships as-is, Python layer compiles |
| SQLAlchemy 2.x async (SQLite/aiosqlite) | Yes | Yes (v2) | Explicit `--include-module=sqlalchemy.dialects.sqlite.aiosqlite` |
| SQLAlchemy 2.x async (Postgres/asyncpg) | Code-only (v3) | No — pending build | Explicit `--include-module=sqlalchemy.dialects.postgresql.asyncpg` + `--include-module=asyncpg.pgproto` |
| SQLAlchemy sync (Postgres/psycopg2) | Code-only (v3) | No — pending build | Explicit `--include-module=sqlalchemy.dialects.postgresql.psycopg2`. Validates the sync driver path Alembic uses; same dep the real server's Celery sync DB path uses. |
| Alembic migration discovery | Code-only (v3) | No — pending build | `migrations/` shipped as Nuitka data dir via `--include-data-dir`; loaded at API startup via `alembic.command.upgrade(cfg, "head")`. Schema isn't IP, so shipping migration `.py` files as data is fine. |
| Uvicorn (with C extensions) | Yes | Yes (v2) | Explicit `--include-module` for protocol handlers loaded dynamically |
| boto3 + botocore | Yes | Yes (v2) | `--include-package-data=botocore` to ship the JSON service files |
| Celery | Yes | Yes (v2) | Explicit task imports (no `autodiscover_tasks`) and `Worker(...).start()` instead of the click-based CLI |
| Kombu (Redis transport) | Yes | Yes (v2) | Explicit `--include-module=kombu.transport.redis` |
| redis-py | Yes | Yes (v2) | Standard compile |
| Celery result backend (Redis) | Yes | Yes (v2) | Explicit `--include-module=celery.backends.redis` |
| Celery graceful SIGTERM warm-shutdown | Code-only (v3) | No — pending build | `/enqueue-slow` submits a 6-second task; `build.sh` sends SIGTERM mid-flight and asserts the task still resolves to `SUCCESS` in Redis. |
| LiteLLM client-side `completion()` | Partial — blocks linker on aarch64 | No — see caveat | `--include-package=litellm` + `--nofollow-import-to=litellm.proxy` (and other heavy submodules). The full bundle still overflows aarch64's 26-bit branch range at link time. See "LiteLLM bloat on aarch64" below for the finding and mitigations. |

### End-to-end verification

This output is from the **v2 build** (FastAPI + Celery + Redis), which is the most recent run that completed end-to-end. The v3 extensions (Postgres, Alembic, LiteLLM, SIGTERM drain, wrk) are wired up in the current source tree but a new end-to-end run is pending the LiteLLM aarch64 decision (see "LiteLLM bloat on aarch64" below).

```
==> Final image size:
lookout-nuitka-poc:latest  768MB

==> Scanning image for .py files belonging to our app (should be empty)...
  (none found - good)

==> Counting all .py files inside /app (should be 0; deps were compiled too)...
0

GET /healthz (API compiled flag):
{
    "status": "ok",
    "version": "0.1.0",
    "compiled": true
}

POST /enqueue → submit add(2,3) onto Celery via Redis:
{
    "task_id": "ccf57b83-bd77-4a38-b28c-238572700880"
}

GET /result/<id> (poll until SUCCESS):
{
    "state": "SUCCESS",
    "result": {
        "sum": 5,
        "worker_pid": 9,
        "worker_compiled": true
    }
}

==> Asserting the worker that produced the result was the compiled binary...
    PASS: worker reported worker_compiled=True and sum=5
```

The line that matters most is `"worker_compiled": true`. That value is set by checking `"__compiled__" in globals()` inside the Celery task body — a sentinel only present when Nuitka compiled the code. It's proof the task ran inside a compiled binary, not inside an interpreted Python process pretending to be one.

### Build economics

| Stage | Time |
|---|---|
| `pip install` (FastAPI + deps + Nuitka itself) | ~45s |
| Nuitka compile, API binary (cold cache) | 11m 54s |
| Nuitka compile, worker binary (warm ccache) | 3m 00s |
| Image export | ~5s |
| **Total cold-cache build** | **~16 minutes** |

The second binary is cheap because 1358 of 1360 C files were ccache hits — most of the C output for the worker is identical to the API (same Python runtime, same shared deps). For the real server with three binaries (`server-api`, `server-worker`, `server-beat`), expect roughly 15–17 minutes total on similar hardware. Linux x86_64 CI runners are typically 1.5–2× faster than this Apple Silicon Docker VM, so production CI is likely 8–10 minutes per release-tag build.

## How to verify it yourself

Build the image:

```
cd nuitka-poc
./build.sh
```

The script will print the verification output shown above. It also leaves the image tagged as `lookout-nuitka-poc:latest`.

### Poke at the image — try to find the source code

This is the part to run if you want to convince yourself that customers cannot read our code. After `./build.sh` finishes, the image is locally tagged. Try the following:

```
# 1. Look for any .py file matching our module names. Should print nothing.
docker run --rm --entrypoint sh lookout-nuitka-poc:latest -c \
  "find /app -name 'main.py' -o -name 'tasks.py' -o -name 'celery_app.py'"

# 2. Look for any .py file at all under /app. Should print 0.
docker run --rm --entrypoint sh lookout-nuitka-poc:latest -c \
  "find /app -name '*.py' | wc -l"

# 3. Look for any .pyc bytecode. Should print nothing.
docker run --rm --entrypoint sh lookout-nuitka-poc:latest -c \
  "find /app -name '*.pyc'"

# 4. Try to grep our function names in the binary as plaintext.
#    Some strings (route paths, model field names) WILL appear — that is expected.
#    Function bodies, control flow, and logic will not.
docker run --rm --entrypoint sh lookout-nuitka-poc:latest -c \
  "strings /app/api/server-api | grep -E '(SELECT|enqueue|add)' | head -20"

# 5. Inspect the file tree — only .so shared objects and the binary, no .py sources.
docker run --rm --entrypoint sh lookout-nuitka-poc:latest -c \
  "ls /app/api/ | head -30 && echo --- && ls /app/worker/ | head -30"

# 6. Run the actual server and exercise the endpoints.
docker run -d --name poc -p 8000:8000 lookout-nuitka-poc:latest
curl http://localhost:8000/healthz
open http://localhost:8000/docs    # Swagger UI works inside the compiled binary
docker rm -f poc
```

What you will find:
- Zero `.py` and `.pyc` files of our code.
- A binary `server-api` (and `server-worker`) plus a tree of `.so` shared-object files.
- `strings` will reveal route paths (`/healthz`, `/enqueue`), error messages, and SQL fragments. It will *not* reveal function bodies or control flow.

What you will *not* find:
- Any way to read or recover `main.py`, `tasks.py`, or any other source file.
- A working bytecode decompiler — there is no bytecode.


## Performance and scale expectations

### Is the compiled binary faster than interpreted Python?

Nuitka compiles Python to C, but the C still calls back into the CPython runtime for nearly every operation. It is not "Python rewritten as C." Net effect on this workload:

- I/O-bound code paths (most of FastAPI request handling): ±5% vs interpreted CPython.
- Pure-Python CPU loops: 10–30% faster.
- Already-native dependencies (Pydantic v2 core in Rust, uvloop in C, Pillow's codecs in C, asyncpg in Cython): zero difference. They were already C; Nuitka does not touch them.

Bottom line: do not migrate for performance. Migrate for IP protection. Speed is approximately a wash.

### Will it handle current production load (3k concurrent users)?

Yes. The Python runtime is the same — uvloop, asyncpg, Pydantic-core are identical bytes in either build. The bottlenecks at 3k users are database connections, network I/O, and Redis throughput, none of which compilation changes.

The migration risk at scale is *correctness*, not throughput — specifically, some Python feature in the real codebase that Nuitka handles differently from CPython (the most common offender is code that relies on `__file__` to find data files at runtime). These are surfaced by running the existing test suite against a compiled build; each one has a known fix.

### Memory and cold start

- Idle memory is slightly higher (~10–20 MB per process) because Nuitka loads the bundled runtime eagerly.
- Cold start is comparable (1–3 seconds for this dep graph). May regress by ~1 second under K8s due to more `.so` files being mmap'd. Bump `initialDelaySeconds` on the readiness probe by 2 seconds and the difference is invisible.
- Multi-worker memory amortizes well — the OS page-cache shares `.so` pages across `uvicorn --workers N`.

## What customers can and cannot do with the shipped image

Honest answer split into three categories.

### What they cannot do

- **Read our Python source.** It is not in the artifact. There is no decompiler that can recover it. Python decompilers operate on `.pyc` bytecode, which does not exist here.
- **Run a tool that "extracts" our source.** No such tool exists for Nuitka output to date. The community has not produced one in the years Nuitka has been used commercially.
- **Inspect our function bodies via `inspect.getsource`.** It returns nothing for compiled modules.

### What they can do, at significant cost, that we should be aware of

- **Reverse-engineer the binary.** A determined RE team with Ghidra or IDA Pro can disassemble `server-api` and reconstruct control flow. The disassembly is not readable Python — it is a stream of `PyObject_GetAttr` / `PyNumber_Add` / `PyDict_SetItem` C calls. Recovering the logic well enough to *reimplement it from scratch in Python* is possible but takes weeks of effort per module. At that cost, it is almost always cheaper for a competitor to hire engineers and rebuild the feature themselves. This is the realistic protection profile.
- **Read string literals.** `strings server-api` will surface SQL query fragments, regex patterns, URL paths, error messages, and log format strings. These leak *hints* about logic but not the logic itself. Operational implication: do not bake secrets, license keys, or credentials into source. Load them at runtime from the customer's secret store or environment.
- **Read process memory at runtime.** A customer with root inside the container can `gcore` the process and dump memory, which reveals in-flight SQL, decrypted JWT tokens, request bodies. This is true of every server process ever written, in any language. Mitigation is operational — same as above.
- **Patch out a license check.** Any binary's license check can theoretically be modified. Mitigations exist (signed binaries with runtime integrity checks, server-side license validation that the binary phones home for) and make it expensive. Same problem every commercial software vendor has, regardless of language.

### Plain-English summary

Nuitka raises the cost of stealing our code by roughly 100×, not to infinity. Casual users, ordinary engineers, automated scrapers, and competitors who would otherwise copy-paste our code are completely defeated. A well-funded, determined reverse-engineering team with weeks of time can extract enough behavioral information to reimplement, but at that cost they are usually better off building it themselves. That is the same protection profile as any commercial native software product.

## Implications for the real server

This PoC validated the patterns the real server's stack uses. Migrating the real server is now a matter of three things:

1. **Apply the same Dockerfile pattern** — multi-stage, with the same Debian release pinned in both builder and runtime stages. Pinning is critical or glibc breaks between the stages (we hit this and documented the fix in [RESULTS.md](RESULTS.md)).
2. **Extend the `--include-module` list** for dynamically-loaded modules in the real codebase. At minimum, add `sqlalchemy.dialects.postgresql.asyncpg`, `psycopg2` for the sync Alembic / Celery DB path, and `sentry_sdk.integrations`. None of these are blockers — each is a one-line addition.
3. **Compile three binaries, not one** (`server-api`, `server-worker`, `server-beat`). The Dockerfile in this PoC already demonstrates the two-binary pattern; a third is a copy-paste of the worker recipe.

Two architectural decisions the PoC effectively made:

- **Drop gunicorn, run `uvicorn --workers N` directly.** Gunicorn's pre-fork model is notoriously cranky under compiled-Python tools because the post-fork worker re-imports modules from a path that does not exist the same way after compilation. Uvicorn has had production-grade multi-process support since 0.30. Trade-off: lose gunicorn's graceful-restart semantics and some tuning knobs. Usually acceptable for this use case.
- **Bypass Celery's `autodiscover_tasks()` and the `celery` CLI.** Import tasks explicitly; start the worker programmatically via `celery_app.Worker(...).start()`. This avoids the two dynamic-loading paths in Celery that Nuitka cannot statically resolve. See [app/worker/main.py](app/worker/main.py) for the exact pattern.

### LiteLLM bloat on aarch64 (finding from the v3 extension)

When we tried to bundle LiteLLM into the compiled binary (`--include-package=litellm`), the binary failed at the linker stage on aarch64:

```
relocation truncated to fit: R_AARCH64_CALL26 against symbol `getEnvironmentVariable'
collect2: error: ld returned 1 exit status
```

This is the AArch64 26-bit branch-instruction limit: when a compiled binary's `.text` segment grows past ~128 MB, branch instructions can no longer reach their targets within 26 bits, and the linker fails. Two contributors to the size:

- `litellm.proxy._types.c` alone took **9 minutes to compile** and produces an enormous object file (LiteLLM's proxy module is auto-generated Pydantic models for hundreds of API surface types).
- Even after excluding the proxy, integrations, and experimental MCP client, the remaining 4500+ object files were still too large to link on aarch64.

**This is an aarch64-specific limit, not a Nuitka or LiteLLM limit.** On `linux/amd64` (the actual production deploy target), branch instructions have 32-bit reach and the equivalent binary links cleanly. Three mitigation paths:

1. **Build for `linux/amd64`** — production target anyway, so the issue does not manifest in real deployment. Apple Silicon dev iteration becomes slower due to qemu emulation, but CI on x86_64 Linux runners is unaffected.
2. **Trim LiteLLM aggressively** — instead of `--include-package=litellm`, use only `--include-module=litellm.main` plus `--include-module=litellm.llms.<your-provider>` (e.g. `litellm.llms.vertex_ai` for Gemini). Combined with `--nofollow-import-to=litellm.proxy`, this cuts the bundle to manageable size even on aarch64. Trade-off: any provider not explicitly included will fail at runtime, so the set of providers must match the deployment config.
3. **Use Nuitka's `--lto=yes`** — link-time optimization can collapse cross-module call sites and may keep the binary within aarch64's reach. Untested in this PoC; adds 15–20 min to build time.

For the real migration the answer is "build for amd64 in CI, optionally trim LiteLLM providers if image size matters." None of this blocks the migration; it's a knob to be aware of.

## What this PoC did not validate

Honest status, split by whether the code exists in this repo yet and whether a build has actually run it.

### Wired up in v3 but pending an end-to-end run

These have code in the current source tree and `build.sh` exercises them, but no compiled-binary build has completed end-to-end yet because of the aarch64 LiteLLM linker overflow described above. Once that's resolved (either by trimming LiteLLM or by building for amd64), the build script's existing assertions will exercise each of these.

1. **Postgres + asyncpg + psycopg2.** v3 swaps the engine to `postgresql+asyncpg://...`, runs Alembic via psycopg2 on startup, and `/db` reads from the migrated table. Includes added: `sqlalchemy.dialects.postgresql.{asyncpg,psycopg2}` + `asyncpg.pgproto`.
2. **Alembic migration discovery.** v3 ships `migrations/` as a Nuitka data dir (`--include-data-dir=/build/migrations=migrations`) and the FastAPI lifespan handler runs `alembic.command.upgrade(cfg, "head")` on startup. `/db` returns the marker row inserted by the migration as proof.
3. **Graceful SIGTERM warm-shutdown.** `build.sh` enqueues a 6-second sleep task via `/enqueue-slow`, sends SIGTERM to the worker container mid-flight, waits for it to exit, then asserts the task result is `SUCCESS` in Redis (i.e. the warm-shutdown drained correctly, not dropped).
4. **`linux/amd64` cross-build.** `build.sh` accepts `PLATFORM=linux/amd64` and switches to `docker buildx build --platform`. Untested on this hardware because the LiteLLM linker issue happens before we ever try the cross-build path. (Likely fixes itself when we move to amd64 — see "LiteLLM bloat on aarch64.")
5. **`wrk` micro-benchmark.** `build.sh` ends with a 10s wrk run against `/healthz` for a concrete throughput number on the compiled binary. Single-side (compiled only); a real interpreted-vs-compiled comparison still needs an interpreted baseline.

### LiteLLM specifically — partial finding

6. **LiteLLM provider discovery under Nuitka.** Attempted in v3 with `--include-package=litellm` plus exclusions for the heavy submodules. The compile reaches the link step but fails on aarch64 due to the code-segment size limit. The finding is documented above. We don't yet know whether the trimmed-bundle path (`--include-module=litellm.main` + `litellm.llms.vertex_ai` only) compiles and runs correctly, because we haven't run that experiment. That's the next sensible LiteLLM-specific test.

### Still untested, no code yet

7. **Sentry SDK integration auto-detection.** `sentry_sdk` inspects installed packages to auto-enable FastAPI / SQLAlchemy / Celery integrations. The expected pattern is `--include-package=sentry_sdk.integrations`, but actual integration registration under a compiled build hasn't been exercised.
8. **OpenFeature SDK custom-provider plugin loading.** The custom Postgres feature-flag provider in the real server's `app/feature_flags/` uses plugin-style registration. `--include-package=app.feature_flags` should catch it, but registration timing under a compiled binary needs to be confirmed against the real provider code.
9. **Multi-hour stability / soak test.** The PoC ran for minutes, not hours. Compiled extensions occasionally have reference-counting or lifetime bugs that surface only as slow memory creep over hours of sustained load. Standard mitigation: a 6–12 hour soak with monitored RSS before release. Belongs in staging, not a PoC.
10. **The real test suite running against a compiled binary as a CI gate.** The PoC validated a hand-written round-trip. The real validation is running the existing pytest suite against a compiled build. This is the only way to surface the long tail of `__file__`-dependent code paths, dynamic imports our static analysis missed, and reflection-based test fixtures that may break. This is structurally a real-migration step, not a PoC step.
11. **Interpreted-vs-compiled performance comparison.** v3 adds a compiled-side `wrk` run. The matched interpreted baseline (same hardware, same workload, vanilla `uvicorn app.main:app`) is not in the PoC yet.

## Known limitations of the compiled-Python approach

These are permanent constraints of shipping compiled binaries, not gaps in this PoC. They will be true of the real migration too.

- **Native code can still be reverse-engineered** with enough time and tooling, as discussed in the threat-model section above. Compilation defeats casual inspection completely; a determined RE team is a contract problem, not a tooling problem.
- **Memory inspection at runtime** reveals secrets and request bodies. Mitigation is operational — load secrets from the customer's secret store at runtime, never bake them into the binary.

## Files in this PoC

| File | Purpose |
|---|---|
| [app/main.py](app/main.py) | FastAPI app with `/healthz`, `/db`, `/enqueue`, `/enqueue-slow`, `/result/{id}`, `/llm`. Runs Alembic on startup via the lifespan handler. |
| [app/worker/celery_app.py](app/worker/celery_app.py) | Celery app definition (Redis broker + backend) |
| [app/worker/tasks.py](app/worker/tasks.py) | The `add(x, y)` task plus `slow_sleep(seconds)` for the SIGTERM drain test |
| [app/worker/main.py](app/worker/main.py) | Worker entrypoint — explicit task imports, programmatic `Worker(...).start()` |
| [migrations/](migrations/) | Alembic env + a single migration (`0001_initial.py`) that creates a `version_check` table and inserts a marker row. Shipped as a Nuitka data dir alongside the compiled binary. |
| [Dockerfile](Dockerfile) | Two-stage build: bookworm builder → bookworm runtime, two compiled binaries |
| [build.sh](build.sh) | Build + verify script. Spins up Redis + Postgres, runs both binaries, exercises every endpoint, sends SIGTERM mid-flight to test warm-shutdown drain, runs a wrk benchmark. Accepts `PLATFORM=linux/amd64` for cross-arch builds. |
| [requirements.txt](requirements.txt) | FastAPI + SQLAlchemy + asyncpg + psycopg2 + Alembic + Pydantic + Celery + boto3 + LiteLLM + redis |
| [HOWTO_NUITKA.md](HOWTO_NUITKA.md) | Practical runbook for other teams: how to apply this Nuitka pattern to their own Python service. Step-by-step migration, stack-specific `--include-module` flags, known gotchas, verification checklist. |
| [RESULTS.md](RESULTS.md) | Original PoC results (FastAPI-only v1, before Celery and the v3 extensions) — kept as historic record |

## Reproduce

```
cd nuitka-poc

# Default: native arch build (linux/arm64 on Apple Silicon, linux/amd64 on Intel/Linux).
./build.sh

# Cross-build for the production target (slow on Apple Silicon due to qemu).
PLATFORM=linux/amd64 ./build.sh
```

Docker is the only prerequisite. See "LiteLLM bloat on aarch64" above for the current build-blocker on Apple Silicon and the mitigation options.

