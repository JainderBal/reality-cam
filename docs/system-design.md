# System design

## Problem

Live streams and reality shows generate far more footage than anyone can watch
(30:1 to 150:1 shooting ratios are normal for unscripted TV). Most of it is
useless; the useful parts only make sense in the context of an ongoing story.
While filming, the system should:

1. Know **who** is on screen, with one permanent ID per person, recognized
   automatically in every future session and show.
2. Understand **context**: what is going on, which moments matter, and which
   storyline each moment belongs to, across clips, sessions and days.
3. Point the camera at what matters (e.g. whoever just reacted).
4. Keep only the footage worth keeping, at the right quality, for the right time.

## Hardware facts that shape the design

- DJI publishes no SDK for the Osmo Pocket 3, and its official Bluetooth
  protocol covers Osmo Action / Osmo 360 only.
- In **webcam (UVC) mode over USB**, the Pocket 3 exposes standard UVC
  camera-terminal controls (per the open-source `pocket-viewer` project):
  - Pan/tilt absolute (selector `0x0D`): pan -35°..215°, tilt ±90°, sent in arc-seconds
  - Zoom absolute (`0x0B`): 100..400
  - Roll absolute (`0x0F`): ±30° (macOS only)
  - Entity 1 (camera terminal), VideoControl interface 0, USB ID `2ca3:0023`
- Built-in ActiveTrack cannot be toggled or targeted from code. Whether it can
  "hold" a subject after we aim the gimbal over UVC is **unverified**; the
  `pocket-probe activetrack` command exists to test it.
- 4K30 is the practical webcam ceiling; 4K60 modes are listed but reportedly
  deliver no frames on macOS.

Consequence: the laptop is the recorder and the brain; the camera is a sensor
plus a steerable head.

## Architecture

```
Pocket 3 (USB webcam)
   │ video + audio                     ▲ UVC pan/tilt/zoom
   ▼                                   │
┌──────────── Laptop edge agent (Swift) ────────────┐
│ Recorder        Perception          Gimbal loop   │
│ 4K chunks,      faces → IDs,        reflex <200ms │
│ proxy, buffer   speech, sounds      + directives  │
└───────────────┬───────────────────────▲───────────┘
   observations │                       │ camera directives (WebSocket)
                ▼                       │
┌──────────────── Backend (Python) ─────┴───────────┐
│ Context engine     Moments + storylines           │
│ Retention manager  Media store (MinIO/S3)         │
│ Person registry    Postgres + pgvector            │
└───────────────┬───────────────────────────────────┘
                ▼
   MCP server · Review app · Editor export (EDL/FCPXML/CSV)
```

v1 runs everything on one MacBook Pro (M1 Pro, 32 GB). The backend is a
separate service so it can move to a server later.

### Edge agent

- **Capture:** AVFoundation from the Pocket 3 (or any camera while developing).
- **Recorder:** hardware HEVC, 10-second segments, 1080p proxy in parallel,
  rolling buffer of the last ~5 minutes at full quality. (As built: H.264
  10-second pieces with microphone audio and a rolling buffer; no proxy yet.)
- **Perception:** Vision face detection + tracking, face embeddings, streaming
  speech-to-text, voice activity / speaker, sound events (scream, laughter,
  crying), loudness. Emits timestamped observations.
- **Speech (built):** Apple Speech, on-device only, from the Pocket 3's
  microphone. A sentence ends when the recognised words stop changing for
  ~1 s. (Splitting on loudness doesn't work here: the Pocket 3's background
  hum is almost as loud as quiet speech, and gimbal motors add more.) Only one
  recognition can run at a time, so audio that arrives while the last
  sentence is finishing is held and replayed into the next one. Audio and
  video share one session clock.
- **Who said it (built):** Vision lip landmarks give each identified face's
  mouth openness every frame. A sentence goes to the person whose mouth
  moved clearly more than anyone else's (`speakerBasis: "mouth"`). If, through
  a sentence of 1.5 s or more, everyone on screen kept their lips almost
  perfectly still, the speaker is off camera and nobody is credited
  (`"off-screen"`). Otherwise it falls back to whoever was alone on screen
  (`"alone"`). Measured on the Pocket 3 at ~2 m: talking moves the lips by
  0.008-0.05 of face height (standard deviation), quiet by 0.0015-0.005;
  a single quick word often barely shows, so it never counts as off-screen.
  Voice-based speaker ID (for people off camera) is still to come.
