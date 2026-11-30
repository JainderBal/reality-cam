from datetime import UTC, datetime, timedelta

from fastapi.testclient import TestClient

MODEL = "test-face-v1"


def create_person(client: TestClient, name: str) -> dict:
    res = client.post("/people", json={"display_name": name})
    assert res.status_code == 201, res.text
    return res.json()


def enroll(client: TestClient, person_id: str, **overrides) -> dict:
    body = {
        "consent_reference": "release-form-001",
        "consent_obtained_at": (datetime.now(UTC) - timedelta(days=1)).isoformat(),
    }
    body.update(overrides)
    res = client.post(f"/people/{person_id}/profile", json=body)
    assert res.status_code == 201, res.text
    return res.json()


def add_face(client: TestClient, person_id: str, vector: list[float], model: str = MODEL):
    return client.post(
        f"/people/{person_id}/embeddings",
        json={"kind": "face", "model_version": model, "vector": vector},
    )


def enrolled_person(client: TestClient, name: str, *vectors: list[float]) -> dict:
    person = create_person(client, name)
    enroll(client, person["id"])
    for v in vectors:
        res = add_face(client, person["id"], v)
        assert res.status_code == 201, res.text
    return person


def identify(client: TestClient, vector: list[float], model: str = MODEL) -> dict:
    res = client.post("/identify", json={"kind": "face", "model_version": model, "vector": vector})
    assert res.status_code == 200, res.text
    return res.json()
