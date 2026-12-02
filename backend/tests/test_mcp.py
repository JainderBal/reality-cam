"""The MCP server's tools, against the real API (through the test client)."""

import json
from datetime import UTC, datetime

import anyio
import httpx
import pytest
from mcp.server.mcpserver.exceptions import ToolError

from app.mcp_server import make_server
from tests.helpers import create_person
from tests.test_context import new_recording, say


@pytest.fixture
def tools(client):
    server = make_server(client)

    def call(_tool: str, **args):
        async def go():
            result = await server.call_tool(_tool, args)
            assert not result.is_error, result.content
            if result.structured_content is not None:  # lists come back wrapped
                return result.structured_content["result"]
            text = result.content[0].text  # dicts as JSON, sentences as text
            try:
                return json.loads(text)
            except ValueError:
                return text

        return anyio.run(go)

    return call


def filmed(client):
    jai = create_person(client, "Jainder")["id"]
    create_person(client, None)  # P-000002, unnamed
    rec = new_recording(client)
    say(client, rec, 1, "I want to study electrical engineering", jai)
    say(client, rec, 60, "Somebody should make dinner")
    client.post(f"/recordings/{rec}/process?final=true")
    return jai, rec


def test_all_tools_are_offered(client):
    names = {t.name for t in anyio.run(make_server(client).list_tools)}
    assert names == {
        "search_moments",
        "get_moment",
        "list_storylines",
        "get_storyline",
        "list_people",
        "rename_person",
        "merge_people",
        "update_moment",
        "update_storyline",
        "merge_storylines",
        "live_cameras",
        "follow_person",
        "camera",
    }


def test_search_by_words_and_by_person_name(client, tools):
    filmed(client)
    [hit] = tools("search_moments", query="engineering")
    assert hit["title"].startswith("I want to study")
    assert hit["people"] == ["Jainder"]
    assert "[" in hit["match"]
    assert hit["clip_url"] == f"http://testserver/moments/{hit['id']}/clip"
    assert len(tools("search_moments", person="jainder")) == 1  # names are case-insensitive


def test_reading_a_moment_and_storylines(client, tools):
    filmed(client)
    [hit] = tools("search_moments", query="dinner")
    moment = tools("get_moment", moment_id=hit["id"])
    assert moment["transcript"] == [
        {"t": 60.0, "speaker": None, "text": "Somebody should make dinner"}
    ]
    storylines = tools("list_storylines")
    assert len(storylines) == 2
    detail = tools("get_storyline", storyline_id=storylines[0]["id"])
    assert len(detail["moments"]) == 1


def test_naming_and_merging_people(client, tools):
    filmed(client)
    assert tools("rename_person", person="P-000002", name="Mia")["name"] == "Mia"
    assert [p["name"] for p in tools("list_people", query="mi")] == ["Mia"]
    merged = tools("merge_people", person="Mia", into="Jainder")
    assert merged["name"] == "Jainder"
    assert [p["name"] for p in tools("list_people")] == ["Jainder"]


def test_fixing_moments_and_storylines(client, tools):
    filmed(client)
    a, b = tools("list_storylines")
    [hit] = tools("search_moments", query="dinner")
    moved = tools("update_moment", moment_id=hit["id"], title="Dinner plans", storyline_id=a["id"])
    assert moved["title"] == "Dinner plans" and moved["storylines"][0]["id"] == a["id"]
    renamed = tools("update_storyline", storyline_id=a["id"], title="Evening", status="resolved")
    assert (renamed["title"], renamed["status"]) == ("Evening", "resolved")
    assert tools("list_storylines", status="resolved")[0]["title"] == "Evening"
    merged = tools("merge_storylines", storyline_id=b["id"], into_storyline_id=a["id"])
    assert merged["moments"] == 2


def test_camera_tools_reach_the_live_recording(client, tools):
    jai, rec = filmed(client)
    client.get(f"/recordings/{rec}/commands")  # the edge agent checks in: live
    assert tools("live_cameras")[0]["recording_id"] == rec
    tools("follow_person", person="Jainder")
    tools("camera", command="wide")
    sent = [c["command"] for c in client.get(f"/recordings/{rec}/commands").json()]
    assert sent == [f"follow person {jai}", "wide"]


def test_problems_come_back_as_readable_errors(client):
    _, rec = filmed(client)
    client.post(f"/recordings/{rec}/end", json={"ended_at": datetime.now(UTC).isoformat()})
    server = make_server(client)

    def error(_tool, **args) -> str:
        async def go():
            await server.call_tool(_tool, args)

        with pytest.raises(ToolError) as e:
            anyio.run(go)
        return str(e.value)

    assert "no person called 'Zed'" in error("follow_person", person="Zed")
    assert "no camera is running" in error("camera", command="wide")
    assert "nothing to change" in error("update_moment", moment_id="x")
    create_person(client, "Jai")
    assert "could be several people" in error("search_moments", person="ja")

    offline = make_server(httpx.Client(base_url="http://127.0.0.1:1"))

    async def go():
        await offline.call_tool("list_people", {})

    with pytest.raises(ToolError, match="not reachable"):
        anyio.run(go)
