"""Database models.

Identity is split in two so a person's ID is permanent while their biometric
data can be revoked or expire:

- ``Person``: permanent identity. Never deleted; a merged person keeps its row
  and points at the survivor via ``merged_into_id`` so old IDs keep resolving.
- ``RecognitionProfile``: consent + lifecycle for one person's biometric data.
- ``ReferenceSample``: an original face crop / voice clip (kept so embeddings
  can be regenerated when the model is upgraded).
- ``Embedding``: a face or voice vector tagged with the model that produced it.

Context is built on recordings:

- ``Observation``: something the edge agent saw or heard at a time in a
  recording (a sentence, who was identified).
- ``Moment``: a stretch of a recording worth knowing about (a conversation),
  with a title, summary, labels and a score.
- ``Storyline``: a thread that runs across moments, recordings and days.
"""

import enum
import uuid
from datetime import datetime

from pgvector.sqlalchemy import Vector
from sqlalchemy import (
    Boolean,
    DateTime,
    Enum,
    Float,
    ForeignKey,
    Identity,
    Index,
    Integer,
    String,
    Text,
    func,
    text,
)
from sqlalchemy.dialects.postgresql import JSONB
from sqlalchemy.orm import DeclarativeBase, Mapped, mapped_column, relationship


class Base(DeclarativeBase):
    pass


class BiometricKind(enum.StrEnum):
    face = "face"
    voice = "voice"


class ProfileStatus(enum.StrEnum):
    active = "active"
    revoked = "revoked"
    # Its biometric data moved to another profile during a person merge; the
    # row is kept as the consent/audit record.
    merged = "merged"


def _now_column() -> Mapped[datetime]:
    return mapped_column(DateTime(timezone=True), server_default=func.now())


class Person(Base):
    __tablename__ = "people"

    id: Mapped[uuid.UUID] = mapped_column(primary_key=True, default=uuid.uuid4)
    # Human-friendly sequential number, rendered as P-000042.
    number: Mapped[int] = mapped_column(Integer, Identity(), unique=True)
    display_name: Mapped[str | None] = mapped_column(String(200))
    notes: Mapped[str | None] = mapped_column(Text)
    merged_into_id: Mapped[uuid.UUID | None] = mapped_column(ForeignKey("people.id"), index=True)
    created_at: Mapped[datetime] = _now_column()
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), server_default=func.now(), onupdate=func.now()
    )

    profiles: Mapped[list["RecognitionProfile"]] = relationship(back_populates="person")

    @property
    def code(self) -> str:
        return f"P-{self.number:06d}"


class RecognitionProfile(Base):
    __tablename__ = "recognition_profiles"
    __table_args__ = (
        # At most one active profile per person.
        Index(
            "uq_recognition_profiles_one_active",
            "person_id",
            unique=True,
            postgresql_where=text("status = 'active'"),
        ),
    )

    id: Mapped[uuid.UUID] = mapped_column(primary_key=True, default=uuid.uuid4)
    person_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("people.id"), index=True)
    status: Mapped[ProfileStatus] = mapped_column(
        Enum(ProfileStatus, name="profile_status"), default=ProfileStatus.active
    )
    # Reference to the signed consent (e.g. release form ID). Required to enroll.
    consent_reference: Mapped[str] = mapped_column(String(500))
    consent_obtained_at: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    # After this time the profile no longer matches and must be renewed.
    expires_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    revoked_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    created_at: Mapped[datetime] = _now_column()

    person: Mapped[Person] = relationship(back_populates="profiles")
    samples: Mapped[list["ReferenceSample"]] = relationship(
        back_populates="profile", cascade="all, delete-orphan"
    )
    embeddings: Mapped[list["Embedding"]] = relationship(
        back_populates="profile", cascade="all, delete-orphan"
    )


