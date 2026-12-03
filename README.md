# reality-cam

Context-aware live footage logging for unscripted/reality content.

A DJI Osmo Pocket 3, wired to a Mac over USB (webcam mode), feeds a local
**edge agent** that records, detects people, and steers the gimbal. A
**backend** keeps a story-level understanding of everything filmed: who is who
(a single, permanent person database), which moments matter, and which
storylines they belong to across clips, sessions, days and shows.

This is a working prototype: one camera, tested in a room. Dropping footage
that doesn't matter (so it doesn't eat terabytes) is designed but not built.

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
swift run edge-agent --gimbal pocket3 --seconds 0   # follow on the real gimbal;
                                     # type auto | find | follow 2 | hold | wide to steer
# Room mode: aim at the entrance, then
#   save door      (remember this position)
#   room door      (watch the door, follow whoever comes in, learn seats)
swift run edge-agent --speech --backend http://127.0.0.1:8000
                                     # + live transcript: one "speech" line per sentence,
                                     # with word timings and who said it
swift run edge-agent --speech --record ../data/rec --keep-minutes 0 --backend http://127.0.0.1:8000
                                     # + moments, storylines and clips in the backend:
                                     # /recordings/{id}/moments, /storylines, /moments/{id}/clip
```

Search: `GET /search/moments?q=...` (words, "phrases", -exclusions) with
filters by person, label, storyline, score and date. Corrections:
`PATCH /moments/{id}`, `PATCH /storylines/{id}`, `POST /storylines/{id}/merge`.
Camera from the backend: `POST /recordings/{id}/commands` (the edge agent
polls them; `GET /recordings/live` lists running cameras).

### Review app

**http://127.0.0.1:8000/app**: watch the live conversation being labelled,
search moments and play their clips, read storylines, fix labels, and name
or merge people. To test the context engine with two people, follow
[docs/context-engine-test.md](docs/context-engine-test.md).

### MCP server (for Claude and other agents)

```bash
cd backend && python -m app.mcp_server     # stdio; backend at RC_BACKEND_URL
```

`.mcp.json` registers it for Claude Code in this repo. Tools:
`search_moments`, `get_moment`, `list_storylines`, `get_storyline`,
`list_people`, `rename_person`, `merge_people`, `update_moment`,
`update_storyline`, `merge_storylines`, `live_cameras`, `follow_person`,
`camera`. For example: "what has Jainder been talking about?" or "follow
Jainder".

Moments are labelled by Claude through the Claude Code CLI (`claude -p`,
your Claude subscription; run `claude auth login` once if it says the login
expired), or through the API if `RC_ANTHROPIC_API_KEY` is set, otherwise by
simple rules. Clips need `ffmpeg` (`brew install ffmpeg`).

The first camera run asks for camera access; grant it to your terminal app
(System Settings > Privacy & Security > Camera).

### Pocket 3 gimbal over USB

With the Pocket 3 in webcam mode on USB-C:

```bash
swift run pocket-probe list          # find it (2ca3:0023)
swift run pocket-probe info          # controls + ranges
swift run pocket-probe test          # move each axis, read back, time it
swift run pocket-probe activetrack   # how DJI ActiveTrack reacts to our moves
swift run pocket-probe reset         # software unplug/replug if the video stalls
```

See [docs/pocket3-hardware-test.md](docs/pocket3-hardware-test.md) for the
full hardware checklist.

## Status

- [x] Design
- [x] Backend foundation: global person registry with face/voice matching
- [x] Edge foundation: camera capture + face detection, gimbal driver interface,
      simulated gimbal, follow controller
- [x] `pocket-probe` + `UVCGimbal`: pan/tilt/zoom over USB
- [x] Gimbal control verified on a real Pocket 3 (see
      [results](docs/pocket3-hardware-test.md#results))
- [x] Agent-driven following on the real Pocket 3 (`auto` / `follow <track>` /
      `hold` / `wide`, sent by the agent on stdin)
- [x] Room tracking: follows people walking around, standing up, and finds
      them again after they leave frame
- [x] Recovers a stalled camera automatically (software unplug/replug)
- [x] Room-aware framing: door watch, follow, seated, groups, learned seats,
      saved positions (`save` / `goto` / `room` / `find`)
- [x] Person IDs: unknown faces become unnamed people automatically; name or
      merge them any time at `http://127.0.0.1:8000/app#people`
      (`edge-agent --backend http://127.0.0.1:8000`)
- [ ] Field-of-view calibration
- [x] Recorder: 10-second MP4 pieces, rolling buffer, index (`--record DIR`)
- [ ] Low-res proxy copy
- [x] Speech: on-device transcript (Apple Speech, Pocket 3 microphone), one
      line per sentence with word timings, credited to whoever's lips were
      moving, or to the only person on screen (`--speech`)
- [x] Audio in recorded pieces (with `--speech --record`)
- [x] Context engine: moments (conversations), live labels from Claude,
      storylines across clips, recordings and days, clips cut with sound
- [ ] Voice-based speaker ID, sound events
- [ ] Retention manager
- [x] Search (full text + filters) and corrections for moments, storylines
- [x] MCP server: search, read, fix, and steer the live camera
- [x] Review app (`/app`): live view, moments + clips, storylines, people
- [ ] Editor export, retention manager, sound events, voice speaker ID
