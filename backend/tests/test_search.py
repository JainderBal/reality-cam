"""Finding moments by words and filters."""

from datetime import UTC, datetime, timedelta

from tests.helpers import create_person
from tests.test_context import new_recording, say


def search(client, **params) -> list[dict]:
    res = client.get("/search/moments", params=params)
    assert res.status_code == 200, res.text
    return res.json()


def titles(hits) -> list[str]:
    return [h["moment"]["title"] for h in hits]


def film(client):
    """Two recordings: Jainder on engineering, Mia on cooking, then both."""
    jai = create_person(client, "Jainder")["id"]
    mia = create_person(client, "Mia")["id"]
    first = new_recording(client)
    say(client, first, 1, "I want to study electrical engineering next year", jai)
    say(client, first, 60, "Tonight I am cooking pasta with garlic", mia)
    client.post(f"/recordings/{first}/process?final=true")
    second = new_recording(client)
    say(client, second, 1, "Engineering is harder than cooking", jai)
    say(client, second, 3, "Then let me cook for you", mia)
    client.post(f"/recordings/{second}/process?final=true")
    return jai, mia, first, second


def test_words_find_moments_with_stemming_and_snippets(client):
    film(client)
    hits = search(client, q="engineers")  # stems to "engineer"
    assert len(hits) == 2
    assert all(h["rank"] > 0 for h in hits)
    assert "[" in hits[0]["snippet"]  # the matching word is marked
    assert titles(search(client, q="pasta")) == ["Tonight I am cooking pasta with garlic"]


def test_phrases_and_exclusions(client):
    film(client)
    assert len(search(client, q='"electrical engineering"')) == 1
    assert len(search(client, q="engineering -cooking")) == 1


def test_names_are_searchable(client):
    film(client)
    assert len(search(client, q="Mia")) == 2


def test_filters(client):
    jai, mia, first, second = film(client)
    assert len(search(client, person_id=mia)) == 2
    assert len(search(client, person_id=jai, q="cooking")) == 1
    assert len(search(client, recording_id=second)) == 1
    assert len(search(client, label="conversation")) == 1  # the only one with two speakers
    storyline = client.get("/storylines").json()[0]["id"]
    assert all(
        storyline in [s["id"] for s in h["moment"]["storylines"]]
        for h in search(client, storyline_id=storyline)
    )
    future = (datetime.now(UTC) + timedelta(days=1)).isoformat()
    assert search(client, since=future) == []
    assert search(client, min_score=0.99) == []


def test_people_merged_into_someone_are_found_under_them(client):
    rec = new_recording(client)
    a = create_person(client, "Jainder")["id"]
    b = create_person(client, None)["id"]
    say(client, rec, 1, "Before anyone named me", b)
    client.post(f"/recordings/{rec}/process?final=true")
    client.post(f"/people/{b}/merge", json={"into_id": a})
    assert len(search(client, person_id=a)) == 1


def test_no_words_lists_the_best_first(client):
    film(client)
    scores = [h["moment"]["score"] for h in search(client)]
    assert scores == sorted(scores, reverse=True)


def test_a_corrected_moment_is_kept_and_searchable(client):
    rec = new_recording(client)
    say(client, rec, 1, "We should open a cafe")
    [hit] = search(client, q="cafe")
    moment_id = hit["moment"]["id"]
    res = client.patch(
        f"/moments/{moment_id}",
        json={
            "title": "The cafe plan",
            "labels": ["Plan"],
            "score": 0.9,
            "new_storyline_title": "Opening a cafe",
        },
    )
    assert res.status_code == 200, res.text
    m = res.json()
    assert (m["title"], m["labels"], m["score"], m["edited"]) == (
        "The cafe plan",
        ["plan"],
        0.9,
        True,
    )
    assert m["storylines"][0]["title"] == "Opening a cafe"
    assert titles(search(client, label="plan")) == ["The cafe plan"]
    assert len(search(client, q="cafe")) == 1

    say(client, rec, 5, "with good coffee")  # more speech in the same moment
    client.post(f"/recordings/{rec}/process?final=true")
    m = client.get(f"/moments/{moment_id}").json()
    assert m["title"] == "The cafe plan"  # not re-labelled over the correction


def test_storylines_can_be_renamed_resolved_and_merged(client):
    jai = create_person(client, "Jainder")["id"]
    mia = create_person(client, "Mia")["id"]
    rec = new_recording(client)
    say(client, rec, 1, "My camera project", jai)
    say(client, rec, 60, "Your camera project", mia)
    client.post(f"/recordings/{rec}/process?final=true")
    a, b = client.get("/storylines").json()

    res = client.patch(f"/storylines/{a['id']}", json={"title": "The camera", "status": "resolved"})
    assert (res.json()["title"], res.json()["status"]) == ("The camera", "resolved")

    res = client.post(f"/storylines/{b['id']}/merge", json={"into_id": a["id"]})
    assert res.status_code == 200, res.text
    merged = res.json()
    assert merged["moment_count"] == 2 and merged["status"] == "open"  # an open thread reopens it
    assert client.get(f"/storylines/{b['id']}").status_code == 404
    assert client.post(f"/storylines/{a['id']}/merge", json={"into_id": a["id"]}).status_code == 422
