from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse

from app.api import camera, context, people, recordings, search, sightings, ui
from app.identity import IdentityError

app = FastAPI(title="reality-cam backend", version="0.1.0")
app.include_router(camera.router)
app.include_router(people.router)
app.include_router(recordings.router)
app.include_router(sightings.router)
app.include_router(context.router)
app.include_router(search.router)
app.include_router(ui.router)


@app.exception_handler(IdentityError)
async def identity_error_handler(_: Request, exc: IdentityError) -> JSONResponse:
    return JSONResponse(status_code=exc.status_code, content={"detail": str(exc)})


@app.get("/health")
def health() -> dict[str, str]:
    return {"status": "ok"}
