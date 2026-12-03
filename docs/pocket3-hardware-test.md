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
  `verticalFOV` in `FollowConfig` (calibrated since: 72° × 45°; see Results).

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

#### Video format

- The camera lists portrait (1080x1920, 720x1280) and landscape (1920x1080,
  1280x720, 3840x2160) formats. Asking AVFoundation for "1080p" gives the
  **portrait 1080x1920** one, with the picture letterboxed in a band across
  the middle. A landscape format set before streaming is replaced with the
  portrait one the moment streaming starts; **only a format set after
  `startRunning()` sticks** (it takes a few frames to switch). `CameraSource`
  does this.
- The pan reading depends on how the camera is held: with the screen
  vertical it read ≈ 0°, with the screen horizontal ≈ 180°, both facing the
  same way. Prefer moves relative to the current reading over absolute pan
  values.

### 2026-12-01: agent-driven following

`edge-agent --gimbal pocket3 --follow auto`, with `hold` sent at 12 s and
`auto` at 18 s over stdin, person in frame moving left/right:

- 25–30 fps at 1920x1080, one face detection per frame.
- Pan and tilt moved the right way on both axes; the face stayed between
  40% and 60% across the frame while tracking, with no wobble.
- `hold` stopped all movement immediately (the person walked to the frame
  edge and the camera stayed still); `auto` re-centred them in ~1.1 s
  (pan 200° → 168°).

Still to do: moves while another app streams (step 4), ActiveTrack (step 7,
low priority: it can't be started by the agent), and field-of-view
calibration (`FollowConfig` still uses 80°/50° placeholders; following
works but converges a little slowly if those are off).

### 2026-12-01: smooth following (`--motion smooth`, now the default)

Same room, person moving their head then walking around, 30 s, gimbal
position sampled at 10 Hz:

| | Stepped (old) | Smooth (new) |
|---|---|---|
| Mean change in speed (jerkiness) | 100 °/s² | **29 °/s²** |
| Median command size | 5.4° | **1.8°** |
| Start/stop bursts | 18 in 20 s | 16 in 30 s |
| Face distance from centre (median) | 0.09 | 0.09 |

Upper-body detection kept it following while the face wasn't visible
(10.7–11.9 s). It then lost the person for 12 s because **the gimbal hit its
right-hand pan limit (215°)** while they were still walking right: from the
usual forward position (~180°) the Pocket 3 can only turn 35° right. Fix by
placement: rotate the camera ~70° to its right and aim back at the room
(≈105° of travel each way). Still smoother-than-before but not yet as smooth
as DJI's own ActiveTrack, which runs at the camera's full frame rate with
speed (not position) control.

### 2026-12-01: room tracking (walking around, standing up, leaving frame)

Changes tested: full pan range (-35…215°; the 0° floor measured earlier was
likely left over from the roll quirk and no longer reproduces), tilt range
±75° while following (the ±30° cap stopped it following someone standing
up), face framed 38% down the frame, whole-body fallback, prediction of the
subject's movement, and sweeping the room when they are lost.

Live, 40 s each, gimbal sampled read-only at 10 Hz:

| | Before | After |
|---|---|---|
| Time on the subject | 23 of 40 s (lost for 17 s) | **37 of 40 s** |
| Longest loss | 17 s | **1.7 s** (found again by the room sweep) |
| Mean change in speed | 86 °/s² (wobbling) | 61 °/s² |

Prediction must judge the subject's motion from where the camera was
aimed when the frame was taken (~0.25 s earlier), not where it is aimed
now: the naive version overshot by ~45° live and wobbled 5 times in a
simulation with the Pocket 3's real delay. Settings are tuned in that
realistic-delay simulation (gain 2.0, prediction 0.8, picture delay 0.25 s).

Right-hand pan is limited to 215° (35° right of forward) by the camera
itself; DJI's spec lists -235°…+58° controllable from forward.

#### Field of view and tilt

DJI's 80° field of view is diagonal: ~72° wide and ~45° tall in 16:9. The
80°/50° placeholders over-corrected by ~11%, most visibly as tilt swings
(up to 75° and back within seconds, 17 reversals in 40 s). With the
corrected field of view and gentler tilt (70% gain, 40% prediction, a
larger deadzone for head bobs), a seated run had 6 tilt reversals. Standing
up close to the camera has not been re-tested since.

### 2026-12-01: recovering a stalled camera without unplugging it

After a long session the Pocket 3's video stalled: scrambled frames, then
0 fps, while gimbal control still worked. Previously only a power cycle
fixed this. A **USB re-enumeration** (`pocket-probe reset`, a software
unplug/replug) recovered it in ~1 s, and the picture came back as a clean
full-frame 1920x1080.

`edge-agent` now does this automatically: if video stays under 5 fps for
6 s it re-enumerates the camera, waits for it to return, reopens the video
and gimbal and carries on (at most 3 times in 10 minutes, then it reports
`gave_up`). Health events are emitted as `{"kind":"health","problem":...}`.
Tested live by forcing a reset mid-run (`recover` on stdin): back in 1.7 s,
30 fps within ~4 s, still tracking the person.

### 2026-12-01: following someone standing up and crouching

The gentler tilt from the previous round was gentle all the time, so
standing up took ~5 s to follow and the camera settled with the face
halfway down the frame instead of at the framing point (it crept at ~4°/s
inside a 6% vertical deadzone). Tilt now reacts more strongly to large
vertical errors, the vertical deadzone is 3%, and the face position is
smoothed less (less lag, and less overshoot in simulation).

Live, 30 s of standing up and crouching low at the side:

| | Before | After |
|---|---|---|
| Face within 10% of the framing point | 34% | **68%** |
| Face cut off at the bottom | 10 frames | **0** |
| Face cut off at the top | 12 frames | 9 |
| Tilt direction reversals | 8 | 5 |
| Time not tracking | 7.9 s | 3.8 s |

Standing very close to the camera still reaches the 75° tilt cap (the
person is nearly straight above the lens).

### 2026-12-01: room mode (door watch, seats, find)

Setup: camera turned to face the room's entrance; `save door` with the door
in view (pan 213.7°, tilt 6.4°), then `room door`. Two minutes: sit, leave
through the door, stay out, come back, sit.

| Time | Behaviour |
|---|---|
| 0 s | watching the door, then picked the person up |
| 12.9–22.9 s | seated (no flicker after the hysteresis fix) |
| 88.7 s | lost as they left; swept the room for 8 s |
| 96.7 s | returned to the door (watching) |
| 97.3 s | picked them up as they came back in |

Seats are learned when someone settles for 3 s (stays "seated" until they
move more than 8°; returning to the same seat within 2 minutes is not a new
visit). An earlier run without those rules flickered between seated and
tracking every few seconds and over-counted visits.

`find` sweeps the room for someone who hasn't been seen yet: it found the
person within 2 s live.

Scrambled frames: every capture start produced 1–2 scrambled frames while
the camera switches to landscape (6 of 6 starts), then clean video.
`FrameQuality.looksScrambled` (black top/bottom thirds, bright middle)
skips them; if they persist the watchdog resets the camera. A camera
temperature is not readable over USB: the only vendor extension unit (2
selectors, 16 bytes) looks like a command mailbox, not a sensor (read-only
scan).