class ReferenceSample(Base):
    __tablename__ = "reference_samples"

    id: Mapped[uuid.UUID] = mapped_column(primary_key=True, default=uuid.uuid4)
    profile_id: Mapped[uuid.UUID] = mapped_column(
        ForeignKey("recognition_profiles.id", ondelete="CASCADE"), index=True
    )
    kind: Mapped[BiometricKind] = mapped_column(Enum(BiometricKind, name="biometric_kind"))
    # Where the original crop / clip lives (object storage URI).
    storage_uri: Mapped[str] = mapped_column(String(1000))
    confirmed_by_human: Mapped[bool] = mapped_column(Boolean, default=False)
    created_at: Mapped[datetime] = _now_column()

    profile: Mapped[RecognitionProfile] = relationship(back_populates="samples")


class Embedding(Base):
    __tablename__ = "embeddings"
    __table_args__ = (Index("ix_embeddings_lookup", "kind", "model_version", "dim"),)

    id: Mapped[uuid.UUID] = mapped_column(primary_key=True, default=uuid.uuid4)
    profile_id: Mapped[uuid.UUID] = mapped_column(
        ForeignKey("recognition_profiles.id", ondelete="CASCADE"), index=True
    )
    sample_id: Mapped[uuid.UUID | None] = mapped_column(
        ForeignKey("reference_samples.id", ondelete="SET NULL")
    )
    kind: Mapped[BiometricKind] = mapped_column(Enum(BiometricKind, name="biometric_kind"))
    model_version: Mapped[str] = mapped_column(String(100))
    # Vector length; vectors are only ever compared within one (kind, model, dim).
    dim: Mapped[int] = mapped_column(Integer)
    # Untyped dimension so different models can coexist. Approximate-NN indexes
    # need a fixed dimension, so they are added per model later as partial
    # expression indexes once galleries are large enough to need them.
    vector: Mapped[list[float]] = mapped_column(Vector())
    confirmed_by_human: Mapped[bool] = mapped_column(Boolean, default=False)
    quality: Mapped[float | None] = mapped_column(Float)
    created_at: Mapped[datetime] = _now_column()

    profile: Mapped[RecognitionProfile] = relationship(back_populates="embeddings")


class Show(Base):
    __tablename__ = "shows"

    id: Mapped[uuid.UUID] = mapped_column(primary_key=True, default=uuid.uuid4)
    name: Mapped[str] = mapped_column(String(200), unique=True)
    created_at: Mapped[datetime] = _now_column()


class Recording(Base):
    __tablename__ = "recordings"

    id: Mapped[uuid.UUID] = mapped_column(primary_key=True, default=uuid.uuid4)
    show_id: Mapped[uuid.UUID | None] = mapped_column(ForeignKey("shows.id"), index=True)
    title: Mapped[str | None] = mapped_column(String(300))
    device: Mapped[str | None] = mapped_column(String(200))
    started_at: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    ended_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    # Where the edge agent writes this recording's video pieces (index.json +
    # segment-*.mp4); time 0 in observations is the start of these pieces.
    media_dir: Mapped[str | None] = mapped_column(String(1000))
    # Last time the edge agent was heard from (observations, command polls);
    # a recording is live if it hasn't ended and this is recent.
    last_seen_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    created_at: Mapped[datetime] = _now_column()


class Observation(Base):
    """Something seen or heard at time ``t`` (seconds into the recording)."""

    __tablename__ = "observations"
    __table_args__ = (Index("ix_observations_recording_t", "recording_id", "t"),)

    id: Mapped[uuid.UUID] = mapped_column(primary_key=True, default=uuid.uuid4)
    recording_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("recordings.id", ondelete="CASCADE"))
    t: Mapped[float] = mapped_column(Float)
    duration: Mapped[float] = mapped_column(Float, default=0)
    kind: Mapped[str] = mapped_column(String(40))  # "speech", "identity", ...
    person_id: Mapped[uuid.UUID | None] = mapped_column(ForeignKey("people.id"), index=True)
    text: Mapped[str | None] = mapped_column(Text)
    data: Mapped[dict] = mapped_column(JSONB, default=dict)
    created_at: Mapped[datetime] = _now_column()


class MomentStatus(enum.StrEnum):
    open = "open"  # still happening
    closed = "closed"


