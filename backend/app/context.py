"""The context engine: turns what the edge agent saw and heard into moments
and storylines.

A *moment* is a conversation: sentences no more than ``moment_gap_seconds``
apart. It stays open while people keep talking and closes after that much
quiet (or when the recording ends). While open it is re-labelled every
``relabel_seconds`` of new speech, so labels are live within ~20-40 s; when
it closes it is labelled a final time.

Labelling is done by a ``Labeller``: a model (see ``app.claude``) when one is
configured, otherwise simple rules. The labeller sees the moment's
transcript, who was there, the recording's recent moments (working memory),
earlier moments with the same people, and the open storylines, and decides
which storyline the moment belongs to: continue one, or start a new one.
That is how context carries across clips, recordings and days.
"""

import uuid
from collections.abc import Callable
from dataclasses import dataclass, field
from typing import Protocol

from sqlalchemy import func, select, text
from sqlalchemy.orm import Session

from app.config import Settings
from app.models import (
    Moment,
    MomentPerson,
    MomentStatus,
    Observation,
    Person,
    Storyline,
    StorylineStatus,
)

# --- what a labeller sees and returns -----------------------------------------


@dataclass
class Line:
    t: float
    speaker: str | None  # name or code; None if unknown
    text: str


@dataclass
class PastMoment:
    title: str
    summary: str
    storyline_id: uuid.UUID | None


@dataclass
class StorylineBrief:
    id: uuid.UUID
    title: str
    summary: str
    people: list[str]


@dataclass
class MomentContext:
    lines: list[Line]
    people: list[str]  # names or codes of everyone present
    still_open: bool
    recent: list[PastMoment] = field(default_factory=list)  # this recording, newest last
    related: list[PastMoment] = field(default_factory=list)  # earlier, same people
    storylines: list[StorylineBrief] = field(default_factory=list)


@dataclass
class StorylineChoice:
    """Continue ``existing_id``, or start a new storyline called ``new_title``."""

    existing_id: uuid.UUID | None = None
    new_title: str | None = None
    rename: str | None = None  # a better title for the existing storyline
    summary: str | None = None  # the storyline's updated summary
    resolved: bool = False


@dataclass
class Labels:
    title: str
    summary: str
    labels: list[str]
    score: float
    storyline: StorylineChoice | None = None
    # Set when a different labeller stepped in (e.g. rules after a failed call).
    labelled_by: str | None = None


class Labeller(Protocol):
    name: str

    def label(self, context: MomentContext) -> Labels: ...


# --- rules (no model needed) ---------------------------------------------------


class RuleLabeller:
    """Simple, offline labels: the first words as a title, the transcript as
    the summary, a score from how much was said, and one storyline per group
    of people."""

    name = "rules"

    def label(self, context: MomentContext) -> Labels:
        words = " ".join(line.text for line in context.lines).split()
        title = " ".join(words[:8]) + ("…" if len(words) > 8 else "") if words else "Quiet moment"
        summary = " ".join(f"{line.speaker or 'Someone'}: {line.text}" for line in context.lines)
        speakers = {line.speaker for line in context.lines if line.speaker}
        labels = ["conversation" if len(speakers) > 1 else "talking"]
        score = min(1.0, len(words) / 100) * (1.2 if len(context.people) > 1 else 1.0)

        # Continue the open storyline that has these people, else start one.
        choice = None
        present = set(context.people)
        for storyline in context.storylines:
            if present and present & set(storyline.people):
                choice = StorylineChoice(existing_id=storyline.id)
                break
        else:
            names = sorted(present) or ["Unknown people"]
            choice = StorylineChoice(new_title=" & ".join(names))
        return Labels(
            title=title,
            summary=summary[:1000],
            labels=labels,
            score=round(min(score, 1.0), 2),
            storyline=choice,
        )


# --- the engine ------------------------------------------------------------------


def _name(person: Person | None) -> str | None:
    if person is None:
        return None
    return person.display_name or person.code


def _surviving(session: Session, person_id: uuid.UUID | None) -> Person | None:
    person = session.get(Person, person_id) if person_id else None
    for _ in range(10):
        if person is None or person.merged_into_id is None:
            return person
        person = session.get(Person, person.merged_into_id)
    return person


@dataclass
class ProcessResult:
    opened: int = 0
    closed: list[uuid.UUID] = field(default_factory=list)
    labelled: int = 0


