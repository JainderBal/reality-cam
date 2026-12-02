"""MCP server for reality-cam: lets an agent (e.g. Claude) search what was
filmed, read and fix moments, storylines and people, and steer a live camera.

A thin layer over the backend's HTTP API (it doesn't touch the database), so
it runs as its own process next to the backend:

    python -m app.mcp_server            # stdio; backend at RC_BACKEND_URL

People can be named by name ("Jainder"), code ("P-000001") or ID.
"""

import os
import re
import uuid
from typing import Any

import httpx
from mcp.server.mcpserver import MCPServer
from mcp.server.mcpserver.exceptions import ToolError as SDKToolError

INSTRUCTIONS = """\
reality-cam records unscripted footage with an automatic camera and organises it:
- a *moment* is a conversation (title, summary, labels, 0-1 score, transcript, clip);
- a *storyline* is a thread running across moments, recordings and days;
- *people* have permanent IDs; unnamed ones show as codes like P-000003.
Search before answering questions about what happened. Each moment has a clip
URL for its video. Use the camera tools only when asked to point or follow.
"""

CODE = re.compile(r"^P-\d{6}$", re.IGNORECASE)


class ToolError(SDKToolError):
    """A problem the agent should read and fix: its message reaches the model
    (any other exception is reported only as a generic failure)."""


