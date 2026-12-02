import uuid
from typing import Annotated

from fastapi import APIRouter, BackgroundTasks, Depends, HTTPException
from sqlalchemy import select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session

from app.api.context import FactoryDep, LabellerDep, SettingsDep, run_engine
from app.db import get_session
from app.models import Recording, Show
from app.schemas import RecordingCreate, RecordingEnd, RecordingOut, ShowCreate, ShowOut

router = APIRouter(tags=["recordings"])

SessionDep = Annotated[Session, Depends(get_session)]


@router.post("/shows", response_model=ShowOut, status_code=201)
def create_show(body: ShowCreate, session: SessionDep) -> Show:
    show = Show(name=body.name.strip())
    session.add(show)
    try:
        session.commit()
    except IntegrityError:
        session.rollback()
        raise HTTPException(409, f"show {body.name!r} already exists") from None
    return show


@router.get("/shows", response_model=list[ShowOut])
def list_shows(session: SessionDep) -> list[Show]:
    return list(session.scalars(select(Show).order_by(Show.name)))


@router.post("/recordings", response_model=RecordingOut, status_code=201)
def create_recording(body: RecordingCreate, session: SessionDep) -> Recording:
    if body.show_id is not None and session.get(Show, body.show_id) is None:
        raise HTTPException(404, f"show {body.show_id} not found")
    recording = Recording(**body.model_dump())
    session.add(recording)
    session.commit()
    return recording


@router.get("/recordings", response_model=list[RecordingOut])
def list_recordings(session: SessionDep, show_id: uuid.UUID | None = None) -> list[Recording]:
    stmt = select(Recording).order_by(Recording.started_at.desc())
    if show_id is not None:
        stmt = stmt.where(Recording.show_id == show_id)
    return list(session.scalars(stmt))


@router.post("/recordings/{recording_id}/end", response_model=RecordingOut)
def end_recording(
    recording_id: uuid.UUID,
    body: RecordingEnd,
    session: SessionDep,
    background: BackgroundTasks,
    factory: FactoryDep,
    labeller: LabellerDep,
    settings: SettingsDep,
) -> Recording:
    recording = session.get(Recording, recording_id)
    if recording is None:
        raise HTTPException(404, f"recording {recording_id} not found")
    if recording.ended_at is not None:
        raise HTTPException(409, "recording already ended")
    if body.ended_at < recording.started_at:
        raise HTTPException(422, "ended_at is before started_at")
    recording.ended_at = body.ended_at
    session.commit()
    # Close and label the last moment, and cut its clip.
    background.add_task(run_engine, factory, recording_id, labeller, settings, final=True)
    return recording