def process_recording(
    session: Session,
    recording_id: uuid.UUID,
    labeller: Labeller,
    settings: Settings,
    final: bool = False,
    on_closed: Callable[[Moment], None] | None = None,
) -> ProcessResult:
    """Bring a recording's moments up to date with its observations.

    Safe to call often and from several workers: a per-recording database
    lock lets one run at a time; a run that finds another busy skips (the
    next one catches up), except ``final``, which waits and then closes the
    open moment (the recording ended). Commits.
    """
    result = ProcessResult()
    lock_args = {"id": str(recording_id)}
    if final:
        session.execute(text("SELECT pg_advisory_xact_lock(hashtext(:id))"), lock_args)
    elif not session.scalar(text("SELECT pg_try_advisory_xact_lock(hashtext(:id))"), lock_args):
        # Another run is busy (e.g. waiting on Claude); it, or the next
        # observation, picks up these changes.
        session.rollback()
        return result
    gap = settings.moment_gap_seconds

    open_moment = session.scalars(
        select(Moment).where(
            Moment.recording_id == recording_id, Moment.status == MomentStatus.open
        )
    ).first()
    last_closed_end = session.scalar(
        select(func.max(Moment.end_t)).where(
            Moment.recording_id == recording_id, Moment.status == MomentStatus.closed
        )
    )
    # Speech not yet in a closed moment.
    since = (
        open_moment.start_t
        if open_moment
        else (last_closed_end if last_closed_end is not None else None)
    )
    stmt = select(Observation).where(
        Observation.recording_id == recording_id, Observation.kind == "speech"
    )
    if since is not None:
        stmt = (
            stmt.where(Observation.t >= since) if open_moment else stmt.where(Observation.t > since)
        )
    speech = list(session.scalars(stmt.order_by(Observation.t)))
    latest_t = session.scalar(
        select(func.max(Observation.t + Observation.duration)).where(
            Observation.recording_id == recording_id
        )
    )

    touched: list[Moment] = []
    current = open_moment
    for obs in speech:
        end = obs.t + obs.duration
        if current is not None and obs.t - current.end_t > gap:
            _close(current, result)
            touched.append(current)
            current = None
        if current is None:
            current = Moment(
                recording_id=recording_id,
                start_t=obs.t,
                end_t=end,
                status=MomentStatus.open,
                title="",
                summary="",
                labels=[],
                score=0,
            )
            session.add(current)
            result.opened += 1
        elif end > current.end_t:
            current.end_t = end
    if current is not None:
        touched.append(current)
        if final or (latest_t is not None and latest_t - current.end_t > gap):
            _close(current, result)
    session.flush()

    for moment in dict.fromkeys(touched):  # unique, in order
        _update_people(session, moment)  # cheap: always current
        closed_now = moment.id in result.closed
        stale = (
            moment.labelled_until is None
            or moment.end_t - moment.labelled_until >= settings.relabel_seconds
        )
        if (closed_now or stale) and not moment.edited:  # keep a person's corrections
            _label(session, moment, labeller)
            result.labelled += 1
    session.commit()
    if on_closed:
        for moment_id in result.closed:
            moment = session.get(Moment, moment_id)
            if moment is not None:
                on_closed(moment)
    return result


def _close(moment: Moment, result: ProcessResult) -> None:
    moment.status = MomentStatus.closed
    if moment.id is None:
        moment.id = uuid.uuid4()
    result.closed.append(moment.id)


def _observations_in(session: Session, moment: Moment) -> list[Observation]:
    return list(
        session.scalars(
            select(Observation)
            .where(
                Observation.recording_id == moment.recording_id,
                Observation.t >= moment.start_t,
                Observation.t <= moment.end_t,
            )
            .order_by(Observation.t)
        )
    )


def _update_people(session: Session, moment: Moment) -> None:
    """Who was in the moment: speakers (with how long they spoke) and anyone
    seen on camera during it."""
    spoke: dict[uuid.UUID, float] = {}
    for obs in _observations_in(session, moment):
        ids: list[uuid.UUID | None] = [obs.person_id]
        if obs.kind == "presence":
            ids = [uuid.UUID(p) for p in obs.data.get("people", [])]
        for pid in ids:
            person = _surviving(session, pid)
            if person is None:
                continue
            spoke.setdefault(person.id, 0.0)
            if obs.kind == "speech":
                spoke[person.id] += obs.duration
    moment.people = [
        MomentPerson(person_id=pid, spoke_seconds=round(s, 2)) for pid, s in spoke.items()
    ]
    session.flush()


