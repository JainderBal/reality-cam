"""Labelling moments with Claude, two ways, same prompt and output:

- ``ClaudeCliLabeller``: through the Claude Code CLI (``claude -p``), using
  whatever the CLI is signed in with (a Claude subscription), so no API key is
  needed. Good for a demo on one Mac. For unattended use, create a long-lived
  token with ``claude setup-token`` and put it in ``backend/.env`` as
  ``CLAUDE_CODE_OAUTH_TOKEN=...``.
- ``ClaudeApiLabeller``: through the Anthropic API with an API key
  (``RC_ANTHROPIC_API_KEY`` or ``ANTHROPIC_API_KEY``), for later.

Either way the model returns one structured answer (JSON schema). If a call
fails, that moment is labelled by the rules instead, so the engine never
stalls; ``labelled_by`` shows which one did it.
"""

import json
import logging
import os
import subprocess
from collections.abc import Callable
from dataclasses import asdict

from app.context import Labels, MomentContext, RuleLabeller, StorylineChoice

log = logging.getLogger(__name__)

SYSTEM_PROMPT = """\
You are the story editor for an unscripted show filmed by an automatic camera.
For each moment you get its transcript (with who said what, when known), who
was there, what happened earlier in this recording, earlier moments with the
same people, and the open storylines.

Reply with:
- title: a short headline an editor would use (max 8 words), in plain words.
- summary: 1-3 sentences on what happened and why it matters to the story.
- labels: 1-5 lowercase tags (e.g. conversation, conflict, plan, joke,
  confession, reveal, emotional, logistics, small-talk).
- score: 0-1, how much an editor would want this footage. Small talk and
  logistics are low (0.1-0.3); a new plan, conflict, reveal or strong
  emotion is high (0.6-1). If the transcript is fragmentary, judge from what
  is there and keep the score modest.
- storyline: a storyline is one thread of the story (a plan, a conflict, a
  relationship, a project), not a person. Continue an existing storyline
  only when this moment develops that same thread (or pays off something set
  up earlier), using its exact id; the same person talking about something
  else is a new storyline. Otherwise start a new one with a short title
  about the thread, e.g. "Jainder considers engineering", not "Jainder".
  When continuing, you may give a better storyline_title if the current one
  is vague (such as just a name); otherwise leave it empty. Give the
  storyline's updated summary (2-4 sentences on that thread only), and
  resolved=true only if this moment clearly closes it.

Transcripts come from automatic speech recognition and contain mistakes;
read past obvious mis-hearings. Never invent people or events that aren't in
the input.
"""

SCHEMA = {
    "type": "object",
    "properties": {
        "title": {"type": "string"},
        "summary": {"type": "string"},
        "labels": {"type": "array", "items": {"type": "string"}},
        "score": {"type": "number"},
        "storyline_action": {"type": "string", "enum": ["continue", "new"]},
        "storyline_id": {
            "type": "string",
            "description": "id of the storyline to continue, or empty",
        },
        "storyline_title": {
            "type": "string",
            "description": "new storyline title, a better title when continuing, or empty",
        },
        "storyline_summary": {"type": "string"},
        "storyline_resolved": {"type": "boolean"},
    },
    "required": [
        "title",
        "summary",
        "labels",
        "score",
        "storyline_action",
        "storyline_id",
        "storyline_title",
        "storyline_summary",
        "storyline_resolved",
    ],
    "additionalProperties": False,
}

Runner = Callable[[list[str], str, float, dict[str, str]], subprocess.CompletedProcess]


def _run(
    cmd: list[str], prompt: str, timeout: float, env: dict[str, str]
) -> subprocess.CompletedProcess:
    return subprocess.run(
        cmd,
        input=prompt,
        capture_output=True,
        text=True,
        timeout=timeout,
        env=env,
        cwd="/tmp",
    )


def describe(context: MomentContext) -> str:
    """The moment, as the JSON the model reads."""
    data = asdict(context)
    for s in data["storylines"]:
        s["id"] = str(s["id"])
    for m in data["recent"] + data["related"]:
        m["storyline_id"] = str(m["storyline_id"]) if m["storyline_id"] else None
    for line in data["lines"]:
        line["t"] = round(line["t"], 1)
    return "Label this moment:\n" + json.dumps(data, indent=1, ensure_ascii=False)


