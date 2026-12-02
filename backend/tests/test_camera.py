"""Camera commands queued for a live recording's edge agent."""

import uuid
from datetime import UTC, datetime, timedelta

from app.models import Recording
from tests.helpers import create_person
from tests.test_context import new_recording


def poll(client, rec, after=0) -> list[dict]:
    res = client.get(f"/recordings/{rec}/commands", params={"after": after})
    assert res.status_code == 200, res.text
    return res.json()


def send(client, rec, command):
    return client.post(f"/recordings/{rec}/commands", json={"command": command})


def test_commands_reach_the_edge_agent_in_order(client):
    rec = new_recording(client)
    poll(client, rec)  # the edge agent checks in: now live
    assert [r["id"] for r in client.get("/recordings/live").json()] == [rec]
    assert send(client, rec, "  Wide ").status_code == 201
    jai = create_person(client, "Jainder")["id"]
    assert send(client, rec, f"follow person {jai}").status_code == 201
    got = poll(client, rec)
    assert [c["command"] for c in got] == ["wide", f"follow person {jai}"]
    assert all(c["delivered_at"] for c in got)
    assert poll(client, rec, after=got[-1]["id"]) == []


def test_bad_commands_are_refused(client):
    rec = new_recording(client)
    poll(client, rec)
    assert send(client, rec, "dance").status_code == 422
    assert send(client, rec, "follow 0").status_code == 422
    assert send(client, rec, f"follow person {uuid.uuid4()}").status_code == 404


def test_only_a_running_camera_takes_commands(client, session):
    rec = new_recording(client)
    assert send(client, rec, "wide").status_code == 409  # never checked in
    poll(client, rec)
    recording = session.get(Recording, uuid.UUID(rec))
    recording.last_seen_at = datetime.now(UTC) - timedelta(minutes=5)  # agent went quiet
    session.commit()
    assert send(client, rec, "wide").status_code == 409
    assert client.get("/recordings/live").json() == []
    poll(client, rec)
    client.post(f"/recordings/{rec}/end", json={"ended_at": datetime.now(UTC).isoformat()})
    assert send(client, rec, "wide").status_code == 409


def test_observations_also_count_as_alive(client):
    rec = new_recording(client)
    client.post(f"/recordings/{rec}/observations", json={"observations": []})
    assert send(client, rec, "hold").status_code == 201
