import uuid
from datetime import datetime
from typing import Literal

from pydantic import AwareDatetime, BaseModel, ConfigDict, Field

from app.models import BiometricKind, ProfileStatus


class PersonCreate(BaseModel):
    display_name: str | None = Field(default=None, max_length=200)
    notes: str | None = None


class PersonUpdate(BaseModel):
    display_name: str | None = Field(default=None, max_length=200)
    notes: str | None = None


class PersonOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: uuid.UUID
    code: str
    display_name: str | None
    notes: str | None
    created_at: datetime
    # Set when the requested ID was merged into this person.
    redirected_from: uuid.UUID | None = None


class MergeRequest(BaseModel):
    into_id: uuid.UUID


class EnrollRequest(BaseModel):
    consent_reference: str = Field(min_length=1, max_length=500)
    consent_obtained_at: AwareDatetime
    expires_at: AwareDatetime | None = None


class ProfileOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: uuid.UUID
    person_id: uuid.UUID
    status: ProfileStatus
    consent_reference: str
    consent_obtained_at: datetime
    expires_at: datetime | None
    revoked_at: datetime | None


class EmbeddingCreate(BaseModel):
    kind: BiometricKind
    model_version: str = Field(min_length=1, max_length=100)
    vector: list[float] = Field(min_length=1, max_length=4096)
    storage_uri: str | None = Field(default=None, max_length=1000)
    confirmed_by_human: bool = False
    quality: float | None = None


class EmbeddingOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: uuid.UUID
    profile_id: uuid.UUID
    kind: BiometricKind
    model_version: str
    dim: int


class RevokeOut(BaseModel):
    embeddings_deleted: int


class IdentifyRequest(BaseModel):
    kind: BiometricKind
    model_version: str = Field(min_length=1, max_length=100)
    vector: list[float] = Field(min_length=1, max_length=4096)


class CandidateOut(BaseModel):
    person_id: uuid.UUID
    code: str
    display_name: str | None
    distance: float


class IdentifyOut(BaseModel):
    status: Literal["known", "uncertain", "unknown"]
    person_id: uuid.UUID | None
    code: str | None
    display_name: str | None
    distance: float | None
    candidates: list[CandidateOut]


class ShowCreate(BaseModel):
    name: str = Field(min_length=1, max_length=200)


class ShowOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: uuid.UUID
    name: str
    created_at: datetime


class RecordingCreate(BaseModel):
    show_id: uuid.UUID | None = None
    title: str | None = Field(default=None, max_length=300)
    device: str | None = Field(default=None, max_length=200)
    started_at: AwareDatetime


class RecordingEnd(BaseModel):
    ended_at: AwareDatetime


class RecordingOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: uuid.UUID
    show_id: uuid.UUID | None
    title: str | None
    device: str | None
    started_at: datetime
    ended_at: datetime | None


class SightingIn(BaseModel):
    kind: BiometricKind = BiometricKind.face
    model_version: str = Field(min_length=1, max_length=100)
    vector: list[float] = Field(min_length=1, max_length=4096)
    # Small JPEG of the face, base64-encoded (kept so a human can name them).
    face_jpeg_base64: str | None = Field(default=None, max_length=2_000_000)


class SightingOut(BaseModel):
    status: Literal["known", "uncertain", "new"]
    person_id: uuid.UUID
    code: str
    display_name: str | None
    distance: float | None
    learned: bool


class FaceOut(BaseModel):
    sample_id: uuid.UUID
    url: str
