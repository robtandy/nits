"""Tests for atomic issue storage and Markdown rendering."""

from __future__ import annotations

import json
from pathlib import Path

from nits.storage import list_issues, save_issue
from nits.stt import TranscriptResult, Transcriber


class FakeTranscriber(Transcriber):
    def __init__(self, responses: dict[str, str] | None = None) -> None:
        super().__init__(model_name="fake-whisper", enabled=True)
        self._responses = responses or {}
        self._status = "ready"

    def transcribe_bytes(self, audio_bytes: bytes, filename: str = "audio.wav") -> TranscriptResult:
        text = self._responses.get(filename, f"Transcribed {filename}")
        return TranscriptResult(
            text=text,
            duration_seconds=1.25,
            elapsed_seconds=0.05,
            model=self.model_name,
        )


def test_save_issue_creates_numbered_subdirs_and_markdown(tmp_path: Path):
    issues_dir = tmp_path / "nits-found"
    target = tmp_path / "demo.html"
    target.write_text("<html><body>Hello</body></html>", encoding="utf-8")

    transcriber = FakeTranscriber(
        {
            "audio-overall.wav": "Overall layout feels cramped.",
            "audio-region-1.wav": "Make this submit button wider and green.",
        }
    )

    metadata = {
        "url": "http://127.0.0.1:8765/demo.html",
        "title": "Demo Page",
        "viewport": {"width": 1280, "height": 800, "devicePixelRatio": 2},
        "scroll": {"x": 0, "y": 40},
        "overall": {"textNote": "Check mobile view too."},
        "regions": [
            {
                "id": "r-1",
                "number": 1,
                "textNote": "Use #22c55e",
                "bounds": {"minX": 100, "minY": 200, "maxX": 260, "maxY": 250},
                "pageBounds": {"minX": 100, "minY": 240, "maxX": 260, "maxY": 290},
                "points": [{"x": 100, "y": 200}, {"x": 260, "y": 250}],
                "elements": [{"selector": "button#go.primary", "tag": "button", "text": "Go"}],
            },
            {
                "id": "r-2",
                "number": 2,
                "textNote": "",
                "bounds": {"minX": 10, "minY": 10, "maxX": 50, "maxY": 50},
                "pageBounds": {"minX": 10, "minY": 50, "maxX": 50, "maxY": 90},
                "points": [{"x": 10, "y": 10}, {"x": 50, "y": 50}],
                "elements": [],
            },
        ],
    }

    rec1, dir1 = save_issue(
        issues_dir=issues_dir,
        target_file=target,
        screenshot_bytes=b"\x89PNG\r\n\x1a\nfake",
        screenshot_mime="image/png",
        metadata=metadata,
        overall_audio=(b"RIFFfake", "audio/wav", "overall.wav"),
        region_audios={"r-1": (b"RIFFfake2", "audio/wav", "region1.wav")},
        transcriber=transcriber,
    )

    assert dir1.name.startswith("001-")
    assert (issues_dir / "README.md").is_file()
    readme_text = (issues_dir / "README.md").read_text(encoding="utf-8")
    assert "nits-found" in readme_text
    assert "issue.md" in readme_text
    assert "screenshot.png" in readme_text
    assert (dir1 / "screenshot.png").is_file()
    assert (dir1 / "audio-overall.wav").is_file()
    assert (dir1 / "audio-region-1.wav").is_file()
    assert (dir1 / "issue.json").is_file()
    assert (dir1 / "issue.md").is_file()

    md = (dir1 / "issue.md").read_text(encoding="utf-8")
    assert "Overall layout feels cramped." in md
    assert "Check mobile view too." in md
    assert "### Region 1" in md
    assert "Make this submit button wider and green." in md
    assert "Use #22c55e" in md
    assert "`button#go.primary`" in md
    assert "### Region 2" in md
    assert "Visual highlight only" in md

    parsed = json.loads((dir1 / "issue.json").read_text(encoding="utf-8"))
    assert parsed["id"] == rec1["id"]
    assert parsed["overall"]["transcript"] == "Overall layout feels cramped."
    assert parsed["regions"][0]["transcript"] == "Make this submit button wider and green."

    # Second issue gets sequence 002
    rec2, dir2 = save_issue(
        issues_dir=issues_dir,
        target_file=target,
        screenshot_bytes=b"\x89PNG\r\n\x1a\nfake",
        screenshot_mime="image/png",
        metadata={"regions": []},
        overall_audio=None,
        region_audios={},
        transcriber=transcriber,
    )
    assert dir2.name.startswith("002-")
    assert len(list_issues(issues_dir)) == 2