- **Following a conversation (built):** with `--speech`, auto mode uses who
  is moving their lips (every face, over the last second) and whether words
  are being heard. People who fit in the frame together are framed together
  (leaning towards the speaker; they stay together until clearly too far
  apart); otherwise the camera follows whoever talks, switching after 0.7 s
  of talking and at most every 2 s. Speech while every visible mouth is still
  for 1.5 s means the speaker is off camera: it turns to where it last saw
  someone outside the view (one target for the whole turn), or looks around
  the room once if it never saw them. Faces often drop out of detection for a
  few frames, so tracks survive ~0.7 s of misses and re-link by distance, and
  anyone seen in the last 2.5 s still counts as present. Not yet: reacting to
  loudness or sudden sounds (screams, laughter).
- **Gimbal loop:** one `GimbalDriver` interface, implemented by `UVCGimbal`
  (real Pocket 3) and `SimulatedGimbal` (development), and possibly later an
  ActiveTrack-assisted mode. Two speeds:
  - *Reflex* (local, <200 ms): swing to a sudden reaction.
  - *Directed* (from backend, seconds): follow person X, wide, frame group.

### Context engine

Memory is layered:

| Layer | Scope | Contents |
|---|---|---|
| Working | last 2–5 min | transcript, who is present, running summary |
| Session | one live session | session log of moments |
| Season (story state) | everything | people, relationships, storylines + status, key facts, open loops |
| Archive | everything | all moments, searchable by person / text / meaning |

Every ~20 s window, the engine sends the model: the window's facts, working
memory, the story-state slice for the people present, and a few retrieved
related past moments. It gets back: summary, labels, score, storyline links
(continue / new), story-state updates, and optional camera hints.

