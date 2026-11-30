import uuid
from datetime import UTC, datetime, timedelta

START = datetime(2026, 11, 30, 18, 0, tzinfo=UTC)


def test_show_and_recording_lifecycle(client):
    show = client.post("/shows", json={"name": "Villa Season 1"})
    assert show.status_code == 201
    show_id = show.json()["id"]

    rec = client.post(
        "/recordings",
        json={
            "show_id": show_id,
            "title": "Day 1",
            "device": "Pocket 3",
            "started_at": START.isoformat(),
        },
    )
    assert rec.status_code == 201
    rec_id = rec.json()["id"]
    assert rec.json()["ended_at"] is None

    ended = client.post(
        f"/recordings/{rec_id}/end", json={"ended_at": (START + timedelta(hours=2)).isoformat()}
    )
    assert ended.status_code == 200
    assert ended.json()["ended_at"] is not None

    listed = client.get("/recordings", params={"show_id": show_id}).json()
    assert [r["id"] for r in listed] == [rec_id]


def test_duplicate_show_name_conflicts(client):
    assert client.post("/shows", json={"name": "Villa"}).status_code == 201
    assert client.post("/shows", json={"name": "Villa"}).status_code == 409


def test_recording_for_missing_show_is_404(client):
    res = client.post(
        "/recordings", json={"show_id": str(uuid.uuid4()), "started_at": START.isoformat()}
    )
    assert res.status_code == 404


def test_recording_without_show(client):
    res = client.post("/recordings", json={"started_at": START.isoformat()})
    assert res.status_code == 201
    assert res.json()["show_id"] is None


def test_end_recording_validation(client):
    rec_id = client.post("/recordings", json={"started_at": START.isoformat()}).json()["id"]
    before = (START - timedelta(minutes=1)).isoformat()
    assert client.post(f"/recordings/{rec_id}/end", json={"ended_at": before}).status_code == 422

    after = (START + timedelta(minutes=1)).isoformat()
    assert client.post(f"/recordings/{rec_id}/end", json={"ended_at": after}).status_code == 200
    assert client.post(f"/recordings/{rec_id}/end", json={"ended_at": after}).status_code == 409
    assert (
        client.post(f"/recordings/{uuid.uuid4()}/end", json={"ended_at": after}).status_code == 404
    )
