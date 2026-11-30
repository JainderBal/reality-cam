"""Matching, enrollment, revocation and expiry of biometric profiles."""

import uuid
from datetime import UTC, datetime, timedelta

from sqlalchemy import update

from app.models import RecognitionProfile
from tests.helpers import MODEL, add_face, create_person, enroll, enrolled_person, identify

JAKE = [1.0, 0.0, 0.0, 0.0]
MIA = [0.0, 1.0, 0.0, 0.0]


def test_known_match(client):
    jake = enrolled_person(client, "Jake", JAKE)
    enrolled_person(client, "Mia", MIA)

    result = identify(client, [0.95, 0.31, 0.0, 0.0])  # ~0.05 from Jake

    assert result["status"] == "known"
    assert result["person_id"] == jake["id"]
    assert result["code"] == jake["code"]
    assert result["display_name"] == "Jake"
    assert result["distance"] < 0.1
    assert [c["display_name"] for c in result["candidates"]] == ["Jake", "Mia"]


def test_unknown_face(client):
    enrolled_person(client, "Jake", JAKE)
    result = identify(client, [0.0, 0.0, 1.0, 0.0])
    assert result["status"] == "unknown"
    assert result["person_id"] is None


def test_empty_registry_is_unknown(client):
    result = identify(client, JAKE)
    assert result == {
        "status": "unknown",
        "person_id": None,
        "code": None,
        "display_name": None,
        "distance": None,
        "candidates": [],
    }


def test_far_but_plausible_match_is_uncertain(client):
    jake = enrolled_person(client, "Jake", JAKE)
    result = identify(client, [0.58, 0.0, 0.8146, 0.0])  # ~0.42 from Jake
    assert result["status"] == "uncertain"
    assert result["person_id"] == jake["id"]


def test_lookalikes_are_uncertain(client):
    jake = enrolled_person(client, "Jake", JAKE)
    enrolled_person(client, "Lookalike", [0.98, 0.2, 0.0, 0.0])
    result = identify(client, [0.995, 0.1, 0.0, 0.0])  # close to both
    assert result["status"] == "uncertain"
    assert result["person_id"] in {jake["id"], result["candidates"][0]["person_id"]}
    assert len(result["candidates"]) == 2


def test_gallery_matches_any_look(client):
    """A person with several samples (e.g. glasses / no glasses) matches either."""
    jake = enrolled_person(client, "Jake", JAKE, [0.0, 0.0, 0.0, 1.0])
    enrolled_person(client, "Mia", MIA)
    result = identify(client, [0.05, 0.0, 0.0, 0.99])
    assert result["status"] == "known"
    assert result["person_id"] == jake["id"]


def test_matching_is_isolated_per_model(client):
    enrolled_person(client, "Jake", JAKE)
    assert identify(client, JAKE, model="another-model")["status"] == "unknown"


def test_dimension_mismatch_rejected(client):
    jake = enrolled_person(client, "Jake", JAKE)
    res = add_face(client, jake["id"], [1.0, 0.0, 0.0])
    assert res.status_code == 422
    assert "4-dim" in res.json()["detail"]


def test_zero_vector_rejected(client):
    jake = enrolled_person(client, "Jake", JAKE)
    assert add_face(client, jake["id"], [0.0, 0.0, 0.0, 0.0]).status_code == 422
    res = client.post(
        "/identify", json={"kind": "face", "model_version": MODEL, "vector": [0, 0, 0, 0]}
    )
    assert res.status_code == 422


def test_embedding_requires_enrollment(client):
    person = create_person(client, "Jake")
    res = add_face(client, person["id"], JAKE)
    assert res.status_code == 409
    assert "enroll first" in res.json()["detail"]


def test_embedding_for_missing_person_is_404(client):
    assert add_face(client, str(uuid.uuid4()), JAKE).status_code == 404


def test_cannot_enroll_twice(client):
    person = create_person(client, "Jake")
    enroll(client, person["id"])
    res = client.post(
        f"/people/{person['id']}/profile",
        json={"consent_reference": "x", "consent_obtained_at": datetime.now(UTC).isoformat()},
    )
    assert res.status_code == 409


def test_enroll_validates_expiry(client):
    person = create_person(client, "Jake")
    now = datetime.now(UTC)
    res = client.post(
        f"/people/{person['id']}/profile",
        json={
            "consent_reference": "x",
            "consent_obtained_at": now.isoformat(),
            "expires_at": (now - timedelta(days=1)).isoformat(),
        },
    )
    assert res.status_code == 422


def test_enroll_requires_timezone(client):
    person = create_person(client, "Jake")
    res = client.post(
        f"/people/{person['id']}/profile",
        json={"consent_reference": "x", "consent_obtained_at": "2026-01-01T00:00:00"},
    )
    assert res.status_code == 422


def test_expired_profile_stops_matching(client, session):
    jake = enrolled_person(client, "Jake", JAKE)
    assert identify(client, JAKE)["status"] == "known"

    session.execute(
        update(RecognitionProfile)
        .where(RecognitionProfile.person_id == uuid.UUID(jake["id"]))
        .values(expires_at=datetime.now(UTC) - timedelta(seconds=1))
    )
    session.commit()

    assert identify(client, JAKE)["status"] == "unknown"
    res = add_face(client, jake["id"], JAKE)
    assert res.status_code == 409
    assert "expired" in res.json()["detail"]


def test_revoke_deletes_biometrics_but_keeps_person(client):
    jake = enrolled_person(client, "Jake", JAKE, [0.9, 0.1, 0.0, 0.0])

    res = client.post(f"/people/{jake['id']}/revoke-biometrics")
    assert res.status_code == 200
    assert res.json() == {"embeddings_deleted": 2}

    assert identify(client, JAKE)["status"] == "unknown"
    assert client.get(f"/people/{jake['id']}").json()["display_name"] == "Jake"
    assert add_face(client, jake["id"], JAKE).status_code == 409


def test_reenroll_reattaches_to_same_person(client):
    jake = enrolled_person(client, "Jake", JAKE)
    client.post(f"/people/{jake['id']}/revoke-biometrics")

    enroll(client, jake["id"], consent_reference="release-form-season-2")
    assert add_face(client, jake["id"], JAKE).status_code == 201

    result = identify(client, JAKE)
    assert result["status"] == "known"
    assert result["person_id"] == jake["id"]
    assert result["code"] == jake["code"]


def test_reference_sample_is_recorded(client):
    jake = create_person(client, "Jake")
    enroll(client, jake["id"])
    res = client.post(
        f"/people/{jake['id']}/embeddings",
        json={
            "kind": "face",
            "model_version": MODEL,
            "vector": JAKE,
            "storage_uri": "s3://samples/jake-001.jpg",
            "confirmed_by_human": True,
        },
    )
    assert res.status_code == 201
    assert res.json()["dim"] == 4
