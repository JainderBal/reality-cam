"""Global person registry: resolution, merging, enrollment and matching."""

import uuid
from dataclasses import dataclass, field
from datetime import UTC, datetime
from typing import Literal

from sqlalchemy import delete, func, or_, select, update
from sqlalchemy.orm import Session

from app.config import Settings
from app.models import (
    BiometricKind,
    Embedding,
    Person,
    ProfileStatus,
    RecognitionProfile,
    ReferenceSample,
)

MAX_MERGE_DEPTH = 32


class IdentityError(Exception):
    """Base class for registry errors; carries an HTTP-ish status hint."""

    status_code = 400


class NotFound(IdentityError):
    status_code = 404


class Conflict(IdentityError):
    status_code = 409


class Invalid(IdentityError):
    status_code = 422


def utcnow() -> datetime:
    return datetime.now(UTC)


# --- people ------------------------------------------------------------------


def resolve_person(session: Session, person_id: uuid.UUID) -> Person:
    """Return the surviving person for an ID, following merge redirects."""
    person = session.get(Person, person_id)
    if person is None:
        raise NotFound(f"person {person_id} not found")
    for _ in range(MAX_MERGE_DEPTH):
        if person.merged_into_id is None:
            return person
        person = session.get(Person, person.merged_into_id)
        assert person is not None, "merged_into_id must reference an existing person"
    raise IdentityError(f"merge chain for {person_id} is too deep or cyclic")


def merge_people(session: Session, source_id: uuid.UUID, target_id: uuid.UUID) -> Person:
    """Merge ``source`` into ``target``. The source ID keeps resolving to target.

    Biometric data from the source's active profile moves onto the target's
    active profile (or the profile itself moves if the target has none), so
    future matches return the target. No consent record is ever deleted.
    """
    source = resolve_person(session, source_id)
    target = resolve_person(session, target_id)
    if source.id == target.id:
        raise Invalid("cannot merge a person into themselves")

    source_active = _active_profile(session, source.id)
    target_active = _active_profile(session, target.id)
    if source_active is not None and target_active is not None:
        session.execute(
            update(Embedding)
            .where(Embedding.profile_id == source_active.id)
            .values(profile_id=target_active.id)
        )
        session.execute(
            update(ReferenceSample)
            .where(ReferenceSample.profile_id == source_active.id)
            .values(profile_id=target_active.id)
        )
        # Keep the emptied profile as the record of the consent its data was
        # collected under.
        source_active.status = ProfileStatus.merged
        session.flush()
    # Remaining (revoked, or the only active) profiles follow the person.
    session.execute(
        update(RecognitionProfile)
        .where(RecognitionProfile.person_id == source.id)
        .values(person_id=target.id)
    )
    # Flatten: anything that pointed at the source now points at the target.
    session.execute(
        update(Person).where(Person.merged_into_id == source.id).values(merged_into_id=target.id)
    )
    source.merged_into_id = target.id
    session.flush()
    return target


# --- biometric profiles --------------------------------------------------------


def _active_profile(session: Session, person_id: uuid.UUID) -> RecognitionProfile | None:
    return session.scalars(
        select(RecognitionProfile).where(
            RecognitionProfile.person_id == person_id,
            RecognitionProfile.status == ProfileStatus.active,
        )
    ).one_or_none()


def _is_expired(profile: RecognitionProfile, now: datetime) -> bool:
    return profile.expires_at is not None and profile.expires_at <= now


def enroll(
    session: Session,
    person_id: uuid.UUID,
    consent_reference: str,
    consent_obtained_at: datetime,
    expires_at: datetime | None,
) -> RecognitionProfile:
    """Create the active recognition profile for a person (requires consent)."""
    person = resolve_person(session, person_id)
    if not consent_reference.strip():
        raise Invalid("consent_reference is required to enroll biometrics")
    if expires_at is not None and expires_at <= consent_obtained_at:
        raise Invalid("expires_at must be after consent_obtained_at")
    if _active_profile(session, person.id) is not None:
        raise Conflict(f"{person.code} already has an active recognition profile")
    profile = RecognitionProfile(
        person_id=person.id,
        status=ProfileStatus.active,
        consent_reference=consent_reference.strip(),
        consent_obtained_at=consent_obtained_at,
        expires_at=expires_at,
    )
    session.add(profile)
    session.flush()
    return profile


