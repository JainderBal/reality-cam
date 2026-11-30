"""Merging duplicate people keeps every old ID resolving to the survivor."""

import uuid

from sqlalchemy import select

from app.models import Person, ProfileStatus, RecognitionProfile
from tests.helpers import create_person, enroll, enrolled_person, identify

JAKE = [1.0, 0.0, 0.0, 0.0]
JAKE_OTHER_LOOK = [0.0, 0.0, 0.0, 1.0]


def merge(client, source_id, into_id):
    return client.post(f"/people/{source_id}/merge", json={"into_id": into_id})


def test_merge_redirects_old_id(client):
    jake = enrolled_person(client, "Jake", JAKE)
    dup = enrolled_person(client, "Unknown #4", JAKE_OTHER_LOOK)

    res = merge(client, dup["id"], jake["id"])
    assert res.status_code == 200
    assert res.json()["id"] == jake["id"]

    fetched = client.get(f"/people/{dup['id']}").json()
    assert fetched["id"] == jake["id"]
    assert fetched["display_name"] == "Jake"
    assert fetched["redirected_from"] == dup["id"]


def test_merged_samples_match_survivor(client):
    jake = enrolled_person(client, "Jake", JAKE)
    dup = enrolled_person(client, "Unknown #4", JAKE_OTHER_LOOK)
    merge(client, dup["id"], jake["id"])

    for vector in (JAKE, JAKE_OTHER_LOOK):
        result = identify(client, vector)
        assert result["status"] == "known"
        assert result["person_id"] == jake["id"]


def test_merge_keeps_consent_audit_record(client, session):
    jake = enrolled_person(client, "Jake", JAKE)
    dup = enrolled_person(client, "Unknown #4", JAKE_OTHER_LOOK)
    merge(client, dup["id"], jake["id"])

    profiles = session.scalars(
        select(RecognitionProfile).where(RecognitionProfile.person_id == uuid.UUID(jake["id"]))
    ).all()
    statuses = sorted(p.status.value for p in profiles)
    assert statuses == ["active", "merged"]
    merged = next(p for p in profiles if p.status == ProfileStatus.merged)
    assert merged.consent_reference == "release-form-001"
    assert merged.embeddings == []


def test_merge_moves_profile_when_target_has_none(client):
    jake = create_person(client, "Jake")  # never enrolled
    dup = enrolled_person(client, "Unknown #4", JAKE)
    merge(client, dup["id"], jake["id"])

    result = identify(client, JAKE)
    assert result["status"] == "known"
    assert result["person_id"] == jake["id"]


def test_survivor_can_still_add_samples_after_merge(client):
    jake = enrolled_person(client, "Jake", JAKE)
    dup = enrolled_person(client, "Unknown #4", JAKE_OTHER_LOOK)
    merge(client, dup["id"], jake["id"])
    res = client.post(
        f"/people/{dup['id']}/embeddings",  # old ID still works
        json={"kind": "face", "model_version": "test-face-v1", "vector": [0.0, 1.0, 0.0, 0.0]},
    )
    assert res.status_code == 201


def test_merged_people_hidden_from_list(client):
    jake = create_person(client, "Jake")
    dup = create_person(client, "Unknown #4")
    merge(client, dup["id"], jake["id"])
    assert [p["id"] for p in client.get("/people").json()] == [jake["id"]]


def test_merge_chains_resolve_to_final_survivor(client):
    a = create_person(client, "A")
    b = create_person(client, "B")
    c = create_person(client, "C")
    merge(client, a["id"], b["id"])
    merge(client, b["id"], c["id"])
    assert client.get(f"/people/{a['id']}").json()["id"] == c["id"]
    assert client.get(f"/people/{b['id']}").json()["id"] == c["id"]


def test_merge_flattens_redirects(client, session):
    """Redirects always point straight at the survivor, so chains stay one hop."""
    a = create_person(client, "A")
    b = create_person(client, "B")
    c = create_person(client, "C")
    merge(client, a["id"], b["id"])
    merge(client, b["id"], c["id"])
    stored = session.get(Person, uuid.UUID(a["id"]))
    assert stored.merged_into_id == uuid.UUID(c["id"])


def test_cannot_merge_into_self(client):
    jake = create_person(client, "Jake")
    assert merge(client, jake["id"], jake["id"]).status_code == 422


def test_cannot_remerge_already_merged(client):
    jake = create_person(client, "Jake")
    dup = create_person(client, "Unknown #4")
    merge(client, dup["id"], jake["id"])
    # dup now resolves to jake, so this is a self-merge.
    assert merge(client, dup["id"], jake["id"]).status_code == 422


def test_merge_keeps_revoked_history(client):
    jake = enrolled_person(client, "Jake", JAKE)
    dup = create_person(client, "Unknown #4")
    enroll(client, dup["id"])
    client.post(f"/people/{dup['id']}/revoke-biometrics")
    assert merge(client, dup["id"], jake["id"]).status_code == 200
    assert identify(client, JAKE)["person_id"] == jake["id"]
