"""initial schema with a marker row

Revision ID: 0001
Revises:
Create Date: 2026-05-14 00:00:00

"""
from alembic import op
import sqlalchemy as sa


revision = "0001"
down_revision = None
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.create_table(
        "version_check",
        sa.Column("id", sa.Integer(), primary_key=True),
        sa.Column("note", sa.String(length=200), nullable=False),
    )
    op.execute("INSERT INTO version_check (id, note) VALUES (1, 'alembic-applied')")


def downgrade() -> None:
    op.drop_table("version_check")
