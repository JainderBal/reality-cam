"""Labelling with Claude (CLI or API), checked with fakes: no real calls."""

import json
import subprocess
import uuid
from types import SimpleNamespace

import anthropic
import httpx

from app.api.context import get_labeller
from app.claude import SCHEMA, ClaudeApiLabeller, ClaudeCliLabeller, describe
from app.config import Settings
from app.context import Line, MomentContext, RuleLabeller, StorylineBrief

STORY = uuid.uuid4()


def context() -> MomentContext:
    return MomentContext(
        lines=[Line(1.0, "Jainder", "The camera finally follows me")],
        people=["Jainder"],
        still_open=False,
        storylines=[
            StorylineBrief(STORY, "Building the camera", "Jainder builds a camera.", ["Jainder"])
        ],
    )


ANSWER = {
    "title": "Camera follows Jainder",
    "summary": "The tracking works.",
    "labels": ["Milestone", "tech"],
    "score": 0.7,
    "storyline_action": "continue",
    "storyline_id": str(STORY),
    "storyline_title": "",
    "storyline_summary": "Jainder builds a camera; now it follows him.",
    "storyline_resolved": False,
}


def cli_reply(payload: dict) -> SimpleNamespace:
    calls = []

    def runner(cmd, prompt, timeout, env):
        calls.append((cmd, prompt, env))
        return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps(payload), stderr="")

    return SimpleNamespace(runner=runner, calls=calls)


def test_cli_labels_and_continues_the_storyline():
    fake = cli_reply({"is_error": False, "structured_output": ANSWER})
    labels = ClaudeCliLabeller(runner=fake.runner).label(context())
    assert (labels.title, labels.labels, labels.score) == (
        "Camera follows Jainder",
        ["milestone", "tech"],
        0.7,
    )
    assert labels.storyline.existing_id == STORY
    assert labels.storyline.summary.startswith("Jainder builds")
    assert labels.labelled_by is None

    cmd, prompt, _ = fake.calls[0]
    assert cmd[:2] == ["claude", "-p"]
    assert cmd[cmd.index("--tools") + 1] == ""  # no tools
    assert json.loads(cmd[cmd.index("--json-schema") + 1]) == SCHEMA
    assert "The camera finally follows me" in prompt and str(STORY) in prompt


def test_cli_unknown_storyline_id_starts_a_new_one():
    answer = {
        **ANSWER,
        "storyline_id": "made-up",
        "storyline_action": "continue",
        "storyline_title": "New arc",
    }
    fake = cli_reply({"is_error": False, "structured_output": answer})
    labels = ClaudeCliLabeller(runner=fake.runner).label(context())
    assert labels.storyline.existing_id is None and labels.storyline.new_title == "New arc"


def test_cli_failure_falls_back_to_rules():
    fake = cli_reply({"is_error": True, "result": "Failed to authenticate"})
    labels = ClaudeCliLabeller(runner=fake.runner).label(context())
    assert labels.labelled_by == "rules"
    assert labels.title == "The camera finally follows me"

    def times_out(cmd, prompt, timeout, env):
        raise subprocess.TimeoutExpired(cmd, timeout)

    assert ClaudeCliLabeller(runner=times_out).label(context()).labelled_by == "rules"


class FakeMessages:
    def __init__(self, response=None, error=None):
        self.response, self.error, self.kwargs = response, error, None

    def create(self, **kwargs):
        self.kwargs = kwargs
        if self.error:
            raise self.error
        return self.response


def fake_client(messages: FakeMessages):
    return SimpleNamespace(beta=SimpleNamespace(messages=messages))


def test_api_labels_with_structured_output_and_fallbacks():
    response = SimpleNamespace(
        stop_reason="end_turn", content=[SimpleNamespace(type="text", text=json.dumps(ANSWER))]
    )
    messages = FakeMessages(response)
    labels = ClaudeApiLabeller("key", client=fake_client(messages)).label(context())
    assert labels.title == "Camera follows Jainder" and labels.storyline.existing_id == STORY
    sent = messages.kwargs
    assert sent["model"] == "claude-opus-5-5"
    assert sent["fallbacks"] == "default" and sent["betas"] == ["server-side-fallback-2026-07-01"]
    assert sent["output_config"]["format"] == {"type": "json_schema", "schema": SCHEMA}


def test_api_refusal_or_error_falls_back_to_rules():
    refused = SimpleNamespace(stop_reason="refusal", content=[])
    assert (
        ClaudeApiLabeller("key", client=fake_client(FakeMessages(refused)))
        .label(context())
        .labelled_by
        == "rules"
    )
    error = anthropic.APIConnectionError(request=httpx.Request("POST", "https://api.anthropic.com"))
    labeller = ClaudeApiLabeller("key", client=fake_client(FakeMessages(error=error)))
    assert labeller.label(context()).labelled_by == "rules"


def test_which_labeller_is_used(monkeypatch):
    monkeypatch.setattr("shutil.which", lambda name: "/usr/local/bin/claude")
    assert isinstance(get_labeller(Settings(anthropic_api_key=None)), ClaudeCliLabeller)
    assert isinstance(get_labeller(Settings(RC_ANTHROPIC_API_KEY="k")), ClaudeApiLabeller)
    assert isinstance(
        get_labeller(Settings(labeller="rules", RC_ANTHROPIC_API_KEY="k")), RuleLabeller
    )
    monkeypatch.setattr("shutil.which", lambda name: None)
    assert isinstance(get_labeller(Settings(anthropic_api_key=None)), RuleLabeller)


def test_prompt_is_plain_json():
    text = describe(context())
    data = json.loads(text.split("\n", 1)[1])
    assert data["storylines"][0]["id"] == str(STORY)


def test_cli_gets_the_long_lived_token():
    fake = cli_reply({"is_error": False, "structured_output": ANSWER})
    ClaudeCliLabeller(runner=fake.runner, oauth_token="tok").label(context())
    assert fake.calls[0][2]["CLAUDE_CODE_OAUTH_TOKEN"] == "tok"


def test_continuing_can_retitle_a_vague_storyline():
    answer = {**ANSWER, "storyline_title": "Jainder builds a tracking camera"}
    fake = cli_reply({"is_error": False, "structured_output": answer})
    choice = ClaudeCliLabeller(runner=fake.runner).label(context()).storyline
    assert (choice.existing_id, choice.rename) == (STORY, "Jainder builds a tracking camera")