class Moment(Base):
    __tablename__ = "moments"
    __table_args__ = (
        Index("ix_moments_recording_start", "recording_id", "start_t"),
        Index(
            "ix_moments_search",
            func.to_tsvector(text("'english'"), text("search_text")),
            postgresql_using="gin",
        ),
    )

    id: Mapped[uuid.UUID] = mapped_column(primary_key=True, default=uuid.uuid4)
    recording_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("recordings.id", ondelete="CASCADE"))
    start_t: Mapped[float] = mapped_column(Float)
    end_t: Mapped[float] = mapped_column(Float)
    status: Mapped[MomentStatus] = mapped_column(
        Enum(MomentStatus, name="moment_status"), default=MomentStatus.open
    )
    title: Mapped[str] = mapped_column(String(300), default="")
    summary: Mapped[str] = mapped_column(Text, default="")
    labels: Mapped[list[str]] = mapped_column(JSONB, default=list)
    # 0 (nothing happened) .. 1 (must keep).
    score: Mapped[float] = mapped_column(Float, default=0)
    # Everything searchable about it (title, summary, labels, transcript,
    # people), rebuilt whenever it is labelled; full-text indexed.
    search_text: Mapped[str] = mapped_column(Text, default="", server_default="")
    # Changed by a person (or an agent on their behalf): labels are kept.
    edited: Mapped[bool] = mapped_column(Boolean, default=False, server_default="false")
    # Who labelled it ("rules" or a model name) and up to which time.
    labelled_by: Mapped[str | None] = mapped_column(String(100))
    labelled_until: Mapped[float | None] = mapped_column(Float)
    created_at: Mapped[datetime] = _now_column()
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), server_default=func.now(), onupdate=func.now()
    )

    people: Mapped[list["MomentPerson"]] = relationship(
        back_populates="moment", cascade="all, delete-orphan"
    )
    storylines: Mapped[list["Storyline"]] = relationship(
        secondary="moment_storylines", back_populates="moments"
    )


class MomentPerson(Base):
    __tablename__ = "moment_people"

    moment_id: Mapped[uuid.UUID] = mapped_column(
        ForeignKey("moments.id", ondelete="CASCADE"), primary_key=True
    )
    person_id: Mapped[uuid.UUID] = mapped_column(
        ForeignKey("people.id"), primary_key=True, index=True
    )
    # Seconds of speech credited to them in this moment.
    spoke_seconds: Mapped[float] = mapped_column(Float, default=0)

    moment: Mapped[Moment] = relationship(back_populates="people")


class StorylineStatus(enum.StrEnum):
    open = "open"
    resolved = "resolved"


class Storyline(Base):
    __tablename__ = "storylines"

    id: Mapped[uuid.UUID] = mapped_column(primary_key=True, default=uuid.uuid4)
    title: Mapped[str] = mapped_column(String(300))
    summary: Mapped[str] = mapped_column(Text, default="")
    status: Mapped[StorylineStatus] = mapped_column(
        Enum(StorylineStatus, name="storyline_status"), default=StorylineStatus.open
    )
    created_at: Mapped[datetime] = _now_column()
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), server_default=func.now(), onupdate=func.now()
    )

    moments: Mapped[list[Moment]] = relationship(
        secondary="moment_storylines", back_populates="storylines", order_by="Moment.created_at"
    )


class MomentStoryline(Base):
    __tablename__ = "moment_storylines"

    moment_id: Mapped[uuid.UUID] = mapped_column(
        ForeignKey("moments.id", ondelete="CASCADE"), primary_key=True
    )
    storyline_id: Mapped[uuid.UUID] = mapped_column(
        ForeignKey("storylines.id", ondelete="CASCADE"), primary_key=True, index=True
    )


class CameraCommand(Base):
    """A directive for a live recording's camera (follow, wide, ...), picked
    up by its edge agent."""

    __tablename__ = "camera_commands"

    id: Mapped[int] = mapped_column(Integer, Identity(), primary_key=True)
    recording_id: Mapped[uuid.UUID] = mapped_column(
        ForeignKey("recordings.id", ondelete="CASCADE"), index=True
    )
    command: Mapped[str] = mapped_column(String(200))
    created_at: Mapped[datetime] = _now_column()
    delivered_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
