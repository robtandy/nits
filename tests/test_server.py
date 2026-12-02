"""End-to-end tests for the nits Starlette server."""

from __future__ import annotations

import json
from pathlib import Path

from starlette.testclient import TestClient

from nits.cli import build_parser
from nits.server import create_app, inject_overlay_script
from nits.stt import TranscriptResult, Transcriber


class StubTranscriber(Transcriber):
    def __init__(self) -> None:
        super().__init__(model_name="stub-base.en", enabled=True)
        self._status = "ready"

    def transcribe_bytes(self, audio_bytes: bytes, filename: str = "audio.wav") -> TranscriptResult:
        return TranscriptResult(
            text=f"heard {filename} ({len(audio_bytes)} bytes)",
            duration_seconds=0.8,
            elapsed_seconds=0.01,
            model=self.model_name,
        )


def test_inject_overlay_script_variants():
    assert '/__nits__/overlay.js' in inject_overlay_script("<html><body><h1>Hi</h1></body></html>")
    assert '/__nits__/overlay.js' in inject_overlay_script("<html><h1>No body</h1></html>")
    assert '/__nits__/overlay.js' in inject_overlay_script("<p>Fragment</p>")
    once = inject_overlay_script("<html><body></body></html>")
    assert inject_overlay_script(once).count("/__nits__/overlay.js") == 1


def test_server_serves_html_and_assets(tmp_path: Path):
    html_file = tmp_path / "landing.html"
    html_file.write_text(
        "<!doctype html><html><head><link rel='stylesheet' href='style.css'></head>"
        "<body><h1>Hello World</h1></body></html>",
        encoding="utf-8",
    )
    css_file = tmp_path / "style.css"
    css_file.write_text("h1 { color: red; }", encoding="utf-8")

    issues_dir = tmp_path / "nits-found"
    app = create_app(
        target=html_file,
        issues_dir=issues_dir,
        transcriber=StubTranscriber(),
        quiet=True,
    )
    client = TestClient(app)

    # Root redirects to /landing.html
    resp = client.get("/", follow_redirects=False)
    assert resp.status_code == 302
    assert resp.headers["location"] == "/landing.html"

    # HTML gets overlay script injected
    page = client.get("/landing.html")
    assert page.status_code == 200
    assert '<script src="/__nits__/overlay.js" defer></script>' in page.text
    assert "Hello World" in page.text

    # Sibling CSS is served unmodified
    css = client.get("/style.css")
    assert css.status_code == 200
    assert css.text == "h1 { color: red; }"
    assert "overlay.js" not in css.text

    # Internal assets & health
    assert client.get("/__nits__/overlay.js").status_code == 200
    assert client.get("/__nits__/html2canvas.min.js").status_code == 200

    health = client.get("/__nits__/health")
    assert health.status_code == 200
    hdata = health.json()
    assert hdata["ok"] is True
    assert hdata["issueCount"] == 0
    assert hdata["stt"]["ready"] is True


def test_server_post_issue_with_audio_and_regions(tmp_path: Path):
    html_file = tmp_path / "index.html"
    html_file.write_text("<html><body><button id='cta'>Buy</button></body></html>", encoding="utf-8")
    issues_dir = tmp_path / "nits-found"

    app = create_app(
        target=html_file,
        issues_dir=issues_dir,
        transcriber=StubTranscriber(),
        quiet=True,
    )
    client = TestClient(app)

    # index.html is served directly at /
    root = client.get("/")
    assert root.status_code == 200
    assert "/__nits__/overlay.js" in root.text

    metadata = {
        "url": "http://127.0.0.1:8765/",
        "pathname": "/index.html",
        "viewport": {"width": 1024, "height": 768, "devicePixelRatio": 1},
        "scroll": {"x": 0, "y": 0},
        "overall": {"textNote": "Header spacing"},
        "regions": [
            {
                "id": "r1",
                "number": 1,
                "textNote": "Fix label",
                "bounds": {"minX": 10, "minY": 20, "maxX": 100, "maxY": 60},
                "pageBounds": {"minX": 10, "minY": 20, "maxX": 100, "maxY": 60},
                "points": [{"x": 10, "y": 20}, {"x": 100, "y": 60}],
                "elements": [{"selector": "button#cta", "tag": "button", "text": "Buy"}],
            }
        ],
    }

    resp = client.post(
        "/__nits__/issues",
        data={"metadata": json.dumps(metadata)},
        files=[
            ("screenshot", ("screenshot.png", b"\x89PNG\r\n\x1a\npayload", "image/png")),
            ("audio_overall", ("audio-overall.wav", b"RIFF0000WAVEoverall", "audio/wav")),
            ("audio_region_r1", ("audio-region-1.wav", b"RIFF0000WAVEregion1", "audio/wav")),
        ],
    )
    assert resp.status_code == 201
    body = resp.json()
    assert body["ok"] is True
    assert body["dirName"] == "nits-found"
    assert body["issueCount"] == 1
    assert len(body["transcripts"]) == 2

    issue_dir = Path(body["dir"])
    assert issue_dir.parent == issues_dir
    assert (issues_dir / "README.md").is_file()
    assert (issue_dir / "screenshot.png").read_bytes() == b"\x89PNG\r\n\x1a\npayload"
    assert (issue_dir / "audio-overall.wav").is_file()
    assert (issue_dir / "audio-region-1.wav").is_file()
    md = (issue_dir / "issue.md").read_text(encoding="utf-8")
    assert "heard audio-overall.wav" in md
    assert "heard audio-region-1.wav" in md
    assert "button#cta" in md

    # Listing endpoint reflects the saved issue
    listed = client.get("/__nits__/issues").json()
    assert len(listed["issues"]) == 1
    assert listed["issues"][0]["id"] == body["id"]


def test_server_validation_errors(tmp_path: Path):
    html_file = tmp_path / "index.html"
    html_file.write_text("<html><body>Hi</body></html>", encoding="utf-8")
    app = create_app(
        target=html_file,
        issues_dir=tmp_path / "issues",
        transcriber=StubTranscriber(),
        quiet=True,
    )
    client = TestClient(app)

    # Missing screenshot
    r1 = client.post("/__nits__/issues", data={"metadata": "{}"})
    assert r1.status_code == 400

    # Non-image screenshot
    r2 = client.post(
        "/__nits__/issues",
        data={"metadata": "{}"},
        files={"screenshot": ("note.txt", b"hello", "text/plain")},
    )
    assert r2.status_code == 400

    # Bad JSON metadata
    r3 = client.post(
        "/__nits__/issues",
        data={"metadata": "{not json"},
        files={"screenshot": ("shot.png", b"\x89PNG", "image/png")},
    )
    assert r3.status_code == 400


def test_cli_default_issues_dir():
    args = build_parser().parse_args(["index.html"])
    assert args.issues_dir == Path("nits-found")
