import uuid

from tests.helpers import create_person


def test_health(client):
    assert client.get("/health").json() == {"status": "ok"}


def test_create_and_get_person(client):
    person = create_person(client, "Jake")
    assert person["code"] == "P-000001"
    assert person["display_name"] == "Jake"
    assert person["redirected_from"] is None

    fetched = client.get(f"/people/{person['id']}").json()
    assert fetched["id"] == person["id"]
    assert fetched["code"] == "P-000001"


def test_codes_are_sequential(client):
    codes = [create_person(client, n)["code"] for n in ("A", "B", "C")]
    assert codes == ["P-000001", "P-000002", "P-000003"]


def test_rename_person(client):
    person = create_person(client, "Unknown #17")
    res = client.patch(f"/people/{person['id']}", json={"display_name": "Mia"})
    assert res.status_code == 200
    assert res.json()["display_name"] == "Mia"
    assert client.get(f"/people/{person['id']}").json()["display_name"] == "Mia"


def test_get_missing_person_is_404(client):
    res = client.get(f"/people/{uuid.uuid4()}")
    assert res.status_code == 404


def test_list_people(client):
    create_person(client, "Jake")
    create_person(client, "Mia")
    names = [p["display_name"] for p in client.get("/people").json()]
    assert names == ["Jake", "Mia"]