def _context(session: Session, moment: Moment) -> MomentContext:
    lines = []
    for obs in _observations_in(session, moment):
        if obs.kind == "speech" and obs.text:
            lines.append(
                Line(t=obs.t, speaker=_name(_surviving(session, obs.person_id)), text=obs.text)
            )
    person_ids = [mp.person_id for mp in moment.people]
    people = [n for n in (_name(session.get(Person, pid)) for pid in person_ids) if n]

    def past(m: Moment) -> PastMoment:
        return PastMoment(
            title=m.title,
            summary=m.summary,
            storyline_id=m.storylines[0].id if m.storylines else None,
        )

    recent = session.scalars(
        select(Moment)
        .where(
            Moment.recording_id == moment.recording_id,
            Moment.id != moment.id,
            Moment.start_t < moment.start_t,
            Moment.labelled_by.is_not(None),
        )
        .order_by(Moment.start_t.desc())
        .limit(5)
    ).all()
    related = []
    if person_ids:
        related = (
            session.scalars(
                select(Moment)
                .join(MomentPerson)
                .where(
                    MomentPerson.person_id.in_(person_ids),
                    Moment.recording_id != moment.recording_id,
                    Moment.labelled_by.is_not(None),
                )
                .order_by(Moment.created_at.desc())
                .limit(5)
            )
            .unique()
            .all()
        )

    # Open storylines: those with these people first, then the most recent.
    storylines = session.scalars(
        select(Storyline)
        .where(Storyline.status == StorylineStatus.open)
        .order_by(Storyline.updated_at.desc())
    ).all()

    def people_of(s: Storyline) -> list[str]:
        ids = {mp.person_id for m in s.moments for mp in m.people}
        return sorted(n for n in (_name(session.get(Person, i)) for i in ids) if n)

    briefs = [
        StorylineBrief(id=s.id, title=s.title, summary=s.summary, people=people_of(s))
        for s in storylines
    ]
    briefs.sort(key=lambda b: not (set(b.people) & set(people)))  # stable: with these people first
    return MomentContext(
        lines=lines,
        people=people,
        still_open=moment.status == MomentStatus.open,
        recent=[past(m) for m in reversed(recent)],
        related=[past(m) for m in related],
        storylines=briefs[:10],
    )


def _search_text(moment: Moment, context: MomentContext) -> str:
    """Everything a search should find this moment by."""
    parts = [moment.title, moment.summary, " ".join(moment.labels), " ".join(context.people)]
    parts += [f"{line.speaker or ''} {line.text}" for line in context.lines]
    return "\n".join(p for p in parts if p)


def drop_empty_storylines(session: Session, storylines: list[Storyline]) -> None:
    """Delete storylines that no longer have any moments (e.g. a moment was
    re-labelled into a different storyline than it first started)."""
    for s in storylines:
        session.refresh(s, ["moments"])
        if not s.moments:
            session.delete(s)
    session.flush()


def search_text_for(session: Session, moment: Moment) -> str:
    """Rebuild a moment's search text (after a correction)."""
    return _search_text(moment, _context(session, moment))


def _label(session: Session, moment: Moment, labeller: Labeller) -> None:
    context = _context(session, moment)
    labels = labeller.label(context)
    moment.title = labels.title[:300]
    moment.summary = labels.summary
    moment.labels = list(labels.labels)
    moment.score = max(0.0, min(1.0, labels.score))
    moment.labelled_by = labels.labelled_by or labeller.name
    moment.labelled_until = moment.end_t
    moment.search_text = _search_text(moment, context)

    choice = labels.storyline
    if choice is None:
        return
    storyline = None
    if choice.existing_id is not None:
        storyline = session.get(Storyline, choice.existing_id)
        if storyline is not None and choice.rename:
            storyline.title = choice.rename[:300]
    if storyline is None and choice.new_title:
        # Re-labelling an open moment shouldn't create a second new storyline.
        current = moment.storylines[0] if moment.storylines else None
        if current is not None and len(current.moments) == 1:
            storyline = current
            storyline.title = choice.new_title[:300]
        else:
            storyline = Storyline(title=choice.new_title[:300], summary="")
            session.add(storyline)
    if storyline is None:
        return
    if choice.summary:
        storyline.summary = choice.summary
    elif not storyline.summary:
        storyline.summary = moment.summary[:500]
    storyline.status = StorylineStatus.resolved if choice.resolved else StorylineStatus.open
    storyline.updated_at = func.now()
    previous = [s for s in moment.storylines if s is not storyline]
    moment.storylines = [storyline]
    session.flush()
    drop_empty_storylines(session, previous)
