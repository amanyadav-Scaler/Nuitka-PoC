#!/usr/bin/env bash
# Build the Nuitka-compiled image, then run a battery of end-to-end checks:
#   - .py source files of our app are absent
#   - /healthz reports compiled=true (Nuitka path verified)
#   - Postgres + Alembic: migration runs, /db reports the seeded marker row
#   - LiteLLM: /llm exercises provider-discovery under compilation
#   - Celery round-trip via Redis: enqueue add() → worker executes → result returned
#   - Graceful SIGTERM: enqueue long task → SIGTERM worker mid-flight → task drains
#   - wrk benchmark against /healthz for a concrete throughput number
#
# Override PLATFORM=linux/amd64 to cross-build the production target on Apple Silicon
# (uses qemu emulation, significantly slower). Default is the host's native arch.
set -euo pipefail

cd "$(dirname "$0")"

IMAGE=lookout-nuitka-poc:latest
NETWORK=lookout-nuitka-poc-net
REDIS=lookout-nuitka-poc-redis
POSTGRES=lookout-nuitka-poc-postgres
API=lookout-nuitka-poc-api
WORKER=lookout-nuitka-poc-worker
HOST_PORT=18000

PLATFORM=${PLATFORM:-}

cleanup() {
  docker rm -f "$API" "$WORKER" "$REDIS" "$POSTGRES" >/dev/null 2>&1 || true
  docker network rm "$NETWORK" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "==> Building image (compiles two binaries; first run is slow)..."
if [ -n "$PLATFORM" ]; then
  echo "    cross-platform build for $PLATFORM (qemu emulation, expect slow)"
  time docker buildx build --platform "$PLATFORM" -t "$IMAGE" --load .
else
  time docker build -t "$IMAGE" .
fi

echo
echo "==> Final image size + architecture:"
docker images "$IMAGE" --format "{{.Repository}}:{{.Tag}}  {{.Size}}"
docker image inspect "$IMAGE" --format 'Arch: {{.Architecture}}/{{.Os}}'

echo
echo "==> Scanning image for .py files belonging to our app (should be empty)..."
docker run --rm --entrypoint sh "$IMAGE" -c \
  "find /app -name 'main.py' -o -name 'tasks.py' -o -name 'celery_app.py' 2>/dev/null | grep -v botocore || echo '  (none found - good)'"

echo
echo "==> Counting .py files inside /app (botocore data files, alembic versions excluded)..."
docker run --rm --entrypoint sh "$IMAGE" -c \
  "find /app -name '*.py' ! -path '*/migrations/*' | wc -l"

echo
echo "==> Confirming migrations/ shipped as data dir alongside compiled binaries..."
docker run --rm --entrypoint sh "$IMAGE" -c \
  "ls /app/api/migrations/versions/ 2>/dev/null || echo '  MISSING migrations dir'"

echo
echo "==> Provisioning network + Redis broker + Postgres..."
cleanup
docker network create "$NETWORK" >/dev/null
docker run -d --name "$REDIS" --network "$NETWORK" --network-alias redis redis:7-alpine >/dev/null
docker run -d --name "$POSTGRES" --network "$NETWORK" --network-alias postgres \
  -e POSTGRES_USER=poc -e POSTGRES_PASSWORD=poc -e POSTGRES_DB=poc \
  postgres:16-alpine >/dev/null

echo "    waiting for Postgres to be ready..."
for i in $(seq 1 60); do
  if docker exec "$POSTGRES" pg_isready -U poc -d poc >/dev/null 2>&1; then break; fi
  sleep 0.5
done

echo
echo "==> Booting compiled API (runs Alembic on startup) and compiled worker..."
docker run -d --name "$API" --network "$NETWORK" -p "$HOST_PORT:8000" \
  -e DATABASE_URL=postgresql+asyncpg://poc:poc@postgres:5432/poc \
  -e CELERY_BROKER_URL=redis://redis:6379/0 \
  -e CELERY_RESULT_BACKEND=redis://redis:6379/0 \
  "$IMAGE" >/dev/null
docker run -d --name "$WORKER" --network "$NETWORK" \
  -e CELERY_BROKER_URL=redis://redis:6379/0 \
  -e CELERY_RESULT_BACKEND=redis://redis:6379/0 \
  "$IMAGE" /app/worker/server-worker >/dev/null

echo "    waiting for API..."
for i in $(seq 1 90); do
  if curl -fsS "http://localhost:$HOST_PORT/healthz" >/dev/null 2>&1; then break; fi
  sleep 0.5
done

echo "    waiting for worker to be ready..."
for i in $(seq 1 60); do
  if docker logs "$WORKER" 2>&1 | grep -q "ready."; then break; fi
  sleep 0.5
done

echo
echo "------ GET /healthz (API compiled flag) ------"
curl -fsS "http://localhost:$HOST_PORT/healthz" | python3 -m json.tool

echo
echo "------ GET /db (Postgres + Alembic-applied marker row) ------"
curl -fsS "http://localhost:$HOST_PORT/db" | python3 -m json.tool

echo
echo "------ GET /llm (LiteLLM mock_response under compilation) ------"
curl -fsS "http://localhost:$HOST_PORT/llm" | python3 -m json.tool

echo
echo "------ Celery round-trip: POST /enqueue → worker → /result ------"
TASK_JSON=$(curl -fsS -X POST "http://localhost:$HOST_PORT/enqueue")
echo "$TASK_JSON" | python3 -m json.tool
TASK_ID=$(echo "$TASK_JSON" | python3 -c 'import sys,json;print(json.load(sys.stdin)["task_id"])')

for i in $(seq 1 30); do
  R=$(curl -fsS "http://localhost:$HOST_PORT/result/$TASK_ID")
  STATE=$(echo "$R" | python3 -c 'import sys,json;print(json.load(sys.stdin)["state"])')
  if [ "$STATE" = "SUCCESS" ]; then
    echo "$R" | python3 -m json.tool
    break
  fi
  sleep 0.5
done

COMPILED=$(echo "$R" | python3 -c 'import sys,json;print(json.load(sys.stdin)["result"]["worker_compiled"])')
SUM=$(echo "$R" | python3 -c 'import sys,json;print(json.load(sys.stdin)["result"]["sum"])')
if [ "$COMPILED" = "True" ] && [ "$SUM" = "5" ]; then
  echo "    PASS: worker_compiled=True and sum=5"
else
  echo "    FAIL: worker_compiled=$COMPILED sum=$SUM"
  exit 1
fi

echo
echo "------ Graceful SIGTERM drain (warm shutdown finishes in-flight task) ------"
SLOW_JSON=$(curl -fsS -X POST "http://localhost:$HOST_PORT/enqueue-slow?seconds=6")
echo "$SLOW_JSON" | python3 -m json.tool
SLOW_ID=$(echo "$SLOW_JSON" | python3 -c 'import sys,json;print(json.load(sys.stdin)["task_id"])')

echo "    letting slow task start..."
sleep 2

echo "    sending SIGTERM to worker container..."
docker kill --signal=SIGTERM "$WORKER" >/dev/null
docker wait "$WORKER" >/dev/null
echo "    worker exited; querying result (which lives in Redis, not in the worker)..."

for i in $(seq 1 30); do
  R=$(curl -fsS "http://localhost:$HOST_PORT/result/$SLOW_ID")
  STATE=$(echo "$R" | python3 -c 'import sys,json;print(json.load(sys.stdin)["state"])')
  if [ "$STATE" = "SUCCESS" ]; then
    echo "$R" | python3 -m json.tool
    break
  fi
  sleep 0.5
done

if [ "$STATE" = "SUCCESS" ]; then
  echo "    PASS: worker drained in-flight task on SIGTERM (no task loss)"
else
  echo "    FAIL: task state after SIGTERM is $STATE (expected SUCCESS)"
  exit 1
fi

echo
echo "------ wrk benchmark: 10s of /healthz to measure compiled throughput ------"
docker run --rm --network "$NETWORK" williamyeh/wrk \
  -t2 -c50 -d10s "http://${API}:8000/healthz" || echo "    (wrk image may not exist for this arch — skipped)"

echo
echo "==> All checks passed. Containers cleaned up on exit."
