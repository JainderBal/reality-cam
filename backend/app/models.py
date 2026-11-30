"""Database models.

Identity is split in two so a person's ID is permanent while their biometric
data can be revoked or expire:

- ``Person``: permanent identity. Never deleted; a merged person keeps its row
  and points at the survivor via ``merged_into_id`` so old IDs keep resolving.
- ``RecognitionProfile``: consent + lifecycle for one person's biometric data.
- ``ReferenceSample``: an original face crop / voice clip (kept so embeddings
  can be regenerated when the model is upgraded).
- ``Embedding``: a face or voice vector tagged with the model that produced it.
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
    created_at: Mapped[datetime] = _now_column()
