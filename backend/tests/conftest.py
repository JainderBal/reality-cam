"""Test fixtures.

Tests run against a real Postgres + pgvector (``docker compose up -d db``) in a
dedicated ``<db>_test`` database that is recreated and migrated once per run.
Each test starts from empty tables.
"""

import os
from collections.abc import Iterator
from pathlib import Path

import pytest
from alembic import command
from alembic.config import Config
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, text
from sqlalchemy.engine import Engine, make_url
from sqlalchemy.orm import Session, sessionmaker

from app.api.context import get_labeller, get_session_factory
from app.config import Settings, get_settings
from app.context import RuleLabeller
from app.db import get_session
from app.main import app

BACKEND_DIR = Path(__file__).resolve().parents[1]
BASE_URL = os.environ.get("RC_DATABASE_URL", Settings().database_url)


def _test_url() -> str:
    url = make_url(BASE_URL)
    return url.set(database=f"{url.database}_test").render_as_string(hide_password=False)


def alembic_config(url: str) -> Config:
    cfg = Config(str(BACKEND_DIR / "alembic.ini"))
    cfg.set_main_option("script_location", str(BACKEND_DIR / "migrations"))
    cfg.set_main_option("sqlalchemy.url", url)
    cfg.attributes["configure_logger"] = False
    return cfg


@pytest.fixture(scope="session")
def database_url() -> Iterator[str]:
    test_url = _test_url()
    name = make_url(test_url).database
    admin = create_engine(BASE_URL, isolation_level="AUTOCOMMIT")
    with admin.connect() as conn:
        conn.execute(text(f'DROP DATABASE IF EXISTS "{name}" WITH (FORCE)'))
        conn.execute(text(f'CREATE DATABASE "{name}"'))
    command.upgrade(alembic_config(test_url), "head")
    yield test_url
    with admin.connect() as conn:
        conn.execute(text(f'DROP DATABASE IF EXISTS "{name}" WITH (FORCE)'))
    admin.dispose()


@pytest.fixture(scope="session")
def engine(database_url: str) -> Iterator[Engine]:
    eng = create_engine(database_url)
    yield eng
    eng.dispose()


@pytest.fixture
def session_factory(engine: Engine) -> Iterator[sessionmaker[Session]]:
    with engine.begin() as conn:
        conn.execute(
            text(
                "TRUNCATE embeddings, reference_samples, recognition_profiles, people, "
                "camera_commands, moment_storylines, moment_people, moments, storylines, "
                "observations, "
                "recordings, shows RESTART IDENTITY CASCADE"
            )
        )
    yield sessionmaker(bind=engine, expire_on_commit=False)


@pytest.fixture
def session(session_factory: sessionmaker[Session]) -> Iterator[Session]:
    with session_factory() as s:
        yield s


@pytest.fixture
def settings() -> Settings:
    return Settings(match_known_distance=0.35, match_uncertain_distance=0.5, match_min_margin=0.05)


@pytest.fixture
def client(session_factory: sessionmaker[Session], settings: Settings) -> Iterator[TestClient]:
    def _session() -> Iterator[Session]:
        with session_factory() as s:
            yield s

    app.dependency_overrides[get_session] = _session
    app.dependency_overrides[get_settings] = lambda: settings
    app.dependency_overrides[get_session_factory] = lambda: session_factory
    app.dependency_overrides[get_labeller] = lambda: RuleLabeller()
    with TestClient(app) as c:
        yield c
    app.dependency_overrides.clear()