**As built (demo):** the edge agent posts observations (sentences with the
speaker's person ID, who is on screen every 2 s) to
`/recordings/{id}/observations`. A moment is sentences less than 20 s apart;
an open moment is re-labelled every 20 s of new speech and closes after 20 s
of quiet or when the recording ends, and then its clip is cut (ffmpeg, with
sound, 2 s either side). Labels come from Claude via the Claude Code CLI
(`claude -p`, the signed-in subscription) or the API with a key, with one
prompt and JSON schema, falling back to rules if a call fails. A storyline
is a thread (a plan, a conflict, a project), not a person; Claude continues
one (and may retitle it) or starts a new one, and rewrites its summary.
Only one engine run per recording at a time (Postgres advisory lock).
A storyline left without moments (a moment re-labelled elsewhere) is deleted.

Importance can change later (a quiet day-1 chat becomes the setup for a day-5
blow-up), so moments are **re-scored** when an open loop resolves, and in an
end-of-session pass that also merges duplicate storylines and flags unknown
people.

### Timing

| What | Latency |
|---|---|
| Faces, speaker, sound events | < 1 s |
| Gimbal reflex | < 200 ms |
| Transcript | 1–2 s |
| Labels / score | ~30–40 s |
| Moment closed + filed | when the conversation ends |
| Full-quality keep decision | within the rolling buffer (~5 min) |
| Re-scoring | end of session / nightly |

### Identity (one permanent person database)

- `Person` is permanent: stable ID, name, notes. Moments reference the person
  ID, never an embedding. A merged person keeps its row with
  `merged_into_id` pointing at the survivor (flattened to one hop), so old IDs
  keep resolving.
- `RecognitionProfile` holds consent, expiry and status. Biometric data can be
  revoked or expire without losing the person or their labels; re-enrolling
  reattaches to the same person.
- `ReferenceSample` keeps the original face crops / voice clips, so embeddings
  can be regenerated when the model is upgraded.
- `Embedding` stores face/voice vectors tagged with `model_version`.
- Matching uses the whole gallery (nearest neighbours, cosine distance) and
  returns `known` (close and clearly ahead of the runner-up), `uncertain`
  (needs a one-click confirmation) or `unknown`. Thresholds are placeholders
  until calibrated against the chosen face/voice models. Only
  high-confidence or human-confirmed samples are added automatically.
- People are global, not per show. Shows and sessions are labels on recordings.

Legal note: face and voice templates are biometric identifiers (BIPA, GDPR
Art. 9). Collect written consent and honour retention/destruction rules. Not
legal advice.

### Retention

| Tier | Contents | Lifetime |
|---|---|---|
| Rolling buffer | last ~5 min, full quality | overwritten |
| Kept | high-score moments ± pre/post roll, 4K | until deleted |
| Medium hold | medium-score moments, 4K | ~7 days (protects setups) |
| Proxy | everything, 1080p | 30 days (configurable) |
| Metadata | transcripts, IDs, labels | forever |

Nothing is hard-deleted in real time.

### Data model

`Person`, `RecognitionProfile`, `ReferenceSample`, `Embedding`,
`Show`, `Recording`, `MediaChunk`, `Observation`, `Moment`, `MomentPerson`,
`Storyline`, `MomentStoryline`, `StoryState`.

### MCP server

A thin layer over the backend API (our own endpoints, no screen control):

- Read: `search_moments`, `get_storyline`, `list_storylines`, `get_person`
- Fix: `rename_person`, `merge_people`, `split_person`, `confirm_identity`,
  `move_moment_to_storyline`, `merge_storylines`
- Retention: `keep_moment`, `set_retention`
- Identity: `enroll_person`, `revoke_biometrics`
- Camera: `follow_person`, `frame_wide`, `frame_group`, `mark_moment`
  (backend → WebSocket → edge agent → USB)

**As built (demo):** `backend/app/mcp_server.py` (MCP Python SDK 2.x,
stdio), a thin layer over the HTTP API. Tools: `search_moments`,
`get_moment`, `list_storylines`, `get_storyline`, `list_people`,
`rename_person`, `merge_people`, `update_moment` (also moves a moment to a
storyline), `update_storyline`, `merge_storylines`, `live_cameras`,
`follow_person`, `camera` (auto / find / hold / wide / goto / save / room).
Search is Postgres full text over each moment's title, summary, labels,
transcript and names. Camera commands are queued per recording and polled
by the edge agent every second instead of a WebSocket; "follow person"
follows whichever face track is identified as them. A corrected moment is
not re-labelled. Not yet: `split_person`, retention tools, meaning-based
(embedding) search, and confirmation that a camera command took effect.

## What's built (one PR each)

1. Backend foundation: global person registry
2. Edge foundation: capture, face tracking, gimbal follow
3. `pocket-probe`: drive the Pocket 3 gimbal over USB
4. Pocket 3 hardware verification and fixes
5. Agent-driven smooth following on the Pocket 3
6. Room tracking and automatic camera recovery
7. Room-aware framing: door watch, seats, groups, find
8. Recorder: 10-second pieces with a rolling buffer
9. Room mode: one full sweep, then the door
10. Person IDs: recognise people automatically, name them later
11. Speech: live on-device transcript with who's talking
12. Context engine: moments, storylines, clips, Claude labels
13. Search, corrections, camera commands and MCP server
14. Camera follows the conversation
15. Review app

Not built yet: retention manager and media store, low-res proxies, voice
speaker ID, sound events, editor export.

## Open questions

- Acceptable delay for labels (is ~30–40 s fine, or are live graphics needed)?
- Medium-score 4K hold period.
- Cloud model use for the context layer (assumed yes).
- Number of cameras long-term.

## Future items (not built yet)

- **Shared audio across cameras:** plug the DJI Mic receiver into the main
  server once (USB-C, it appears as a computer microphone) and record audio
  centrally, timestamped with the same clock as video. Any camera's video
  pairs with it by time, so switching between 2–4 cameras never means
  reconnecting the mic. One transmitter per person gives a track per
  person, which makes "who is speaking" nearly free.
- **One small server per camera**, all connecting to one main server.

## Person IDs as built (PR #10)

- Nobody is registered up front. The edge agent fingerprints roughly
  frontal faces (|yaw| <= 20°) and sends `POST /sightings` with the
  fingerprint and a small face JPEG. Unknown faces become new unnamed people;
  known faces get the same ID every time; new angles are learned up to 30
  samples per person.
- `/review` shows each person's faces; a human names them or merges two
  that are the same person, at any time.
- Fingerprint: Apple Vision feature print of a square face crop
  (`vision-featureprint-face-crop-v1`). Measured on real frames: same
  person facing the camera 0.08-0.20 apart, the same person side-on ~0.5
  (like a different person). A dedicated face model (e.g. AuraFace) is the
  planned upgrade; embeddings are tagged by model version so it can be
  swapped. Different people looking alike has not been measured yet.
- Auto-created people carry a placeholder consent note: fine for a demo,
  real consent is needed before production.
