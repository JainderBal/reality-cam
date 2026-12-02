"""Observations in, moments / storylines / clips out."""

import logging
import shutil
import uuid
from datetime import UTC, datetime
from typing import Annotated

from fastapi import APIRouter, BackgroundTasks, Depends, HTTPException
from fastapi.responses import FileResponse
from sqlalchemy import select
from sqlalchemy.orm import Session, sessionmaker

from app.clips import ClipError, cut_clip
from app.config import Settings, get_settings
from app.context import (
    Labeller,
    RuleLabeller,
    drop_empty_storylines,
    process_recording,
    search_text_for,
)
from app.db import get_session, get_sessionmaker
from app.models import (
    Moment,
    MomentPerson,
    Observation,
    Person,
    Recording,
    Storyline,
    StorylineStatus,
)
from app.schemas import (
    MomentOut,
    MomentPersonOut,
    MomentUpdate,
    ObservationsAccepted,
    ObservationsIn,
    ProcessOut,
    StorylineMerge,
    StorylineOut,
    StorylineRef,
    StorylineUpdate,
    TranscriptLine,
)

log = logging.getLogger(__name__)
router = APIRouter(tags=["context"])

SessionDep = Annotated[Session, Depends(get_session)]
SettingsDep = Annotated[Settings, Depends(get_settings)]


def get_session_factory() -> sessionmaker[Session]:
    """Sessions for background work (overridden in tests)."""
    return get_sessionmaker()


def get_labeller(settings: SettingsDep) -> Labeller:
    """The API with a key, else the Claude Code CLI (subscription), else rules."""
    choice = settings.labeller
    if choice == "api" or (choice == "auto" and settings.anthropic_api_key):
        from app.claude import ClaudeApiLabeller

        return ClaudeApiLabeller(
            settings.anthropic_api_key or "", settings.context_model, settings.context_effort
        )
    if choice == "cli" or (choice == "auto" and shutil.which(settings.claude_cli)):
        from app.claude import ClaudeCliLabeller

        return ClaudeCliLabeller(
            settings.context_model,
            settings.claude_cli,
            effort=settings.context_effort,
            oauth_token=settings.claude_code_oauth_token,
        )
    return RuleLabeller()


FactoryDep = Annotated[sessionmaker[Session], Depends(get_session_factory)]
LabellerDep = Annotated[Labeller, Depends(get_labeller)]


def run_engine(
    factory: sessionmaker[Session],
    recording_id: uuid.UUID,
    labeller: Labeller,
    settings: Settings,
    final: bool = False,
) -> None:
    """Background job: update moments, then cut clips for moments that closed."""
    closed: list[tuple[uuid.UUID, str, float, float]] = []

    def remember(moment: Moment) -> None:
        recording = moment_recording.get(moment.recording_id)
        if recording and recording.media_dir:
            closed.append((moment.id, recording.media_dir, moment.start_t, moment.end_t))

    with factory() as session:
        moment_recording = {recording_id: session.get(Recording, recording_id)}
        try:
            process_recording(
                session, recording_id, labeller, settings, final=final, on_closed=remember
            )
        except Exception:
            log.exception("context engine failed for recording %s", recording_id)
            return
    pad = settings.clip_pad_seconds
    for moment_id, media_dir, start, end in closed:
        try:
            cut_clip(media_dir, f"moment-{moment_id}", start - pad, end + pad)
        except ClipError as e:
            log.warning("clip for moment %s: %s", moment_id, e)


def _recording(session: Session, recording_id: uuid.UUID) -> Recording:
    recording = session.get(Recording, recording_id)
    if recording is None:
        raise HTTPException(404, f"recording {recording_id} not found")
    return recording


@router.post(
    "/recordings/{recording_id}/observations", response_model=ObservationsAccepted, status_code=202
)
def add_observations(
    recording_id: uuid.UUID,
    body: ObservationsIn,
    session: SessionDep,
    background: BackgroundTasks,
    factory: FactoryDep,
    labeller: LabellerDep,
    settings: SettingsDep,
) -> ObservationsAccepted:
    _recording(session, recording_id)
    known = {o.person_id for o in body.observations if o.person_id}
    if known:
        found = set(session.scalars(select(Person.id).where(Person.id.in_(known))))
        if missing := known - found:
            raise HTTPException(422, f"unknown person ids: {sorted(map(str, missing))}")
    session.get(Recording, recording_id).last_seen_at = datetime.now(UTC)  # still running
    session.add_all(
        Observation(recording_id=recording_id, **o.model_dump()) for o in body.observations
    )
    session.commit()
    background.add_task(run_engine, factory, recording_id, labeller, settings)
    return ObservationsAccepted(accepted=len(body.observations))


