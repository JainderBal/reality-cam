"""Steering a live recording's camera from the backend (e.g. by an agent
over MCP): commands are queued here and the edge agent picks them up about
once a second, like the directives it reads on stdin."""

import re
import uuid
from datetime import UTC, datetime, timedelta
from typing import Annotated

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel, Field
from sqlalchemy import select
from sqlalchemy.orm import Session

from app.db import get_session
from app.models import CameraCommand, Person, Recording

router = APIRouter(tags=["camera"])
SessionDep = Annotated[Session, Depends(get_session)]

LIVE_WITHIN = timedelta(seconds=30)
UUID = r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
COMMAND = re.compile(
    rf"^(auto|find|hold|wide|follow [1-9][0-9]*|follow person {UUID}|(room|goto|save) [a-z0-9_-]+)$"
)


def is_live(recording: Recording, now: datetime | None = None) -> bool:
    now = now or datetime.now(UTC)
    return (
        recording.ended_at is None
        and recording.last_seen_at is not None
        and now - recording.last_seen_at <= LIVE_WITHIN
    )


def seen(recording: Recording) -> None:
    recording.last_seen_at = datetime.now(UTC)


HELP = (
    "auto | find | hold | wide | follow <track> | follow person <person id> | "
    "room <home> | goto <name> | save <name>"
)


class CommandIn(BaseModel):
    command: str = Field(min_length=1, max_length=200, description=HELP)


class CommandOut(BaseModel):
    id: int
    command: str
    created_at: datetime
    delivered_at: datetime | None


class LiveRecording(BaseModel):
    id: uuid.UUID
    title: str | None
    device: str | None
    started_at: datetime
    last_seen_at: datetime | None


def _recording(session: Session, recording_id: uuid.UUID) -> Recording:
    recording = session.get(Recording, recording_id)
    if recording is None:
        raise HTTPException(404, f"recording {recording_id} not found")
    return recording


@router.get("/recordings/live", response_model=list[LiveRecording])
def live_recordings(session: SessionDep) -> list[Recording]:
    """Recordings whose edge agent is running now (heard from in the last 30 s)."""
    cutoff = datetime.now(UTC) - LIVE_WITHIN
    return list(
        session.scalars(
            select(Recording)
            .where(Recording.ended_at.is_(None), Recording.last_seen_at >= cutoff)
            .order_by(Recording.last_seen_at.desc())
        )
    )


@router.post("/recordings/{recording_id}/commands", response_model=CommandOut, status_code=201)
def send_command(recording_id: uuid.UUID, body: CommandIn, session: SessionDep) -> CameraCommand:
    recording = _recording(session, recording_id)
    if not is_live(recording):
        raise HTTPException(409, "this recording's camera is not running")
    command = " ".join(body.command.strip().lower().split())
    if not COMMAND.match(command):
        raise HTTPException(
            422,
            f"unknown camera command {body.command!r}; use {HELP}",
        )
    if command.startswith("follow person "):
        person_id = uuid.UUID(command.removeprefix("follow person "))
        if session.get(Person, person_id) is None:
            raise HTTPException(404, f"person {person_id} not found")
    cmd = CameraCommand(recording_id=recording_id, command=command)
    session.add(cmd)
    session.commit()
    return cmd


@router.get("/recordings/{recording_id}/commands", response_model=list[CommandOut])
def take_commands(
    recording_id: uuid.UUID, session: SessionDep, after: int = 0
) -> list[CameraCommand]:
    """For the edge agent: commands newer than `after` (marked delivered)."""
    recording = _recording(session, recording_id)
    seen(recording)
    commands = list(
        session.scalars(
            select(CameraCommand)
            .where(CameraCommand.recording_id == recording_id, CameraCommand.id > after)
            .order_by(CameraCommand.id)
        )
    )
    now = datetime.now(UTC)
    for c in commands:
        c.delivered_at = c.delivered_at or now
    session.commit()
    return commands
