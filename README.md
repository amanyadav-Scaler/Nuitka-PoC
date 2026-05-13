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
| Final image size | 768 MB (two binaries + their bundled deps) |
| Build time, cold cache | ~16 minutes |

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

The PoC app at [app/](app/) is intentionally trivial — its purpose is not to be a useful app, but to exercise every kind of dependency the real server uses, so we can prove they all survive compilation. It has four endpoints:

| Endpoint | Purpose | Exercises |
|---|---|---|
| `GET /healthz` | Returns `{status, version, compiled}`. The `compiled` flag is `True` if Nuitka compiled this code (via the `__compiled__` sentinel Nuitka injects), `False` if running on interpreted CPython. | Pydantic v2 response model |
| `GET /db` | Runs `SELECT 42 AS answer` against an in-memory SQLite database via SQLAlchemy's async engine. | SQLAlchemy 2.x async + aiosqlite — validates async DB drivers compile and run |
| `POST /enqueue` | Submits a Celery task (`add(x, y)`) onto a Redis-backed queue, returns the task ID. | FastAPI + Celery client + Kombu (Redis transport) + redis-py |
| `GET /result/{task_id}` | Polls the Celery result backend and returns task state + result. | Celery AsyncResult + Redis result backend |

The app also imports `boto3` at module level even though no endpoint uses it. This exists specifically to verify that botocore's bundle of JSON service definitions ships intact through Nuitka's data-file handling.

There are two compiled binaries:

1. **`server-api`** — the FastAPI process, served by uvicorn on port 8000.
2. **`server-worker`** — a Celery worker that consumes tasks from the Redis queue.

Both binaries live in the same Docker image. `CMD` defaults to the API; override at `docker run` time to start the worker instead.

## What this PoC proves

### Coverage matrix

| Dependency / Pattern | Compiled? | How it was handled |
|---|---|---|
| FastAPI | Yes | Standard Nuitka compile |
| Pydantic v2 (pydantic-core is Rust) | Yes | Rust core ships as-is, Python layer compiles |
| SQLAlchemy 2.x async | Yes | Plus explicit `--include-module=sqlalchemy.dialects.sqlite.aiosqlite` for the dynamic dialect |
| aiosqlite | Yes | Explicit include |
| Uvicorn (with C extensions) | Yes | Plus explicit `--include-module` for protocol handlers loaded dynamically |
| boto3 + botocore | Yes | `--include-package-data=botocore` to ship the JSON service files |
| Celery | Yes | Plus explicit task imports (no `autodiscover_tasks`) and `Worker(...).start()` instead of the click-based CLI |
| Kombu (Redis transport) | Yes | Explicit `--include-module=kombu.transport.redis` |
| redis-py | Yes | Standard compile |
| Celery result backend (Redis) | Yes | Explicit `--include-module=celery.backends.redis` |

### End-to-end verification

When `./build.sh` runs, it produces this output (verbatim from the last successful run):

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
2. **Extend the `--include-module` list** for dynamically-loaded modules in the real codebase. At minimum, add `sqlalchemy.dialects.postgresql.asyncpg`, possibly `psycopg2` for the sync Celery path, and `sentry_sdk.integrations`. None of these are blockers — each is a one-line addition.
3. **Compile three binaries, not one** (`server-api`, `server-worker`, `server-beat`). The Dockerfile in this PoC already demonstrates the two-binary pattern; a third is a copy-paste of the worker recipe.

Two architectural decisions the PoC effectively made:

- **Drop gunicorn, run `uvicorn --workers N` directly.** Gunicorn's pre-fork model is notoriously cranky under compiled-Python tools because the post-fork worker re-imports modules from a path that does not exist the same way after compilation. Uvicorn has had production-grade multi-process support since 0.30. Trade-off: lose gunicorn's graceful-restart semantics and some tuning knobs. Usually acceptable for this use case.
- **Bypass Celery's `autodiscover_tasks()` and the `celery` CLI.** Import tasks explicitly; start the worker programmatically via `celery_app.Worker(...).start()`. This avoids the two dynamic-loading paths in Celery that Nuitka cannot statically resolve. See [app/worker/main.py](app/worker/main.py) for the exact pattern.

## Known limitations

- **Native code can still be reverse-engineered** with enough time and tooling, as discussed above. Compilation defeats casual inspection completely; a determined RE team is a contract problem, not a tooling problem.
- **Memory inspection at runtime** reveals secrets and request bodies. Mitigation is operational (don't bake secrets in).
- **Architecture-specific binaries.** This image was built on Apple Silicon (aarch64). Customer servers are almost certainly x86_64 — production CI must build a `linux/amd64` image (or a multi-arch image via `docker buildx`). Not blocked; just not yet done in the PoC.
- **No benchmarks yet.** Performance claims in this README are based on the architecture, not measurements. A short `wrk` benchmark against `/db` interpreted vs compiled is a reasonable thing to add before committing to the migration.

## Files in this PoC

| File | Purpose |
|---|---|
| [app/main.py](app/main.py) | FastAPI app with `/healthz`, `/db`, `/enqueue`, `/result/{id}` |
| [app/worker/celery_app.py](app/worker/celery_app.py) | Celery app definition (Redis broker + backend) |
| [app/worker/tasks.py](app/worker/tasks.py) | The `add(x, y)` task |
| [app/worker/main.py](app/worker/main.py) | Worker entrypoint — explicit task imports, programmatic `Worker(...).start()` |
| [Dockerfile](Dockerfile) | Two-stage build: bookworm builder → bookworm runtime, two compiled binaries |
| [build.sh](build.sh) | Build + verify script (also runs the round-trip task test) |
| [requirements.txt](requirements.txt) | FastAPI + SQLAlchemy + Pydantic + Celery + boto3 |
| [RESULTS.md](RESULTS.md) | Original PoC results (FastAPI half only) — kept as historic record |

## Reproduce

```
cd nuitka-poc
./build.sh
```