@router.post("/recordings/{recording_id}/process", response_model=ProcessOut)
def process(
    recording_id: uuid.UUID,
    session: SessionDep,
    labeller: LabellerDep,
    settings: SettingsDep,
    background: BackgroundTasks,
    final: bool = False,
) -> ProcessOut:
    """Run the context engine now (``final`` closes the open moment)."""
    recording = _recording(session, recording_id)
    media_dir = recording.media_dir
    result = process_recording(session, recording_id, labeller, settings, final=final)
    if media_dir:
        for moment_id in result.closed:
            m = session.get(Moment, moment_id)
            pad = settings.clip_pad_seconds
            background.add_task(_cut_quietly, media_dir, moment_id, m.start_t - pad, m.end_t + pad)
    return ProcessOut(opened=result.opened, closed=len(result.closed), labelled=result.labelled)


def _cut_quietly(media_dir: str, moment_id: uuid.UUID, start: float, end: float) -> None:
    try:
        cut_clip(media_dir, f"moment-{moment_id}", start, end)
    except ClipError as e:
        log.warning("clip for moment %s: %s", moment_id, e)


# --- reading ----------------------------------------------------------------------


def _person_out(session: Session, person_id: uuid.UUID, spoke: float) -> MomentPersonOut:
    p = session.get(Person, person_id)
    return MomentPersonOut(
        person_id=person_id, code=p.code, name=p.display_name, spoke_seconds=spoke
    )


def _moment_out(session: Session, m: Moment, transcript: bool = False) -> MomentOut:
    out = MomentOut(
        id=m.id,
        recording_id=m.recording_id,
        start_t=m.start_t,
        end_t=m.end_t,
        status=m.status.value,
        title=m.title,
        summary=m.summary,
        labels=m.labels,
        score=m.score,
        labelled_by=m.labelled_by,
        edited=m.edited,
        people=[_person_out(session, mp.person_id, mp.spoke_seconds) for mp in m.people],
        storylines=[StorylineRef(id=s.id, title=s.title) for s in m.storylines],
        clip_url=f"/moments/{m.id}/clip",
    )
    if transcript:
        speech = session.scalars(
            select(Observation)
            .where(
                Observation.recording_id == m.recording_id,
                Observation.kind == "speech",
                Observation.t >= m.start_t,
                Observation.t <= m.end_t,
            )
            .order_by(Observation.t)
        )
        lines = []
        for o in speech:
            p = session.get(Person, o.person_id) if o.person_id else None
            lines.append(
                TranscriptLine(
                    t=o.t,
                    duration=o.duration,
                    speaker_id=o.person_id,
                    speaker=(p.display_name or p.code) if p else None,
                    text=o.text or "",
                )
            )
        out.transcript = lines
    return out


@router.get("/recordings/{recording_id}/moments", response_model=list[MomentOut])
def recording_moments(recording_id: uuid.UUID, session: SessionDep) -> list[MomentOut]:
    _recording(session, recording_id)
    moments = session.scalars(
        select(Moment).where(Moment.recording_id == recording_id).order_by(Moment.start_t)
    )
    return [_moment_out(session, m) for m in moments]


@router.get("/moments", response_model=list[MomentOut])
def list_moments(session: SessionDep, limit: int = 50) -> list[MomentOut]:
    moments = session.scalars(
        select(Moment).order_by(Moment.created_at.desc()).limit(min(limit, 500))
    )
    return [_moment_out(session, m) for m in moments]


def _moment(session: Session, moment_id: uuid.UUID) -> Moment:
    m = session.get(Moment, moment_id)
    if m is None:
        raise HTTPException(404, f"moment {moment_id} not found")
    return m


@router.get("/moments/{moment_id}", response_model=MomentOut)
def get_moment(moment_id: uuid.UUID, session: SessionDep) -> MomentOut:
    return _moment_out(session, _moment(session, moment_id), transcript=True)


@router.get("/moments/{moment_id}/clip")
def moment_clip(moment_id: uuid.UUID, session: SessionDep, settings: SettingsDep) -> FileResponse:
    m = _moment(session, moment_id)
    recording = session.get(Recording, m.recording_id)
    if not recording.media_dir:
        raise HTTPException(404, "this recording has no video")
    pad = settings.clip_pad_seconds
    try:
        # An open moment's clip keeps growing, so cut it afresh each time.
        path = cut_clip(
            recording.media_dir,
            f"moment-{m.id}",
            m.start_t - pad,
            m.end_t + pad,
            overwrite=m.status.value == "open",
        )
    except ClipError as e:
        raise HTTPException(e.status_code, str(e)) from None
    return FileResponse(path, media_type="video/mp4", filename=f"{m.title or 'moment'}.mp4"[:120])


