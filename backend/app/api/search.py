"""Finding moments: by words (full text over titles, summaries, labels,
transcripts and names) and by who, what, which storyline and when."""

import uuid
from datetime import datetime
from typing import Annotated

from fastapi import APIRouter, Depends, Query
from sqlalchemy import func, literal, or_, select
from sqlalchemy.orm import Session

from app.api.context import _moment_out
from app.db import get_session
from app.models import Moment, MomentPerson, MomentStoryline, Person
from app.schemas import SearchHit

router = APIRouter(tags=["search"])
SessionDep = Annotated[Session, Depends(get_session)]


@router.get("/search/moments", response_model=list[SearchHit])
def search_moments(
    session: SessionDep,
    q: Annotated[str | None, Query(description='Words, "a phrase", or -excluded')] = None,
    person_id: uuid.UUID | None = None,
    label: str | None = None,
    storyline_id: uuid.UUID | None = None,
    recording_id: uuid.UUID | None = None,
    min_score: float = 0,
    since: datetime | None = None,
    until: datetime | None = None,
    limit: Annotated[int, Query(ge=1, le=200)] = 20,
) -> list[SearchHit]:
    vector = func.to_tsvector("english", Moment.search_text)
    rank = literal(0.0)
    snippet = literal(None)
    stmt = select(Moment)
    if q and q.strip():
        query = func.websearch_to_tsquery("english", q.strip())
        stmt = stmt.where(vector.op("@@")(query))
        rank = func.ts_rank_cd(vector, query)
        snippet = func.ts_headline(
            "english",
            Moment.search_text,
            query,
            "StartSel=[, StopSel=], MaxWords=30, MinWords=12, MaxFragments=2",
        )
    if person_id is not None:
        # Include people merged into this one.
        ids = select(Person.id).where(
            or_(Person.id == person_id, Person.merged_into_id == person_id)
        )
        stmt = stmt.where(
            Moment.id.in_(select(MomentPerson.moment_id).where(MomentPerson.person_id.in_(ids)))
        )
    if storyline_id is not None:
        stmt = stmt.where(
            Moment.id.in_(
                select(MomentStoryline.moment_id).where(
                    MomentStoryline.storyline_id == storyline_id
                )
            )
        )
    if label:
        stmt = stmt.where(Moment.labels.contains([label.strip().lower()]))
    if recording_id is not None:
        stmt = stmt.where(Moment.recording_id == recording_id)
    if min_score > 0:
        stmt = stmt.where(Moment.score >= min_score)
    if since is not None:
        stmt = stmt.where(Moment.created_at >= since)
    if until is not None:
        stmt = stmt.where(Moment.created_at <= until)
    stmt = stmt.add_columns(rank.label("rank"), snippet.label("snippet"))
    stmt = stmt.order_by(rank.desc(), Moment.score.desc(), Moment.created_at.desc()).limit(limit)
    return [
        SearchHit(moment=_moment_out(session, m), rank=round(float(r or 0), 4), snippet=s)
        for m, r, s in session.execute(stmt)
    ]
