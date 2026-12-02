from functools import lru_cache

from pydantic import AliasChoices, Field
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    """Runtime settings, read from environment variables prefixed with RC_."""

    model_config = SettingsConfigDict(env_prefix="RC_", env_file=".env", extra="ignore")

    database_url: str = "postgresql+psycopg://realitycam:realitycam@localhost:5432/realitycam"

    # Identity matching thresholds, in cosine distance (0 = identical, 2 = opposite).
    # Placeholders until calibrated against the chosen face/voice models.
    match_known_distance: float = 0.35
    match_uncertain_distance: float = 0.50
    # The best match must beat the runner-up (a different person) by at least
    # this much to be "known"; otherwise it is "uncertain" (needs confirmation).
    match_min_margin: float = 0.05
    match_candidates: int = 5

    # Where face pictures (reference samples) are stored.
    media_dir: str = "data/media"
    # Learning from sightings: add a known person's new sample only if it is
    # this different from what's stored (new angle/lighting) and they have
    # fewer than `max_samples_per_person` samples for that model.
    learn_min_distance: float = 0.05
    max_samples_per_person: int = 30

    # Context engine: a moment is sentences no more than this far apart, and
    # closes after this much quiet; an open moment is re-labelled after this
    # much new speech.
    moment_gap_seconds: float = 20.0
    relabel_seconds: float = 20.0
    # Clips include this much before and after the moment.
    clip_pad_seconds: float = 2.0
    # Who labels moments: "auto" = the Anthropic API if a key is set, else the
    # Claude Code CLI (your Claude subscription) if installed, else rules;
    # or force "api", "cli" or "rules".
    labeller: str = "auto"
    anthropic_api_key: str | None = Field(
        default=None, validation_alias=AliasChoices("RC_ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY")
    )
    context_model: str = "claude-opus-5-5"
    context_effort: str = "low"
    claude_cli: str = "claude"
    # Long-lived login for the CLI (from `claude setup-token`); without it
    # the CLI uses whatever it is signed in with.
    claude_code_oauth_token: str | None = Field(
        default=None,
        validation_alias=AliasChoices("CLAUDE_CODE_OAUTH_TOKEN", "RC_CLAUDE_CODE_OAUTH_TOKEN"),
    )


@lru_cache
def get_settings() -> Settings:
    return Settings()
