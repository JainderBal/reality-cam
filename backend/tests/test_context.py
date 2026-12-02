"""Context engine: observations become moments and storylines."""

import uuid
from datetime import UTC, datetime

from app.config import Settings
from app.context import Labels, MomentContext, RuleLabeller, StorylineChoice, process_recording
from app.models import Moment, MomentStatus, Storyline
from tests.helpers import create_person


def new_recording(client, **extra) -> str:
    body = {"started_at": datetime.now(UTC).isoformat(), **extra}
    res = client.post("/recordings", json=body)
    assert res.status_code == 201, res.text
    return res.json()["id"]


def say(client, recording_id, t, text, person=None, duration=2.0):
    obs = {"kind": "speech", "t": t, "duration": duration, "text": text}
    if person:
        obs["person_id"] = person
    res = client.post(f"/recordings/{recording_id}/observations", json={"observations": [obs]})
    assert res.status_code == 202, res.text


def presence(client, recording_id, t, *people):
    obs = {"kind": "presence", "t": t, "data": {"people": list(people)}}
    res = client.post(f"/recordings/{recording_id}/observations", json={"observations": [obs]})
    assert res.status_code == 202, res.text


def moments(client, recording_id) -> list[dict]:
    res = client.get(f"/recordings/{recording_id}/moments")
    assert res.status_code == 200, res.text
    return res.json()


def test_sentences_close_together_are_one_open_moment(client):
    rec = new_recording(client)
    jai = create_person(client, "Jainder")["id"]
    say(client, rec, 1, "Hello there", jai)
    say(client, rec, 6, "How was the trip", jai)
    [m] = moments(client, rec)
    assert m["status"] == "open"
    assert (m["start_t"], m["end_t"]) == (1, 8)
    assert m["labelled_by"] == "rules"
    assert m["people"][0]["name"] == "Jainder"
    assert m["people"][0]["spoke_seconds"] == 4


def test_a_long_quiet_closes_the_moment_and_starts_another(client):
    rec = new_recording(client)
    say(client, rec, 1, "First conversation")
    say(client, rec, 40, "Second conversation")  # 37 s later: more than the 20 s gap
    first, second = moments(client, rec)
    assert first["status"] == "closed" and first["title"] == "First conversation"
    assert second["status"] == "open" and second["start_t"] == 40


def test_quiet_time_alone_closes_the_moment(client):
    rec = new_recording(client)
    jai = create_person(client, "Jainder")["id"]
    say(client, rec, 1, "Just me talking", jai)
    presence(client, rec, 10, jai)
    assert moments(client, rec)[0]["status"] == "open"
    presence(client, rec, 30, jai)  # 27 s after the last word
    assert moments(client, rec)[0]["status"] == "closed"


def test_ending_the_recording_closes_the_last_moment(client):
    rec = new_recording(client)
    say(client, rec, 1, "Goodbye")
    res = client.post(f"/recordings/{rec}/end", json={"ended_at": datetime.now(UTC).isoformat()})
    assert res.status_code == 200, res.text
    assert moments(client, rec)[0]["status"] == "closed"


def test_people_seen_but_silent_are_in_the_moment(client):
    rec = new_recording(client)
    jai = create_person(client, "Jainder")["id"]
    mia = create_person(client, "Mia")["id"]
    say(client, rec, 1, "Mia, what do you think?", jai, duration=3)
    presence(client, rec, 2, jai, mia)
    [m] = moments(client, rec)
    spoke = {p["name"]: p["spoke_seconds"] for p in m["people"]}
    assert spoke == {"Jainder": 3, "Mia": 0}


def test_moment_detail_has_the_transcript(client):
    rec = new_recording(client)
    jai = create_person(client, "Jainder")["id"]
    say(client, rec, 1, "Hello", jai)
    say(client, rec, 4, "Anyone there?")
    [m] = moments(client, rec)
    detail = client.get(f"/moments/{m['id']}").json()
    assert [(line["speaker"], line["text"]) for line in detail["transcript"]] == [
        ("Jainder", "Hello"),
        (None, "Anyone there?"),
    ]