class ClaudeCliLabeller:
    def __init__(
        self,
        model: str = "sonnet",
        cli: str = "claude",
        timeout: float = 120,
        effort: str = "low",
        runner: Runner = _run,
        oauth_token: str | None = None,
    ):
        self.model = model
        self.name = f"claude-cli:{model}"
        self.cli = cli
        self.timeout = timeout
        self.effort = effort
        self.runner = runner
        self.oauth_token = oauth_token

    def command(self) -> list[str]:
        return [
            self.cli,
            "-p",
            "--model",
            self.model,
            "--effort",
            self.effort,
            "--output-format",
            "json",
            "--no-session-persistence",
            "--strict-mcp-config",
            "--setting-sources",
            "",
            "--tools",
            "",
            "--system-prompt",
            SYSTEM_PROMPT,
            "--json-schema",
            json.dumps(SCHEMA),
        ]

    def label(self, context: MomentContext) -> Labels:
        try:
            env = os.environ.copy()
            if self.oauth_token:
                env["CLAUDE_CODE_OAUTH_TOKEN"] = self.oauth_token
            done = self.runner(self.command(), describe(context), self.timeout, env)
            reply = json.loads(done.stdout)
            if reply.get("is_error") or "structured_output" not in reply:
                raise RuntimeError(str(reply.get("result") or done.stderr)[:300])
            out = reply["structured_output"]
        except (
            OSError,
            subprocess.TimeoutExpired,
            json.JSONDecodeError,
            RuntimeError,
            KeyError,
        ) as e:
            log.warning("Claude labelling failed, using rules: %s", e)
            return _fallback(context)
        return to_labels(out, context)


def _fallback(context: MomentContext) -> Labels:
    labels = RuleLabeller().label(context)
    labels.labelled_by = RuleLabeller.name
    return labels


def to_labels(out: dict, context: MomentContext) -> Labels:
    """The model's structured answer as Labels (storyline ids checked)."""
    known = {str(s.id): s.id for s in context.storylines}
    choice = None
    sid = out.get("storyline_id", "").strip()
    title = out.get("storyline_title", "").strip()
    if out.get("storyline_action") == "continue" and sid in known:
        choice = StorylineChoice(existing_id=known[sid], rename=title or None)
    elif out.get("storyline_title", "").strip():
        choice = StorylineChoice(new_title=out["storyline_title"].strip())
    if choice:
        choice.summary = out.get("storyline_summary") or None
        choice.resolved = bool(out.get("storyline_resolved"))
    labels = [str(x).strip().lower() for x in out.get("labels", []) if str(x).strip()][:5]
    return Labels(
        title=str(out.get("title", "")).strip() or "Untitled moment",
        summary=str(out.get("summary", "")).strip(),
        labels=labels,
        score=max(0.0, min(1.0, float(out.get("score", 0)))),
        storyline=choice,
    )


class ClaudeApiLabeller:
    """The same labelling through the Anthropic API (needs an API key)."""

    def __init__(
        self, api_key: str, model: str = "claude-opus-5-5", effort: str = "low", client=None
    ):
        import anthropic

        self.model = model
        self.name = f"claude-api:{model}"
        self.effort = effort
        self.client = client or anthropic.Anthropic(api_key=api_key, timeout=120)

    def label(self, context: MomentContext) -> Labels:
        import anthropic

        try:
            response = self.client.beta.messages.create(
                model=self.model,
                max_tokens=16000,
                # If a safety classifier declines, retry on a fallback model.
                betas=["server-side-fallback-2026-07-01"],
                fallbacks="default",
                system=SYSTEM_PROMPT,
                output_config={
                    "effort": self.effort,
                    "format": {"type": "json_schema", "schema": SCHEMA},
                },
                messages=[{"role": "user", "content": describe(context)}],
            )
            if response.stop_reason == "refusal":
                raise RuntimeError("declined")
            text = next(b.text for b in response.content if b.type == "text")
            return to_labels(json.loads(text), context)
        except (
            anthropic.APIStatusError,
            anthropic.APIConnectionError,
            RuntimeError,
            json.JSONDecodeError,
            StopIteration,
        ) as e:
            log.warning("Claude API labelling failed, using rules: %s", e)
            return _fallback(context)
