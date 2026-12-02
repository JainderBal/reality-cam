"""The review app: one page (no build step) over the API, for watching
clips, reading storylines and transcripts, fixing labels and naming people."""

from pathlib import Path

from fastapi import APIRouter
from fastapi.responses import HTMLResponse, RedirectResponse

router = APIRouter(include_in_schema=False)
APP_PAGE = Path(__file__).parent / "app.html"


@router.get("/app", response_class=HTMLResponse)
def review_app() -> str:
    return APP_PAGE.read_text()


@router.get("/")
def home() -> RedirectResponse:
    return RedirectResponse("/app")
