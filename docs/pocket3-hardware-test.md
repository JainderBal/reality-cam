# Pocket 3 hardware test

Run this when the Pocket 3 is available. Everything below was built and
unit-tested without hardware; this checklist confirms it on the real camera
and settles the open questions in the design.

## Setup

1. Update the Pocket 3 firmware (webcam 4K and ActiveTrack-while-streaming
   came in firmware updates).
2. Connect it to the Mac with a USB-C data cable and choose **webcam mode**
   on the camera's screen.
3. Build the tools:

   ```bash
   cd edge
   swift build
   ```

## Checks

Record the output of each step in the PR for "hardware verification".

| # | Command | What to confirm |
|---|---|---|
| 1 | `swift run pocket-probe list` | The camera shows as `2ca3:0023 … <- Pocket 3`. If the IDs differ, note them and pass `--vid/--pid` below. |
| 2 | `swift run pocket-probe info` | Camera terminal and controls are found; pan/tilt/zoom/roll are "supported"; reported ranges pan -35…215°, tilt ±90°, zoom 100…400; usable pan 0…215°. |
| 3 | `swift run pocket-probe test` | Every step says `ok`. **Watch the camera**: "pan +15°" turns right, "tilt +10°" points up. Note the reported timings. |
| 4 | Open Photo Booth or OBS on the Pocket 3, then run `swift run pocket-probe test` again | Moves still work while another app is streaming the video. |
| 5 | `swift run pocket-probe move --zoom 400` then `--zoom 100` | Zoom goes to 4x and back. |
| 6 | `swift run pocket-probe home` | Levels tilt and zoom; the camera must not turn left/right. |
| 7 | `swift run pocket-probe activetrack` | Answers the three ActiveTrack questions (keeps running in webcam mode? fights our moves? re-locks on whoever is centred?). |
| 8 | `swift run edge-agent --list-cameras` | The Pocket 3 appears and is tagged `[Pocket 3]`. |
| 9 | `swift run edge-agent --seconds 20` | Face observations stream while you move in frame. |

## What the results decide

- **Axis directions (step 3):** if pan or tilt moves the opposite way, flip
  `panSign` / `tiltSign` in `FollowConfig`.
- **Timing (step 3):** sets how fast the follow loop can command the gimbal.
- **ActiveTrack (step 7):**
  - It holds our aim and re-locks: we can offer a hybrid mode (we aim,
    ActiveTrack does fine tracking).
  - It fights our moves: ActiveTrack must be off whenever we steer; we use
    our own tracking (the default either way).
- **Field of view:** with the camera level, put a face at the frame edge and
  note the pan angle that centres it; this calibrates `horizontalFOV` /
  `verticalFOV` in `FollowConfig` (currently placeholders, 80° / 50°).

## Results

### 2026-12-01: Pocket 3 on a MacBook Pro (M1 Pro, macOS 26.6), USB-C

| Check | Result |
|---|---|
| USB IDs | Webcam mode: `2ca3:0023` "OsmoPocket3". File-transfer mode: `2ca3:0020` "DJIPocket3" (RNDIS + mass storage, no video interface, no gimbal controls). `pocket-probe` now explains this. |
| Layout | VideoControl interface 0, camera terminal 1, `bmControls` `0x00002a00` (zoom, pan/tilt, roll absolute), read from the descriptor. |
| Ranges (reported by the camera) | Pan -35…215°, tilt -90…90°, zoom 100…400, roll -30…30°. Pan/tilt resolution 1°. GET_INFO = 0x03 (get + set). |
| Pan ±15° / tilt ±10° | ✅ settle in 0.17–0.29 s |
| Zoom 1x → 2x → 1x / 1x → 4x → 1x | ✅ 0.7 s / ~1.0–1.2 s |
| Usable pan range | **0…215°** (reports -35°, but stops at 0°). Forward ≈ 180°, so from forward it can turn 180° left but only 35° right. 180° turn ≈ 1 s. |
| Holding position | ✅ pan targets 0–215° and tilt held exactly for 5 s each (no drift) |
| Precision | Changes under ~1° are ignored (matches the reported 1° resolution) |
| Roll ±15° | ✅ ~0.25 s, **but see the roll quirks below; our tools no longer roll** |
| Axis directions | ✅ +pan turns right, +tilt points up (observed), so `panSign`/`tiltSign` stay +1 |
| Control without exclusive access | ✅ no root, no special entitlements |

#### Pan orientation

Pan ≈ 180° faces forward (confirmed by eye); pan 0° faces backwards. The
default (`GET_DEF`) is 0°/0°, i.e. backwards, so nothing should ever "reset"
pan to the default. `pocket-probe home` levels tilt and zoom and leaves pan
alone.

#### Roll quirks (why our tools don't roll)

1. **A roll change on its own swings pan to 0°** (turns the camera around)
   over ~1 s, sampled at 4 Hz: 179° → 140° → 104° → 50° → 0°. Re-sending the
   pan/tilt read just before the roll command prevents it completely;
   `UVCGimbal.setRoll` does this.
2. **Even with that fix, rolling back to 0° from separate short-lived
   command-line runs left the camera so the next pan/tilt command was
   ignored** and it went to 0°/0° instead (reproduced 4 times). USB logs show
   the correct bytes were sent. It did not reproduce within a single program
   (with the same timings, descriptor reads, or extra connections), so the
   exact trigger is unknown. After it happens, the next one or two pan
   commands are ignored, then control returns.
3. Re-sending the same roll value does nothing.

Roll isn't needed to follow people (pan, tilt and zoom are), so the
`pocket-probe roll` command was removed and nothing in the repo rolls. If roll
is ever needed, re-investigate with `CUVC_DEBUG=1`, which logs every USB
control request.

#### Connection

- The camera can drop out of webcam mode back to file-transfer mode while
  connected; reconnecting and choosing Webcam restores it.
- Once, after reconnecting, the camera answered descriptor requests but every
  gimbal request failed with `0xe00002ed` (device not responding); the
  previously working build failed the same way, so it was the camera's state.
  A full power cycle of the camera fixed it.
- The live system will need to detect both cases and reconnect.

Still to do: moves while another app streams (step 4), ActiveTrack (step 7),
`edge-agent` capture (steps 8–9), and field-of-view calibration.
