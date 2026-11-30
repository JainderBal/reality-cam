import uuid
from typing import Annotated

from fastapi import APIRouter, Depends, Query
from sqlalchemy import select
from sqlalchemy.orm import Session

from app import identity
from app.config import Settings, get_settings
from app.db import get_session
from app.models import Person
from app.schemas import (
    CandidateOut,
    EmbeddingCreate,
    EmbeddingOut,
    EnrollRequest,
    IdentifyOut,
    IdentifyRequest,
    MergeRequest,
    PersonCreate,
    PersonOut,
    PersonUpdate,
    ProfileOut,
    RevokeOut,
)

router = APIRouter(tags=["people"])

SessionDep = Annotated[Session, Depends(get_session)]
SettingsDep = Annotated[Settings, Depends(get_settings)]


def _person_out(person: Person, requested_id: uuid.UUID | None = None) -> PersonOut:
    out = PersonOut.model_validate(person)
    if requested_id is not None and requested_id != person.id:
        out.redirected_from = requested_id
    return out


@router.post("/people", response_model=PersonOut, status_code=201)
def create_person(body: PersonCreate, session: SessionDep) -> PersonOut:
    person = Person(display_name=body.display_name, notes=body.notes)
    session.add(person)
    session.commit()
    return _person_out(person)


@router.get("/people", response_model=list[PersonOut])
def list_people(
    session: SessionDep,
    limit: Annotated[int, Query(ge=1, le=500)] = 100,
    offset: Annotated[int, Query(ge=0)] = 0,
) -> list[PersonOut]:
    people = session.scalars(
        select(Person)
        .where(Person.merged_into_id.is_(None))
        .order_by(Person.number)
        .limit(limit)
        .offset(offset)
    ).all()
    return [_person_out(p) for p in people]


@router.get("/people/{person_id}", response_model=PersonOut)
def get_person(person_id: uuid.UUID, session: SessionDep) -> PersonOut:
    return _person_out(identity.resolve_person(session, person_id), person_id)


@router.patch("/people/{person_id}", response_model=PersonOut)
def update_person(person_id: uuid.UUID, body: PersonUpdate, session: SessionDep) -> PersonOut:
    person = identity.resolve_person(session, person_id)
    for field, value in body.model_dump(exclude_unset=True).items():
        setattr(person, field, value)
    session.commit()
    return _person_out(person, person_id)


@router.post("/people/{person_id}/merge", response_model=PersonOut)
def merge_person(person_id: uuid.UUID, body: MergeRequest, session: SessionDep) -> PersonOut:
    target = identity.merge_people(session, person_id, body.into_id)
    session.commit()
    return _person_out(target, person_id)


@router.post("/people/{person_id}/profile", response_model=ProfileOut, status_code=201)
def enroll_person(person_id: uuid.UUID, body: EnrollRequest, session: SessionDep) -> ProfileOut:
    profile = identity.enroll(
        session, person_id, body.consent_reference, body.consent_obtained_at, body.expires_at
    )
    session.commit()
    return ProfileOut.model_validate(profile)


@router.post("/people/{person_id}/embeddings", response_model=EmbeddingOut, status_code=201)
def add_embedding(person_id: uuid.UUID, body: EmbeddingCreate, session: SessionDep) -> EmbeddingOut:
    embedding = identity.add_embedding(
        session,
        person_id,
        body.kind,
        body.model_version,
        body.vector,
        storage_uri=body.storage_uri,
        confirmed_by_human=body.confirmed_by_human,
        quality=body.quality,
    )
    session.commit()
    return EmbeddingOut.model_validate(embedding)


@router.post("/people/{person_id}/revoke-biometrics", response_model=RevokeOut)
def revoke_biometrics(person_id: uuid.UUID, session: SessionDep) -> RevokeOut:
    deleted = identity.revoke_biometrics(session, person_id)
    session.commit()
    return RevokeOut(embeddings_deleted=deleted)


@router.post("/identify", response_model=IdentifyOut)
def identify(body: IdentifyRequest, session: SessionDep, settings: SettingsDep) -> IdentifyOut:
    result = identity.identify(session, body.kind, body.model_version, body.vector, settings)
    return IdentifyOut(
        status=result.status,
        person_id=result.person.id if result.person else None,
        code=result.person.code if result.person else None,
        display_name=result.person.display_name if result.person else None,
        distance=result.distance,
        candidates=[
            CandidateOut(
                person_id=c.person.id,
                code=c.person.code,
                display_name=c.person.display_name,
                distance=c.distance,
            )
            for c in result.candidates
        ],
    )
