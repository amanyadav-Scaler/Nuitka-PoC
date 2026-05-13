from app.worker import tasks  # noqa: F401  -- explicit task registration, bypasses autodiscover
from app.worker.celery_app import celery_app


def run() -> None:
    # Build the Worker directly instead of going through `celery_app.worker_main()`,
    # which routes through the click-based CLI and pulls in dynamic entry-point loading.
    worker = celery_app.Worker(
        loglevel="info",
        concurrency=2,
        queues=["poc"],
    )
    worker.start()


if __name__ == "__main__":
    run()