def test_storyline_carries_across_recordings(client):
    jai = create_person(client, "Jainder")["id"]
    first = new_recording(client)
    say(client, first, 1, "I'm going to build a camera", jai)
    client.post(f"/recordings/{first}/process?final=true")
    second = new_recording(client)
    say(client, second, 1, "The camera follows me now", jai)
    client.post(f"/recordings/{second}/process?final=true")

    [storyline] = client.get("/storylines").json()
    assert storyline["moment_count"] == 2
    assert [p["name"] for p in storyline["people"]] == ["Jainder"]
    detail = client.get(f"/storylines/{storyline['id']}").json()
    assert [m["recording_id"] for m in detail["moments"]] == [first, second]


def test_different_people_get_different_storylines(client):
    jai = create_person(client, "Jainder")["id"]
    mia = create_person(client, "Mia")["id"]
    rec = new_recording(client)
    say(client, rec, 1, "Jainder alone", jai)
    say(client, rec, 60, "Mia alone", mia)
    client.post(f"/recordings/{rec}/process?final=true")
    titles = sorted(s["title"] for s in client.get("/storylines").json())
    assert titles == ["Jainder", "Mia"]


def test_relabelling_an_open_moment_reuses_its_new_storyline(client):
    rec = new_recording(client)
    for i in range(6):  # 6 sentences 5 s apart: one moment, re-labelled as it grows
        say(client, rec, 1 + i * 5, f"sentence {i}")
    assert len(client.get("/storylines").json()) == 1


def test_merged_people_count_as_the_survivor(client, session):
    rec = new_recording(client)
    a = create_person(client, "Jainder")["id"]
    b = create_person(client, None)["id"]
    res = client.post(f"/people/{b}/merge", json={"into_id": a})
    assert res.status_code == 200, res.text
    say(client, rec, 1, "Hello", b)
    [m] = moments(client, rec)
    assert [p["name"] for p in m["people"]] == ["Jainder"]


def test_unknown_person_or_recording_is_rejected(client):
    rec = new_recording(client)
    res = client.post(
        f"/recordings/{rec}/observations",
        json={
            "observations": [
                {"kind": "speech", "t": 1, "text": "x", "person_id": str(uuid.uuid4())}
            ]
        },
    )
    assert res.status_code == 422
    res = client.post(f"/recordings/{uuid.uuid4()}/observations", json={"observations": []})
    assert res.status_code == 404


class FakeModel:
    """Stands in for Claude: returns what it is told, records what it saw."""

    name = "fake-model"

    def __init__(self, choice: StorylineChoice | None = None):
        self.seen: list[MomentContext] = []
        self.choice = choice

    def label(self, context: MomentContext) -> Labels:
        self.seen.append(context)
        return Labels(
            title="A fight",
            summary="They argued.",
            labels=["conflict"],
            score=0.9,
            storyline=self.choice,
        )


def test_labeller_sees_working_memory_and_storylines(client, session):
    settings = Settings()
    jai = create_person(client, "Jainder")["id"]
    first = new_recording(client)
    say(client, first, 1, "Setup for later", jai)
    client.post(f"/recordings/{first}/process?final=true")
    [storyline] = session.query(Storyline).all()

    rec = uuid.UUID(new_recording(client))
    say(client, rec, 1, "Earlier today", jai)
    say(client, rec, 60, "The payoff", jai)
    model = FakeModel(
        StorylineChoice(
            existing_id=storyline.id,
            rename="The long game",
            summary="Set up, then paid off",
            resolved=True,
        )
    )
    process_recording(session, rec, model, settings, final=True)

    last = model.seen[-1]
    assert [line.text for line in last.lines] == ["The payoff"]
    assert last.people == ["Jainder"]
    assert [m.title for m in last.related] == ["Setup for later"]  # from the earlier recording
    assert storyline.id in [s.id for s in last.storylines]
    session.expire_all()
    s = session.get(Storyline, storyline.id)
    assert (s.title, s.status.value, s.summary) == (
        "The long game",
        "resolved",
        "Set up, then paid off",
    )
    m = (
        session.query(Moment)
        .filter_by(recording_id=rec, status=MomentStatus.closed)
        .order_by(Moment.start_t.desc())
        .first()
    )
    assert (m.title, m.labels, m.score, m.labelled_by) == (
        "A fight",
        ["conflict"],
        0.9,
        "fake-model",
    )


