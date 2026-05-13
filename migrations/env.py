import os
from logging.config import fileConfig

from alembic import context
from sqlalchemy import engine_from_config, pool

config = context.config

if config.config_file_name is not None:
    fileConfig(config.config_file_name)

# Override the placeholder URL from alembic.ini with the runtime DATABASE_URL.
# We need a sync driver here (psycopg2 or pg8000) because Alembic uses a sync engine.
# Translate the app's async URL to a sync one if needed.
db_url = os.environ.get("DATABASE_URL", "")
sync_url = db_url.replace("+asyncpg", "").replace("postgresql://", "postgresql+psycopg2://", 1)
if sync_url and not sync_url.startswith("postgresql+"):
    sync_url = sync_url.replace("postgresql", "postgresql+psycopg2", 1)
if sync_url:
    config.set_main_option("sqlalchemy.url", sync_url)

target_metadata = None


def run_migrations_offline() -> None:
    url = config.get_main_option("sqlalchemy.url")
    context.configure(
        url=url,
        target_metadata=target_metadata,
        literal_binds=True,
        dialect_opts={"paramstyle": "named"},
    )
    with context.begin_transaction():
        context.run_migrations()


def run_migrations_online() -> None:
    connectable = engine_from_config(
        config.get_section(config.config_ini_section, {}),
        prefix="sqlalchemy.",
        poolclass=pool.NullPool,
    )
    with connectable.connect() as connection:
        context.configure(connection=connection, target_metadata=target_metadata)
        with context.begin_transaction():
            context.run_migrations()


if context.is_offline_mode():
    run_migrations_offline()
else:
    run_migrations_online()
