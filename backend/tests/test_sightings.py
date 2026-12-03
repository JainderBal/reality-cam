"""Sightings: recognise faces or create unnamed people to name later."""

import base64
import uuid

import pytest

from app.config import Settings
from app.models import RecognitionProfile, ReferenceSample

JPEG = b"\xff\xd8\xff\xe0fake-jpeg-body\xff\xd9"
JAKE = [1.0, 0.0, 0.0, 0.0]
MIA = [0.0, 1.0, 0.0, 0.0]


@pytest.fixture
def settings(tmp_path) -> Settings:
    return Settings(
        match_known_distance=0.35,
        match_uncertain_distance=0.5,
        match_min_margin=0.05,
        media_dir=str(tmp_path / "media"),
        learn_min_distance=0.02,
        max_samples_per_person=3,
    )


def sight(client, vector, jpeg=JPEG, model="test-print-v1"):
    body = {"model_version": model, "vector": vector}
    if jpeg is not None:
        body["face_jpeg_base64"] = base64.b64encode(jpeg).decode()
    res = client.post("/sightings", json=body)
    assert res.status_code == 200, res.text
    return res.json()


def test_first_sighting_creates_unnamed_person(client):
    first = sight(client, JAKE)
    assert first["status"] == "new"
    assert first["display_name"] is None
    assert first["code"] == "P-000001"
    faces = client.get(f"/people/{first['person_id']}/faces").json()
    assert len(faces) == 1
    image = client.get(faces[0]["url"])
    assert image.status_code == 200
    assert image.content == JPEG


def test_same_face_is_recognised_again(client):
    first = sight(client, JAKE)
    again = sight(client, [0.99, 0.05, 0.0, 0.0])
    assert again["status"] == "known"
    assert again["person_id"] == first["person_id"]


def test_different_face_is_a_new_person(client):
    jake = sight(client, JAKE)
    mia = sight(client, MIA)
    assert mia["status"] == "new"
    assert mia["person_id"] != jake["person_id"]
    assert mia["code"] == "P-000002"


def test_naming_later_carries_through(client):
    first = sight(client, JAKE)
    client.patch(f"/people/{first['person_id']}", json={"display_name": "Jake"})
    assert sight(client, JAKE)["display_name"] == "Jake"


def test_merging_two_unnamed_people(client):
    a = sight(client, JAKE)
    b = sight(client, [0.0, 0.0, 1.0, 0.0])  # same person, unrecognised angle
    client.post(f"/people/{b['person_id']}/merge", json={"into_id": a["person_id"]})
    again = sight(client, [0.0, 0.0, 1.0, 0.0])
    assert again["person_id"] == a["person_id"]
    assert len(client.get(f"/people/{a['person_id']}/faces").json()) >= 2


def test_learns_new_angles_up_to_a_limit(client, session):
    first = sight(client, JAKE)
    learned = [
        sight(client, v)["learned"]
        for v in ([0.97, 0.24, 0, 0], [0.95, 0, 0.31, 0], [0.96, 0, 0, 0.28])
    ]
    # max_samples_per_person=3: two more are learned, then it stops.
    assert learned == [True, True, False]
    count = (
        session.query(ReferenceSample)
        .join(RecognitionProfile, ReferenceSample.profile_id == RecognitionProfile.id)
        .filter(RecognitionProfile.person_id == uuid.UUID(first["person_id"]))
        .count()
    )
    assert count == 3


def test_nearly_identical_sighting_is_not_stored(client):
    sight(client, JAKE)
    assert sight(client, [1.0, 0.001, 0.0, 0.0])["learned"] is False


def test_sighting_without_picture_still_works(client):
    first = sight(client, JAKE, jpeg=None)
    assert first["status"] == "new"
    assert client.get(f"/people/{first['person_id']}/faces").json() == []


def test_rejects_bad_pictures(client):
    for bad in ("not base64!!", base64.b64encode(b"GIF89a").decode()):
        res = client.post(
            "/sightings", json={"model_version": "m", "vector": JAKE, "face_jpeg_base64": bad}
        )
        assert res.status_code == 422


def test_face_paths_cannot_escape_media_dir(client, session):
    first = sight(client, JAKE)
    sample = session.query(ReferenceSample).first()
    sample.storage_uri = "../../etc/passwd"
    session.commit()
    assert client.get(f"/faces/{sample.id}").status_code == 404
    assert client.get(f"/faces/{uuid.uuid4()}").status_code == 404
    assert first["status"] == "new"


def test_review_app_is_served_and_old_links_still_work(client):
    res = client.get("/app")
    assert res.status_code == 200
    assert "<title>reality-cam</title>" in res.text
    assert client.get("/review", follow_redirects=False).headers["location"] == "/app#people"
    assert client.get("/", follow_redirects=False).headers["location"] == "/app"
