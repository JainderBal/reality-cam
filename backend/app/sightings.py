"""Sightings: the camera saw a face. Recognise it, or start a new unnamed person.

Nobody is registered up front. A face that matches nobody becomes a new
person with no name ("Unknown"), with its face picture kept so a human can
name them later on the review page (or merge two people who turn out to be
the same). Known faces are recognised under the same ID every time; new
angles of them are learned, up to a limit.

Auto-created people get a placeholder consent reference. That is fine for a
demo; a real production needs real consent before biometric matching.
"""

import uuid
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path
from typing import Literal

from sqlalchemy import func, select
from sqlalchemy.orm import Session

from app import identity
from app.config import Settings
from app.models import BiometricKind, Embedding, Person, RecognitionProfile

AUTO_CONSENT = "auto-enrolled from camera sighting; consent pending review"

SightingStatus = Literal["known", "uncertain", "new"]


@dataclass
class SightingResult:
    status: SightingStatus
    person: Person
    distance: float | None
    learned: bool


def save_face(settings: Settings, person_id: uuid.UUID, jpeg: bytes) -> str:
    """Store a face picture; returns its path relative to the media dir."""
    relative = Path("faces") / str(person_id) / f"{uuid.uuid4()}.jpg"
    path = Path(settings.media_dir) / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(jpeg)
    return str(relative)


def _sample_count(
    session: Session, person_id: uuid.UUID, kind: BiometricKind, model_version: str
) -> int:
    return (
        session.scalar(
            select(func.count(Embedding.id))
            .join(RecognitionProfile, Embedding.profile_id == RecognitionProfile.id)
            .where(
                RecognitionProfile.person_id == person_id,
                Embedding.kind == kind,
                Embedding.model_version == model_version,
            )
        )
        or 0
    )


def record_sighting(
    session: Session,
    kind: BiometricKind,
    model_version: str,
    vector: list[float],
    face_jpeg: bytes | None,
    settings: Settings,
) -> SightingResult:
    match = identity.identify(session, kind, model_version, vector, settings)

    if match.status == "unknown" or match.person is None:
        person = Person()
        session.add(person)
        session.flush()
        identity.enroll(session, person.id, AUTO_CONSENT, datetime.now(UTC), None)
        uri = save_face(settings, person.id, face_jpeg) if face_jpeg else None
        identity.add_embedding(session, person.id, kind, model_version, vector, storage_uri=uri)
        return SightingResult("new", person, match.distance, learned=True)

    person = match.person
    learned = False
    if (
        match.status == "known"
        and match.distance is not None
        and match.distance >= settings.learn_min_distance
        and _sample_count(session, person.id, kind, model_version) < settings.max_samples_per_person
    ):
        uri = save_face(settings, person.id, face_jpeg) if face_jpeg else None
        identity.add_embedding(session, person.id, kind, model_version, vector, storage_uri=uri)
        learned = True
    return SightingResult(match.status, person, match.distance, learned)
