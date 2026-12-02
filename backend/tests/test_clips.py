"""Clips cut from the edge agent's 10-second pieces."""

import json
import shutil
import subprocess
from datetime import UTC, datetime
from pathlib import Path

import pytest

from app.clips import ClipError, cut_clip
from tests.test_context import moments, say

pytestmark = pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="needs ffmpeg")


def make_pieces(folder: Path, count: int = 3, seconds: float = 10) -> None:
    """Pieces like the edge agent writes: small video + tone, plus index.json."""
    index = []
    for i in range(count):
        name = f"segment-{i + 1:06d}.mp4"
        subprocess.run(
            [
                "ffmpeg",
                "-v",
                "error",
                "-y",
                "-f",
                "lavfi",
                "-i",
                f"testsrc=size=320x180:rate=30:duration={seconds}",
                "-f",
                "lavfi",
                "-i",
                f"sine=frequency={440 + 100 * i}:duration={seconds}",
                "-c:v",
                "libx264",
                "-preset",
                "ultrafast",
                "-c:a",
                "aac",
                "-shortest",
                str(folder / name),
            ],
            check=True,
        )
        index.append({"file": name, "start": i * seconds, "duration": seconds})
    (folder / "index.json").write_text(json.dumps(index))


def probe(path: Path) -> tuple[float, set[str]]:
    out = subprocess.run(
        [
            "ffprobe",
            "-v",
            "error",
            "-show_entries",
            "format=duration:stream=codec_type",
            "-of",
            "json",
            str(path),
        ],
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    info = json.loads(out)
    return float(info["format"]["duration"]), {s["codec_type"] for s in info["streams"]}


@pytest.fixture(scope="module")
def pieces(tmp_path_factory) -> Path:
    folder = tmp_path_factory.mktemp("recording")
    make_pieces(folder)
    return folder


def test_clip_spans_pieces_with_sound(pieces):
    clip = cut_clip(str(pieces), "across", 8, 15)
    duration, streams = probe(clip)
    assert abs(duration - 7) < 0.3
    assert streams == {"video", "audio"}
    assert clip == pieces / "clips" / "across.mp4"


def test_clip_is_trimmed_to_the_footage_there_is(pieces):
    duration, _ = probe(cut_clip(str(pieces), "edges", -2, 31))
    assert abs(duration - 30) < 0.3


def test_footage_already_deleted_is_gone(pieces):
    with pytest.raises(ClipError) as e:
        cut_clip(str(pieces), "later", 100, 110)
    assert e.value.status_code == 410


def test_moment_clip_is_cut_when_the_moment_closes(client, tmp_path):
    make_pieces(tmp_path, count=2)
    rec = client.post(
        "/recordings",
        json={"started_at": datetime.now(UTC).isoformat(), "media_dir": str(tmp_path)},
    ).json()["id"]
    say(client, rec, 5, "Something worth keeping", duration=4)
    client.post(f"/recordings/{rec}/end", json={"ended_at": datetime.now(UTC).isoformat()})
    [m] = moments(client, rec)
    cached = tmp_path / "clips" / f"moment-{m['id']}.mp4"
    assert cached.exists()  # cut in the background when it closed
    assert abs(probe(cached)[0] - 8) < 0.3  # 5..9 s plus 2 s either side

    res = client.get(m["clip_url"])
    assert res.status_code == 200
    assert res.headers["content-type"] == "video/mp4"


def test_moment_without_video_has_no_clip(client):
    rec = client.post("/recordings", json={"started_at": datetime.now(UTC).isoformat()}).json()[
        "id"
    ]
    say(client, rec, 1, "No camera")
    [m] = moments(client, rec)
    assert client.get(m["clip_url"]).status_code == 404
