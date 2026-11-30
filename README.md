# reality-cam

Context-aware live footage logging for unscripted/reality content.

A DJI Osmo Pocket 3, wired to a Mac over USB (webcam mode), feeds a local
**edge agent** that records, detects people, and steers the gimbal. A
**backend** keeps a story-level understanding of everything filmed: who is who
(a single, permanent person database), which moments matter, and which
storylines they belong to across clips, sessions, days and shows. Footage that
doesn't matter is downgraded and expires instead of eating terabytes.

See [docs/system-design.md](docs/system-design.md) for the full design.

## Layout

| Path | What |
|---|---|
| `edge/` | Swift package: edge agent, gimbal drivers, `pocket-probe` USB tool |
| `backend/` | Python FastAPI service: people registry, recordings, observations, moments, storylines |
| `docker-compose.yml` | Postgres + pgvector for local development |
| `docs/` | Design docs |

## Quick start

```bash
# infrastructure
docker compose up -d

# backend
cd backend
python3 -m venv .venv && source .venv/bin/activate
pip install -e ".[dev]"
alembic upgrade head                 # create/upgrade the schema
uvicorn app.main:app --reload        # http://localhost:8000/docs
pytest                               # needs the db container running

# edge agent (macOS, Apple Silicon)
cd edge
swift build
swift test
swift run edge-agent --list-cameras
swift run edge-agent --seconds 10    # JSON lines: faces + (simulated) gimbal moves
```

The first camera run asks for camera access; grant it to your terminal app
(System Settings > Privacy & Security > Camera).

## Status

- [x] Design
- [x] Backend foundation: global person registry with face/voice matching
- [x] Edge foundation: camera capture + face detection, gimbal driver interface,
      simulated gimbal, follow controller
- [ ] `pocket-probe`: UVC pan/tilt/zoom/roll probe
- [ ] Verify gimbal control + ActiveTrack behaviour on a real Pocket 3
- [ ] Recorder (segmented 4K + proxy, rolling buffer)
- [ ] Speech-to-text, speaker ID, sound events
- [ ] Context engine, moments, storylines
- [ ] Retention manager
- [ ] MCP server, review app, editor export
