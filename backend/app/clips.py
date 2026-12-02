"""Cut a moment's clip out of the edge agent's 10-second video pieces.

The pieces and their ``index.json`` (file, start, duration in recording
seconds) are in the recording's ``media_dir``. The clip is re-encoded (with
the Mac's hardware encoder when available) so it starts and ends exactly,
and cached as ``clips/moment-<id>.mp4`` next to the pieces.
"""

import json
import shutil
import subprocess
import tempfile
from pathlib import Path


class ClipError(Exception):
    def __init__(self, message: str, status_code: int = 500):
        super().__init__(message)
        self.status_code = status_code


def _encoder() -> list[str]:
    out = subprocess.run(
        ["ffmpeg", "-hide_banner", "-encoders"], capture_output=True, text=True
    ).stdout
    if "h264_videotoolbox" in out:
        return ["-c:v", "h264_videotoolbox", "-b:v", "8M"]
    return ["-c:v", "libx264", "-preset", "veryfast", "-crf", "20"]


def cut_clip(
    media_dir: str, name: str, start: float, end: float, *, overwrite: bool = False
) -> Path:
    """Write ``clips/<name>.mp4`` covering ``start``..``end`` recording seconds."""
    if shutil.which("ffmpeg") is None:
        raise ClipError("ffmpeg is not installed", 503)
    folder = Path(media_dir)
    index_file = folder / "index.json"
    if not index_file.exists():
        raise ClipError(f"no recording index in {media_dir}", 404)
    out = folder / "clips" / f"{name}.mp4"
    if out.exists() and not overwrite:
        return out

    pieces = [
        p
        for p in json.loads(index_file.read_text())
        if p["start"] < end and p["start"] + p["duration"] > start and (folder / p["file"]).exists()
    ]
    if not pieces:
        raise ClipError("the footage for this moment is no longer on disk", 410)
    pieces.sort(key=lambda p: p["start"])
    first = pieces[0]["start"]
    clip_start = max(start, first)
    clip_end = min(end, pieces[-1]["start"] + pieces[-1]["duration"])

    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as listing:
        for p in pieces:
            path = str((folder / p["file"]).resolve()).replace("'", "'\\''")
            listing.write(f"file '{path}'\n")
    partial = out.with_suffix(".partial.mp4")
    cmd = [
        "ffmpeg",
        "-v",
        "error",
        "-y",
        "-f",
        "concat",
        "-safe",
        "0",
        "-i",
        listing.name,
        "-ss",
        f"{clip_start - first:.3f}",
        "-t",
        f"{clip_end - clip_start:.3f}",
        *_encoder(),
        "-c:a",
        "aac",
        "-b:a",
        "128k",
        "-movflags",
        "+faststart",
        str(partial),
    ]
    try:
        done = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
    finally:
        Path(listing.name).unlink(missing_ok=True)
    if done.returncode != 0:
        partial.unlink(missing_ok=True)
        raise ClipError(f"ffmpeg failed: {done.stderr.strip()[-500:]}")
    partial.replace(out)
    return out
