import os
import time

from app.worker.celery_app import celery_app


@celery_app.task(name="poc.add")
def add(x: int, y: int) -> dict:
    return {
        "sum": x + y,
        "worker_pid": os.getpid(),
        "worker_compiled": "__compiled__" in globals(),
    }


@celery_app.task(name="poc.slow_sleep", bind=True)
def slow_sleep(self, seconds: int) -> dict:
    # Used to test graceful SIGTERM warm-shutdown: this task is in-flight when
    # SIGTERM arrives. The worker is expected to drain (finish this task)
    # before exiting; if it does, the result should still appear via Redis.
    start = time.time()
    time.sleep(seconds)
    return {
        "slept": seconds,
        "elapsed": round(time.time() - start, 3),
        "worker_pid": os.getpid(),
        "worker_compiled": "__compiled__" in globals(),
    }
