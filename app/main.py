import os
import sys
from contextlib import asynccontextmanager
from pathlib import Path

import boto3  # noqa: F401  -- validates botocore data-file inclusion under Nuitka
import litellm
from alembic import command as alembic_command
from alembic.config import Config as AlembicConfig
from fastapi import FastAPI, HTTPException
from pydantic import BaseModel
from sqlalchemy import text
from sqlalchemy.ext.asyncio import create_async_engine

from app.worker.celery_app import celery_app
from app.worker.tasks import add as add_task, slow_sleep as slow_task

DATABASE_URL = os.environ.get(
    "DATABASE_URL",
    "postgresql+asyncpg://poc:poc@postgres:5432/poc",
)

engine = create_async_engine(DATABASE_URL)


def _migrations_dir() -> str:
    # Locate migrations/ next to the binary at runtime. Under Nuitka standalone,
    # __file__ does not exist for compiled modules; the .dist directory is the
    # process binary's parent. sys.argv[0] is the binary path.
    binary_dir = Path(sys.argv[0]).resolve().parent
    candidates = [
        binary_dir / "migrations",
        Path(__file__).resolve().parent.parent / "migrations" if "__file__" in globals() else None,
    ]
    for c in candidates:
        if c is not None and c.is_dir():
            return str(c)
    raise RuntimeError(f"could not locate migrations dir; tried: {candidates}")


def run_migrations() -> None:
    cfg = AlembicConfig()
    cfg.set_main_option("script_location", _migrations_dir())
    cfg.set_main_option("sqlalchemy.url", DATABASE_URL)
    alembic_command.upgrade(cfg, "head")


@asynccontextmanager
async def lifespan(app: FastAPI):
    run_migrations()
    yield


app = FastAPI(title="Nuitka PoC", lifespan=lifespan)


class HealthResponse(BaseModel):
    status: str
    version: str
    compiled: bool


class DbResponse(BaseModel):
    answer: int
    driver: str
    migration_marker: str


class EnqueueResponse(BaseModel):
    task_id: str


class ResultResponse(BaseModel):
    state: str
    result: dict | None


class LlmResponse(BaseModel):
    provider_path: str
    content: str


@app.get("/healthz", response_model=HealthResponse)
async def healthz() -> HealthResponse:
    return HealthResponse(
        status="ok",
        version="0.2.0",
        compiled="__compiled__" in globals(),
    )


@app.get("/db", response_model=DbResponse)
async def db_check() -> DbResponse:
    async with engine.connect() as conn:
        answer_row = (await conn.execute(text("SELECT 42 AS answer"))).one()
        marker_row = (await conn.execute(text("SELECT note FROM version_check WHERE id = 1"))).one()
    return DbResponse(
        answer=answer_row.answer,
        driver="postgresql+asyncpg",
        migration_marker=marker_row.note,
    )


@app.post("/enqueue", response_model=EnqueueResponse)
def enqueue(x: int = 2, y: int = 3) -> EnqueueResponse:
    return EnqueueResponse(task_id=add_task.delay(x, y).id)


@app.post("/enqueue-slow", response_model=EnqueueResponse)
def enqueue_slow(seconds: int = 6) -> EnqueueResponse:
    return EnqueueResponse(task_id=slow_task.delay(seconds).id)


@app.get("/result/{task_id}", response_model=ResultResponse)
def get_result(task_id: str) -> ResultResponse:
    async_result = celery_app.AsyncResult(task_id)
    state = async_result.state
    if state == "FAILURE":
        raise HTTPException(status_code=500, detail=str(async_result.result))
    payload = async_result.result if async_result.ready() else None
    return ResultResponse(state=state, result=payload)


@app.get("/llm", response_model=LlmResponse)
def llm() -> LlmResponse:
    # mock_response bypasses actual provider API calls but still exercises
    # LiteLLM's dynamic provider-discovery + routing code paths under Nuitka.
    resp = litellm.completion(
        model="gemini/gemini-1.5-flash",
        messages=[{"role": "user", "content": "hello"}],
        mock_response="hello from nuitka-compiled litellm",
    )
    content = resp["choices"][0]["message"]["content"]
    return LlmResponse(provider_path="gemini/gemini-1.5-flash", content=content)


def run() -> None:
    import uvicorn
    uvicorn.run(app, host="0.0.0.0", port=8000, log_level="info")


if __name__ == "__main__":
    run()
