from functools import lru_cache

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


@lru_cache
def get_settings() -> Settings:
    return Settings()
