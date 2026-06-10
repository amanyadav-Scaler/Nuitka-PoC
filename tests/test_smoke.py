"""Smoke tests — verify imports and pure-Python task logic without external services."""


def test_add_task_logic():
    """The add task returns the correct sum when called without a broker."""
    from app.worker.tasks import add

    result = add.run(2, 3)
    assert result["sum"] == 5


def test_slow_sleep_is_callable():
    """Verify slow_sleep task is importable (module-level import smoke test)."""
    from app.worker.tasks import slow_sleep

    assert callable(slow_sleep)