def test_rule_labeller_scores_by_how_much_was_said():
    from app.context import Line

    quiet = RuleLabeller().label(
        MomentContext(lines=[Line(0, "A", "hi")], people=["A"], still_open=False)
    )
    busy = RuleLabeller().label(
        MomentContext(
            lines=[Line(0, "A", "word " * 80), Line(5, "B", "reply " * 40)],
            people=["A", "B"],
            still_open=False,
        )
    )
    assert quiet.score < 0.1 < busy.score <= 1
    assert busy.labels == ["conversation"] and quiet.labels == ["talking"]


def test_a_busy_engine_is_skipped_but_final_waits(client, session_factory):
    from sqlalchemy import text as sql

    from app.models import Observation

    rec = new_recording(client)
    with session_factory() as s:  # stored without running the engine
        s.add(
            Observation(
                recording_id=uuid.UUID(rec), t=1, duration=1, kind="speech", text="Hi", data={}
            )
        )
        s.commit()
    holder = session_factory()
    holder.execute(
        sql("SELECT pg_advisory_xact_lock(hashtext(:id))"), {"id": rec}
    )  # another run is busy
    with session_factory() as s:
        skipped = process_recording(s, uuid.UUID(rec), RuleLabeller(), Settings())
    assert skipped.opened == 0 and moments(client, rec) == []
    holder.rollback()  # the other run finishes
    holder.close()
    with session_factory() as s:
        done = process_recording(s, uuid.UUID(rec), RuleLabeller(), Settings(), final=True)
    assert (done.opened, len(done.closed)) == (1, 1)


class SwitchingModel:
    """First labels a moment into a new storyline, then into an existing one
    (what Claude did live while a moment was still open)."""

    name = "switching-model"

    def __init__(self, existing_id):
        self.existing_id = existing_id
        self.calls = 0

    def label(self, context: MomentContext) -> Labels:
        self.calls += 1
        choice = (
            StorylineChoice(new_title="Stray greeting")
            if self.calls == 1
            else StorylineChoice(existing_id=self.existing_id)
        )
        return Labels(title="t", summary="s", labels=[], score=0.1, storyline=choice)


def test_a_storyline_left_empty_by_relabelling_is_removed(client, session):
    earlier = new_recording(client)
    say(client, earlier, 1, "The camera project")
    client.post(f"/recordings/{earlier}/process?final=true")
    [main] = session.query(Storyline).all()

    rec = uuid.UUID(new_recording(client))
    model = SwitchingModel(main.id)
    from app.models import Observation

    session.add(Observation(recording_id=rec, t=1, duration=1, kind="speech", text="Hi", data={}))
    session.commit()
    process_recording(session, rec, model, Settings())  # open: new "Stray greeting"
    assert {s.title for s in session.query(Storyline).all()} == {main.title, "Stray greeting"}
    session.add(
        Observation(recording_id=rec, t=30, duration=1, kind="speech", text="More", data={})
    )
    session.commit()
    process_recording(session, rec, model, Settings())  # re-labelled into the main one
    session.expire_all()
    assert [s.title for s in session.query(Storyline).all()] == [main.title]


def test_moving_a_moment_removes_the_storyline_it_leaves_empty(client):
    jai = create_person(client, "Jainder")["id"]
    mia = create_person(client, "Mia")["id"]
    rec = new_recording(client)
    say(client, rec, 1, "Mine", jai)
    say(client, rec, 60, "Hers", mia)
    client.post(f"/recordings/{rec}/process?final=true")
    a, b = client.get("/storylines").json()
    moment = client.get(f"/storylines/{b['id']}").json()["moments"][0]
    client.patch(f"/moments/{moment['id']}", json={"storyline_id": a["id"]})
    assert [s["id"] for s in client.get("/storylines").json()] == [a["id"]]