def revoke_biometrics(session: Session, person_id: uuid.UUID) -> int:
    """Delete all biometric data for a person and revoke their profile.

    The person and everything labelled with their ID are kept. Returns the
    number of embeddings deleted.
    """
    person = resolve_person(session, person_id)
    profile_ids = select(RecognitionProfile.id).where(RecognitionProfile.person_id == person.id)
    deleted = session.execute(
        delete(Embedding).where(Embedding.profile_id.in_(profile_ids))
    ).rowcount
    session.execute(delete(ReferenceSample).where(ReferenceSample.profile_id.in_(profile_ids)))
    session.execute(
        update(RecognitionProfile)
        .where(
            RecognitionProfile.person_id == person.id,
            RecognitionProfile.status == ProfileStatus.active,
        )
        .values(status=ProfileStatus.revoked, revoked_at=utcnow())
    )
    session.flush()
    return deleted


def _check_vector(vector: list[float]) -> None:
    if not vector:
        raise Invalid("vector must not be empty")
    if all(v == 0 for v in vector):
        raise Invalid("vector must not be all zeros (cosine distance is undefined)")


def _expected_dim(session: Session, kind: BiometricKind, model_version: str) -> int | None:
    return session.scalars(
        select(Embedding.dim)
        .where(Embedding.kind == kind, Embedding.model_version == model_version)
        .limit(1)
    ).first()


def add_embedding(
    session: Session,
    person_id: uuid.UUID,
    kind: BiometricKind,
    model_version: str,
    vector: list[float],
    *,
    storage_uri: str | None = None,
    confirmed_by_human: bool = False,
    quality: float | None = None,
) -> Embedding:
    """Add a face/voice sample to a person's active, unexpired profile."""
    person = resolve_person(session, person_id)
    profile = _active_profile(session, person.id)
    if profile is None:
        raise Conflict(f"{person.code} has no active recognition profile; enroll first")
    if _is_expired(profile, utcnow()):
        raise Conflict(f"{person.code}'s recognition profile has expired; renew consent")
    _check_vector(vector)
    expected = _expected_dim(session, kind, model_version)
    if expected is not None and expected != len(vector):
        raise Invalid(
            f"{kind.value} model {model_version!r} uses {expected}-dim vectors, got {len(vector)}"
        )

    sample = None
    if storage_uri:
        sample = ReferenceSample(
            profile_id=profile.id,
            kind=kind,
            storage_uri=storage_uri,
            confirmed_by_human=confirmed_by_human,
        )
        session.add(sample)
        session.flush()
    embedding = Embedding(
        profile_id=profile.id,
        sample_id=sample.id if sample else None,
        kind=kind,
        model_version=model_version,
        dim=len(vector),
        vector=vector,
        confirmed_by_human=confirmed_by_human,
        quality=quality,
    )
    session.add(embedding)
    session.flush()
    return embedding


# --- matching ------------------------------------------------------------------


MatchStatus = Literal["known", "uncertain", "unknown"]


@dataclass
class Candidate:
    person: Person
    distance: float


@dataclass
class MatchResult:
    status: MatchStatus
    person: Person | None
    distance: float | None
    candidates: list[Candidate] = field(default_factory=list)


def identify(
    session: Session,
    kind: BiometricKind,
    model_version: str,
    vector: list[float],
    settings: Settings,
) -> MatchResult:
    """Match a vector against every person's gallery.

    - ``known``: best person is close enough and clearly ahead of the runner-up.
    - ``uncertain``: plausible match that a human should confirm.
    - ``unknown``: no plausible match.
    """
    _check_vector(vector)
    now = utcnow()
    distance = func.min(Embedding.vector.cosine_distance(vector)).label("distance")
    rows = session.execute(
        select(RecognitionProfile.person_id, distance)
        .join(Embedding, Embedding.profile_id == RecognitionProfile.id)
        .where(
            RecognitionProfile.status == ProfileStatus.active,
            or_(RecognitionProfile.expires_at.is_(None), RecognitionProfile.expires_at > now),
            Embedding.kind == kind,
            Embedding.model_version == model_version,
            Embedding.dim == len(vector),
        )
        .group_by(RecognitionProfile.person_id)
        .order_by(distance)
        .limit(settings.match_candidates)
    ).all()

    candidates = [Candidate(session.get(Person, pid), float(d)) for pid, d in rows]
    if not candidates or candidates[0].distance > settings.match_uncertain_distance:
        return MatchResult(
            "unknown", None, candidates[0].distance if candidates else None, candidates
        )

    best = candidates[0]
    runner_up = candidates[1].distance if len(candidates) > 1 else None
    clear_margin = runner_up is None or runner_up - best.distance >= settings.match_min_margin
    status: MatchStatus = (
        "known" if best.distance <= settings.match_known_distance and clear_margin else "uncertain"
    )
    return MatchResult(status, best.person, best.distance, candidates)
