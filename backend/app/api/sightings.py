import base64
import binascii
import uuid
from pathlib import Path
from typing import Annotated

from fastapi import APIRouter, Depends, HTTPException
from fastapi.responses import FileResponse, HTMLResponse
from sqlalchemy import select
from sqlalchemy.orm import Session

from app import identity
from app.config import Settings, get_settings
from app.db import get_session
from app.models import RecognitionProfile, ReferenceSample
from app.schemas import FaceOut, SightingIn, SightingOut
from app.sightings import record_sighting

router = APIRouter(tags=["sightings"])

SessionDep = Annotated[Session, Depends(get_session)]
SettingsDep = Annotated[Settings, Depends(get_settings)]


@router.post("/sightings", response_model=SightingOut)
def post_sighting(body: SightingIn, session: SessionDep, settings: SettingsDep) -> SightingOut:
    """The camera saw a face: recognise it or create a new unnamed person."""
    jpeg = None
    if body.face_jpeg_base64:
        try:
            jpeg = base64.b64decode(body.face_jpeg_base64, validate=True)
        except (binascii.Error, ValueError):
            raise HTTPException(422, "face_jpeg_base64 is not valid base64") from None
        if not jpeg.startswith(b"\xff\xd8"):
            raise HTTPException(422, "face_jpeg_base64 is not a JPEG")
    result = record_sighting(session, body.kind, body.model_version, body.vector, jpeg, settings)
    session.commit()
    return SightingOut(
        status=result.status,
        person_id=result.person.id,
        code=result.person.code,
        display_name=result.person.display_name,
        distance=result.distance,
        learned=result.learned,
    )


@router.get("/people/{person_id}/faces", response_model=list[FaceOut])
def person_faces(person_id: uuid.UUID, session: SessionDep, limit: int = 12) -> list[FaceOut]:
    person = identity.resolve_person(session, person_id)
    samples = session.scalars(
        select(ReferenceSample)
        .join(RecognitionProfile, ReferenceSample.profile_id == RecognitionProfile.id)
        .where(RecognitionProfile.person_id == person.id)
        .order_by(ReferenceSample.created_at.desc())
        .limit(min(max(limit, 1), 100))
    ).all()
    return [FaceOut(sample_id=s.id, url=f"/faces/{s.id}") for s in samples]


@router.get("/faces/{sample_id}")
def face_image(sample_id: uuid.UUID, session: SessionDep, settings: SettingsDep) -> FileResponse:
    sample = session.get(ReferenceSample, sample_id)
    if sample is None:
        raise HTTPException(404, "face not found")
    media = Path(settings.media_dir).resolve()
    path = (media / sample.storage_uri).resolve()
    if media not in path.parents or not path.is_file():
        raise HTTPException(404, "face image missing")
    return FileResponse(path, media_type="image/jpeg")


REVIEW_PAGE = (Path(__file__).parent / "review.html").read_text()


@router.get("/review", response_class=HTMLResponse)
def review_page() -> str:
    """Page to see the faces the camera has met and name or merge people."""
    return REVIEW_PAGE