def make_server(http: httpx.Client) -> MCPServer:
    """The MCP server, talking to the backend through ``http``."""
    server = MCPServer(name="reality-cam", instructions=INSTRUCTIONS)
    base = str(http.base_url).rstrip("/")

    def call(method: str, path: str, **kwargs) -> Any:
        try:
            res = http.request(method, path, **kwargs)
        except httpx.HTTPError as e:
            raise ToolError(f"the reality-cam backend at {base} is not reachable: {e}") from e
        if res.status_code >= 400:
            try:
                detail = res.json().get("detail")
            except ValueError:
                detail = res.text
            raise ToolError(f"{method} {path} failed ({res.status_code}): {detail}")
        return res.json() if res.content else None

    def person_id(person: str) -> str:
        """A person by ID, code or name (exact first, then partial)."""
        person = person.strip()
        try:
            return str(uuid.UUID(person))
        except ValueError:
            pass
        people = call("GET", "/people", params={"limit": 500})
        if CODE.match(person):
            matches = [p for p in people if p["code"].lower() == person.lower()]
        else:
            name = person.lower()
            matches = [p for p in people if (p["display_name"] or "").lower() == name]
            if not matches:
                matches = [p for p in people if name in (p["display_name"] or "").lower()]
        if len(matches) == 1:
            return matches[0]["id"]
        if not matches:
            raise ToolError(f"no person called {person!r}; use list_people to see who exists")
        options = ", ".join(f"{p['display_name'] or p['code']} ({p['id']})" for p in matches)
        raise ToolError(f"{person!r} could be several people: {options}")

    def brief(m: dict) -> dict:
        return {
            "id": m["id"],
            "title": m["title"],
            "summary": m["summary"],
            "labels": m["labels"],
            "score": m["score"],
            "status": m["status"],
            "recording_id": m["recording_id"],
            "start_seconds": round(m["start_t"], 1),
            "end_seconds": round(m["end_t"], 1),
            "people": [p["name"] or p["code"] for p in m["people"]],
            "storylines": [{"id": s["id"], "title": s["title"]} for s in m["storylines"]],
            "clip_url": base + m["clip_url"],
        }

    def live_recording(recording_id: str | None) -> str:
        if recording_id:
            return recording_id
        live = call("GET", "/recordings/live")
        if not live:
            raise ToolError("no camera is running right now")
        return live[0]["id"]

    # --- finding things --------------------------------------------------------

    @server.tool()
    def search_moments(
        query: str = "",
        person: str | None = None,
        label: str | None = None,
        storyline_id: str | None = None,
        min_score: float = 0,
        since: str | None = None,
        limit: int = 10,
    ) -> list[dict]:
        """Find moments by words (matched against titles, summaries, labels,
        transcripts and names; supports "exact phrases" and -excluded words)
        and/or filters: a person (name, code or ID), a label, a storyline,
        a minimum score (0-1) and an ISO date/time to search from. With no
        words, returns the highest-scored moments first."""
        params: dict[str, Any] = {"limit": max(1, min(limit, 50))}
        if query.strip():
            params["q"] = query
        if person:
            params["person_id"] = person_id(person)
        for key, value in (("label", label), ("storyline_id", storyline_id), ("since", since)):
            if value:
                params[key] = value
        if min_score:
            params["min_score"] = min_score
        hits = call("GET", "/search/moments", params=params)
        return [{**brief(h["moment"]), "match": h["snippet"]} for h in hits]

    @server.tool()
    def get_moment(moment_id: str) -> dict:
        """A moment in full: summary, people, storylines, clip URL and the
        transcript (who said what, seconds into the recording)."""
        m = call("GET", f"/moments/{moment_id}")
        return {
            **brief(m),
            "transcript": [
                {"t": round(line["t"], 1), "speaker": line["speaker"], "text": line["text"]}
                for line in m["transcript"] or []
            ],
        }

    @server.tool()
    def list_storylines(status: str = "open") -> list[dict]:
        """Storylines (threads across moments and days), most recently active
        first. status: "open", "resolved" or "all"."""
        storylines = call("GET", "/storylines")
        return [
            {
                "id": s["id"],
                "title": s["title"],
                "summary": s["summary"],
                "status": s["status"],
                "moments": s["moment_count"],
                "people": [p["name"] or p["code"] for p in s["people"]],
            }
            for s in storylines
            if status == "all" or s["status"] == status
        ]

    @server.tool()
    def get_storyline(storyline_id: str) -> dict:
        """A storyline with all its moments, oldest first."""
        s = call("GET", f"/storylines/{storyline_id}")
        return {
            "id": s["id"],
            "title": s["title"],
            "summary": s["summary"],
            "status": s["status"],
            "people": [p["name"] or p["code"] for p in s["people"]],
            "moments": [brief(m) for m in s["moments"] or []],
        }

    @server.tool()
    def list_people(query: str = "") -> list[dict]:
        """Everyone the system knows (unnamed people have codes like
        P-000003), optionally filtered by part of a name or code."""
        q = query.strip().lower()
        return [
            {"id": p["id"], "code": p["code"], "name": p["display_name"]}
            for p in call("GET", "/people", params={"limit": 500})
            if not q or q in (p["display_name"] or "").lower() or q in p["code"].lower()
        ]

    # --- fixing things ----------------------------------------------------------

    @server.tool()
    def rename_person(person: str, name: str) -> dict:
        """Give a person (name, code or ID) a name, e.g. name an unnamed P-000003."""
        p = call("PATCH", f"/people/{person_id(person)}", json={"display_name": name})
        return {"id": p["id"], "code": p["code"], "name": p["display_name"]}

    @server.tool()
    def merge_people(person: str, into: str) -> dict:
        """Two entries are the same person: merge `person` into `into`. The
        old ID keeps working and points at the survivor."""
        p = call("POST", f"/people/{person_id(person)}/merge", json={"into_id": person_id(into)})
        return {"id": p["id"], "code": p["code"], "name": p["display_name"]}

    @server.tool()
    def update_moment(
        moment_id: str,
        title: str | None = None,
        summary: str | None = None,
        labels: list[str] | None = None,
        score: float | None = None,
        storyline_id: str | None = None,
        new_storyline_title: str | None = None,
    ) -> dict:
        """Correct a moment, or move it to a storyline (an existing one by ID,
        or a new one by title). Corrected moments are not re-labelled."""
        body = {
            k: v
            for k, v in {
                "title": title,
                "summary": summary,
                "labels": labels,
                "score": score,
                "storyline_id": storyline_id,
                "new_storyline_title": new_storyline_title,
            }.items()
            if v is not None
        }
        if not body:
            raise ToolError("nothing to change")
        return brief(call("PATCH", f"/moments/{moment_id}", json=body))

    @server.tool()
    def update_storyline(
        storyline_id: str,
        title: str | None = None,
        summary: str | None = None,
        status: str | None = None,
    ) -> dict:
        """Rename a storyline, rewrite its summary, or mark it "resolved" / "open"."""
        body = {
            k: v for k, v in {"title": title, "summary": summary, "status": status}.items() if v
        }
        s = call("PATCH", f"/storylines/{storyline_id}", json=body)
        return {"id": s["id"], "title": s["title"], "summary": s["summary"], "status": s["status"]}

    @server.tool()
    def merge_storylines(storyline_id: str, into_storyline_id: str) -> dict:
        """Two storylines are the same thread: move all moments of the first
        into the second and delete the first."""
        s = call("POST", f"/storylines/{storyline_id}/merge", json={"into_id": into_storyline_id})
        return {"id": s["id"], "title": s["title"], "moments": s["moment_count"]}

    # --- the camera ---------------------------------------------------------------

    @server.tool()
    def live_cameras() -> list[dict]:
        """Cameras recording right now."""
        return [
            {"recording_id": r["id"], "title": r["title"], "camera": r["device"]}
            for r in call("GET", "/recordings/live")
        ]

    @server.tool()
    def follow_person(person: str, recording_id: str | None = None) -> str:
        """Point the live camera at a person (name, code or ID) and keep
        following them; if they're not in view it looks around the room first."""
        pid = person_id(person)
        rec = live_recording(recording_id)
        call("POST", f"/recordings/{rec}/commands", json={"command": f"follow person {pid}"})
        return f"Camera told to follow {person}."

    @server.tool()
    def camera(command: str, recording_id: str | None = None) -> str:
        """Send the live camera a command: "auto" (follow whoever is most
        interesting), "find" (look around the room for people), "hold" (stop
        moving), "wide" (frame everyone), "goto <name>" (a saved position such
        as "goto door"), "save <name>", or "room <home>" (watch the room from
        a saved position)."""
        rec = live_recording(recording_id)
        sent = call("POST", f"/recordings/{rec}/commands", json={"command": command})
        return f"Camera command sent: {sent['command']}."

    return server


def main() -> None:
    url = os.environ.get("RC_BACKEND_URL", "http://127.0.0.1:8000")
    with httpx.Client(base_url=url, timeout=30) as http:
        make_server(http).run("stdio")


if __name__ == "__main__":
    main()