def _storyline_out(session: Session, s: Storyline, moments: bool = False) -> StorylineOut:
    spoke: dict[uuid.UUID, float] = {}
    for m in s.moments:
        for mp in m.people:
            spoke[mp.person_id] = spoke.get(mp.person_id, 0) + mp.spoke_seconds
    return StorylineOut(
        id=s.id,
        title=s.title,
        summary=s.summary,
        status=s.status.value,
        updated_at=s.updated_at,
        people=[_person_out(session, pid, round(sec, 2)) for pid, sec in spoke.items()],
        moment_count=len(s.moments),
        moments=[_moment_out(session, m) for m in s.moments] if moments else None,
    )


@router.get("/storylines", response_model=list[StorylineOut])
def list_storylines(session: SessionDep) -> list[StorylineOut]:
    return [
        _storyline_out(session, s)
        for s in session.scalars(select(Storyline).order_by(Storyline.updated_at.desc()))
    ]


@router.get("/storylines/{storyline_id}", response_model=StorylineOut)
def get_storyline(storyline_id: uuid.UUID, session: SessionDep) -> StorylineOut:
    s = session.get(Storyline, storyline_id)
    if s is None:
        raise HTTPException(404, f"storyline {storyline_id} not found")
    return _storyline_out(session, s, moments=True)


@router.get("/people/{person_id}/moments", response_model=list[MomentOut])
def person_moments(person_id: uuid.UUID, session: SessionDep) -> list[MomentOut]:
    moments = session.scalars(
        select(Moment)
        .join(MomentPerson)
        .where(MomentPerson.person_id == person_id)
        .order_by(Moment.created_at.desc())
        .limit(200)
    )
    return [_moment_out(session, m) for m in moments]


# --- corrections -------------------------------------------------------------------


@router.patch("/moments/{moment_id}", response_model=MomentOut)
def update_moment(moment_id: uuid.UUID, body: MomentUpdate, session: SessionDep) -> MomentOut:
    m = _moment(session, moment_id)
    changes = body.model_dump(exclude_unset=True)
    for field in ("title", "summary", "score"):
        if field in changes and changes[field] is not None:
            setattr(m, field, changes[field])
    if body.labels is not None:
        m.labels = [x.strip().lower() for x in body.labels if x.strip()]
    previous = list(m.storylines)
    if body.storyline_id is not None:
        target = session.get(Storyline, body.storyline_id)
        if target is None:
            raise HTTPException(404, f"storyline {body.storyline_id} not found")
        m.storylines = [target]
    elif body.new_storyline_title:
        target = Storyline(title=body.new_storyline_title, summary=m.summary[:500])
        session.add(target)
        m.storylines = [target]
    m.edited = True
    session.flush()
    drop_empty_storylines(session, [s for s in previous if s not in m.storylines])
    m.search_text = search_text_for(session, m)
    session.commit()
    return _moment_out(session, m, transcript=True)


def _storyline(session: Session, storyline_id: uuid.UUID) -> Storyline:
    s = session.get(Storyline, storyline_id)
    if s is None:
        raise HTTPException(404, f"storyline {storyline_id} not found")
    return s


@router.patch("/storylines/{storyline_id}", response_model=StorylineOut)
def update_storyline(
    storyline_id: uuid.UUID, body: StorylineUpdate, session: SessionDep
) -> StorylineOut:
    s = _storyline(session, storyline_id)
    if body.title:
        s.title = body.title
    if body.summary is not None:
        s.summary = body.summary
    if body.status:
        s.status = StorylineStatus(body.status)
    session.commit()
    return _storyline_out(session, s, moments=True)


@router.post("/storylines/{storyline_id}/merge", response_model=StorylineOut)
def merge_storylines(
    storyline_id: uuid.UUID, body: StorylineMerge, session: SessionDep
) -> StorylineOut:
    """Move every moment of this storyline into another, then delete it."""
    if body.into_id == storyline_id:
        raise HTTPException(422, "cannot merge a storyline into itself")
    source = _storyline(session, storyline_id)
    target = _storyline(session, body.into_id)
    for m in list(source.moments):
        m.storylines = [target]
    if source.summary and source.summary not in target.summary:
        target.summary = f"{target.summary}\n\n{source.summary}".strip()
    if source.status == StorylineStatus.open:
        target.status = StorylineStatus.open
    session.flush()
    session.delete(source)
    session.commit()
    session.refresh(target)
    return _storyline_out(session, target, moments=True)
