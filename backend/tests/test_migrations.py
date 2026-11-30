"""Migrations must match the models and be reversible."""

from alembic import command
from sqlalchemy import create_engine, text
from sqlalchemy.engine import make_url

from tests.conftest import BASE_URL, alembic_config


def test_models_match_migrations(database_url):
    # Raises if autogenerate would produce a new migration.
    command.check(alembic_config(database_url))


def test_downgrade_and_upgrade_roundtrip():
    url = make_url(BASE_URL)
    name = f"{url.database}_migrations"
    scratch = url.set(database=name).render_as_string(hide_password=False)
    admin = create_engine(BASE_URL, isolation_level="AUTOCOMMIT")
    with admin.connect() as conn:
        conn.execute(text(f'DROP DATABASE IF EXISTS "{name}" WITH (FORCE)'))
        conn.execute(text(f'CREATE DATABASE "{name}"'))
    try:
        cfg = alembic_config(scratch)
        command.upgrade(cfg, "head")
        command.downgrade(cfg, "base")
        command.upgrade(cfg, "head")
    finally:
        with admin.connect() as conn:
            conn.execute(text(f'DROP DATABASE IF EXISTS "{name}" WITH (FORCE)'))
        admin.dispose()
