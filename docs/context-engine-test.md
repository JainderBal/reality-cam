# Testing the context engine with two people

A script for two people (A and B) to check, scene by scene, that the
context engine understands what happens: moments, who said what, scores,
labels, and storylines that continue across moments and sessions.

Takes about 20 minutes. Talk naturally: the scenes say *what* to talk about,
not exact lines.

## Before you start

1. Backend running (`uvicorn app.main:app` in `backend/`), and the Claude CLI
   signed in (`claude auth login` once if labels show `labelled by rules`).
2. Start the camera:

   ```bash
   cd edge && .build/debug/edge-agent --camera OsmoPocket3 --gimbal pocket3 \
     --follow auto --seconds 0 --speech --record ../data/context-test \
     --keep-minutes 0 --backend http://127.0.0.1:8000
   ```

3. Open **http://127.0.0.1:8000/app** and name both people in **People** (sit
   in front of the camera for a few seconds first so your faces are seen).
4. Keep the **Live** tab open on a laptop or phone while you talk.

**Between scenes, stay quiet for 25 seconds.** That closes the moment (a
moment is talk with gaps under 20 s), so each scene becomes its own moment.

## The scenes

| # | Scene (about 1 min) | What to check in the app |
|---|---|---|
| 1 | **Small talk.** Weather, what you ate, nothing that matters. | One moment. Low score (≤ 0.3). Labels like `small-talk`. Both of you listed under people. |
| 2 | **A plan (the setup).** A decides to start something specific: for example, a podcast. Name details: the name of it, recording on Fridays, buying microphones. B is unsure. | New storyline about the plan (not just "A"). Score mid to high (≥ 0.4). Label like `plan`. Summary mentions the details. |
| 3 | **A different topic: a disagreement.** Argue (playfully) about something unrelated: who forgot to pay for something, whose turn it is to clean. Both talk. | A **separate** storyline, not the podcast one. Labels like `conflict`. Higher score than small talk. Transcript credits each line to the right person. |
| 4 | **Back to the plan (development).** Return to scene 2: "I bought the microphones", "Friday doesn't work, let's do Saturday". Don't repeat the name of the plan, just refer back to it. | Goes into the **same** storyline as scene 2. The storyline summary now includes the mics and Saturday. |
| 5 | **A reveal.** B announces something surprising and personal (real or made up): a new job, moving cities. A reacts. | Highest score so far (≥ 0.6). Labels like `reveal` or `emotional`. Its own storyline. |
| 6 | **One person talks.** B tells a short story alone, for about 30 s; A stays silent. | Transcript lines all credited to B. In the Live tab while it happens, the camera should frame B (or both, if you sit close). |
| 7 | **The payoff.** Finish scene 2's thread: "we recorded the first episode", or "we're dropping the podcast". | Same storyline as 2 and 4; marked **resolved** if you clearly ended it. |

## After the scenes

In **Moments**, search and filter:

| Try | Expect |
|---|---|
| Search `microphones` (or your plan's detail) | Scenes 2 and 4. |
| Search the disagreement's topic | Scene 3 only. |
| Filter by B | Every scene B spoke in. |
| Score **0.6+** | Scene 5 (and maybe 3). |
| Open any moment, **Load clip** | Plays from just before the first word to just after the last. |

In **Storylines**: you should see about four threads (the plan, the
disagreement, the reveal, maybe small talk), with the plan's timeline showing
scenes 2 → 4 → 7.

## Across sessions

Stop the camera (Ctrl-C), start it again later (or the next day), and talk
about the plan again. The new moment should join the **same** plan
storyline: that is context carrying across recordings.

## Scorecard

Copy this and fill it in as you go.

| Check | Pass? | Notes |
|---|---|---|
| Each scene became one moment |  |  |
| Small talk scored low, the reveal scored highest |  |  |
| Labels make sense |  |  |
| Lines credited to the right person |  |  |
| Plan scenes (2, 4, 7) in one storyline |  |  |
| Disagreement and reveal in their own storylines |  |  |
| Plan storyline resolved after scene 7 |  |  |
| Search finds the right scenes |  |  |
| Clips start and end in the right place |  |  |
| Next session continued the plan storyline |  |  |

## When something is wrong

Fix it in the app (each moment and storyline has a form) — a fixed moment is
never re-labelled — and note what went wrong. Common causes:

- **Lines credited to the wrong person:** sitting very close together, or a
  face turned away. Voice-based speaker ID will fix this properly later.
- **Two scenes merged into one moment:** the pause between them was under
  20 seconds.
- **Labels from `rules` instead of Claude:** the Claude CLI isn't signed in.
