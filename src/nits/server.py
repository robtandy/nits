"""Starlette ASGI server: serves local HTML with injected overlay + issue/STT endpoints."""

from __future__ import annotations

import asyncio
import html
import json
import mimetypes
import re
from pathlib import Path
from typing import Any
from urllib.parse import quote

from starlette.applications import Starlette
from starlette.datastructures import UploadFile
from starlette.requests import Request
from starlette.responses import FileResponse, HTMLResponse, JSONResponse, RedirectResponse, Response
from starlette.routing import Route

from .storage import list_issues, save_issue
from .stt import Transcriber

STATIC_DIR = Path(__file__).resolve().parent / "static"
INJECT_SNIPPET = '<script src="/__nits__/overlay.js" defer></script>'
_BODY_CLOSE_RE = re.compile(r"</body\s*>", re.IGNORECASE)
_HTML_CLOSE_RE = re.compile(r"</html\s*>", re.IGNORECASE)
MAX_FILE_BYTES = 25 * 1024 * 1024


def inject_overlay_script(html_text: str) -> str:
    """Inject the nits overlay script cleanly into an HTML document."""
    if "/__nits__/overlay.js" in html_text:
        return html_text
    if _BODY_CLOSE_RE.search(html_text):
        return _BODY_CLOSE_RE.sub(lambda m: f"{INJECT_SNIPPET}\n{m.group(0)}", html_text, count=1)
    if _HTML_CLOSE_RE.search(html_text):
        return _HTML_CLOSE_RE.sub(lambda m: f"{INJECT_SNIPPET}\n{m.group(0)}", html_text, count=1)
    return f"{html_text}\n{INJECT_SNIPPET}\n"


def _resolve_target(target: Path) -> tuple[Path, Path | None, str]:
    """Return `(serve_root, entry_file, entry_url)` for a target HTML file or directory."""
    resolved = target.resolve()
    if resolved.is_file():
        serve_root = resolved.parent
        entry_url = "/" if resolved.name.lower() == "index.html" else f"/{quote(resolved.name)}"
        return serve_root, resolved, entry_url
    if resolved.is_dir():
        index = resolved / "index.html"
        return resolved, (index if index.is_file() else None), "/"
    raise FileNotFoundError(f"Target does not exist: {target}")


def _render_directory_index(directory: Path) -> str:
    entries = sorted(
        (p for p in directory.iterdir() if not p.name.startswith(".")),
        key=lambda p: (not p.name.lower().endswith((".html", ".htm")), p.name.lower()),
    )
    items = []
    for p in entries:
        label = p.name + ("/" if p.is_dir() else "")
        href = quote(p.name) + ("/" if p.is_dir() else "")
        items.append(f'<li><a href="{href}">{html.escape(label)}</a></li>')
    body = "\n".join(items) or "<li><em>(empty directory)</em></li>"
    return (
        "<!doctype html><html><head><meta charset='utf-8'>"
        f"<title>nits — {html.escape(directory.name)}</title>"
        "<style>body{font-family:system-ui,sans-serif;max-width:720px;margin:40px auto;padding:0 20px;line-height:1.6}"
        "a{color:#2563eb;text-decoration:none}a:hover{text-decoration:underline}</style>"
        f"</head><body><h1>{html.escape(str(directory))}</h1><ul>{body}</ul></body></html>"
    )


def _safe_under(root: Path, rel_path: str) -> Path | None:
    candidate = (root / rel_path.lstrip("/")).resolve()
    try:
        candidate.relative_to(root)
    except ValueError:
        return None
    return candidate


def create_app(
    *,
    target: Path,
    issues_dir: Path,
    transcriber: Transcriber,
    quiet: bool = False,
) -> Starlette:
    serve_root, entry_file, entry_url = _resolve_target(target)
    target_path_for_record = entry_file or serve_root

    async def serve_overlay(_request: Request) -> Response:
        return FileResponse(
            STATIC_DIR / "overlay.js",
            media_type="application/javascript; charset=utf-8",
            headers={"Cache-Control": "no-store"},
        )

    async def serve_html2canvas(_request: Request) -> Response:
        return FileResponse(
            STATIC_DIR / "html2canvas.min.js",
            media_type="application/javascript; charset=utf-8",
            headers={"Cache-Control": "public, max-age=3600"},
        )

    async def health(_request: Request) -> JSONResponse:
        return JSONResponse(
            {
                "ok": True,
                "targetFile": str(target_path_for_record),
                "entryUrl": entry_url,
                "issuesDir": str(issues_dir.resolve()),
                "issueCount": len(list_issues(issues_dir)),
                "stt": transcriber.status_dict(),
            }
        )

    async def get_issues(_request: Request) -> JSONResponse:
        return JSONResponse({"issues": list_issues(issues_dir)})

    async def post_issue(request: Request) -> JSONResponse:
        try:
            form = await request.form(max_files=50, max_fields=100)
        except Exception as exc:
            return JSONResponse({"error": f"Invalid multipart payload: {exc}"}, status_code=400)

        screenshot_field = form.get("screenshot")
        if not isinstance(screenshot_field, UploadFile):
            return JSONResponse({"error": "A screenshot file is required."}, status_code=400)

        screenshot_bytes = await screenshot_field.read()
        if not screenshot_bytes:
            return JSONResponse({"error": "Screenshot is empty."}, status_code=400)
        if len(screenshot_bytes) > MAX_FILE_BYTES:
            return JSONResponse({"error": "Screenshot exceeds maximum size (25 MB)."}, status_code=413)

        screenshot_mime = screenshot_field.content_type or "image/png"
        if not screenshot_mime.startswith("image/"):
            return JSONResponse({"error": "Screenshot must be an image."}, status_code=400)

        raw_metadata = form.get("metadata") or "{}"
        if not isinstance(raw_metadata, str):
            return JSONResponse({"error": "Metadata must be a JSON string."}, status_code=400)
        try:
            metadata: dict[str, Any] = json.loads(raw_metadata)
        except json.JSONDecodeError as exc:
            return JSONResponse({"error": f"Invalid metadata JSON: {exc}"}, status_code=400)

        overall_audio: tuple[bytes, str, str] | None = None
        region_audios: dict[str, tuple[bytes, str, str]] = {}

        for key, value in form.multi_items():
            if not isinstance(value, UploadFile):
                continue
            if key == "screenshot":
                continue
            if key == "audio_overall":
                data = await value.read()
                if data and len(data) <= MAX_FILE_BYTES:
                    overall_audio = (data, value.content_type or "audio/wav", value.filename or "audio-overall.wav")
            elif key.startswith("audio_region_"):
                region_key = key[len("audio_region_") :]
                data = await value.read()
                if data and len(data) <= MAX_FILE_BYTES:
                    region_audios[region_key] = (
                        data,
                        value.content_type or "audio/wav",
                        value.filename or f"audio-region-{region_key}.wav",
                    )

        # Determine the actual HTML file corresponding to the page URL if available
        actual_target = target_path_for_record
        page_path = metadata.get("pathname")
        if isinstance(page_path, str) and page_path:
            resolved_page = _safe_under(serve_root, page_path)
            if resolved_page and resolved_page.is_file():
                actual_target = resolved_page

        try:
            record, final_dir = await asyncio.to_thread(
                save_issue,
                issues_dir=issues_dir,
                target_file=actual_target,
                screenshot_bytes=screenshot_bytes,
                screenshot_mime=screenshot_mime,
                metadata=metadata,
                overall_audio=overall_audio,
                region_audios=region_audios,
                transcriber=transcriber,
            )
        except Exception as exc:
            return JSONResponse({"error": f"Failed to save issue: {exc}"}, status_code=500)

        transcripts: list[dict[str, Any]] = []
        if record["overall"].get("audioFile"):
            transcripts.append(
                {
                    "scope": "overall",
                    "text": record["overall"].get("transcript", ""),
                    "error": record["overall"].get("transcriptError"),
                }
            )
        for region in record["regions"]:
            if region.get("audioFile"):
                transcripts.append(
                    {
                        "scope": f"region-{region['number']}",
                        "text": region.get("transcript", ""),
                        "error": region.get("transcriptError"),
                    }
                )

        if not quiet:
            rel_dir = final_dir
            try:
                rel_dir = final_dir.relative_to(Path.cwd())
            except ValueError:
                pass
            print(
                f"[nits] Saved {record['id']} -> {rel_dir} "
                f"({len(record['regions'])} region(s), {len(record['files']['audio'])} audio)",
                flush=True,
            )
            for item in transcripts:
                snippet = item["text"] or (f"(error: {item['error']})" if item["error"] else "(no speech)")
                print(f"       [{item['scope']}] {snippet}", flush=True)

        return JSONResponse(
            {
                "ok": True,
                "id": record["id"],
                "dir": str(final_dir),
                "dirName": issues_dir.name,
                "issueCount": len(list_issues(issues_dir)),
                "transcripts": transcripts,
            },
            status_code=201,
        )

    def _serve_file_path(file_path: Path) -> Response:
        suffix = file_path.suffix.lower()
        if suffix in (".html", ".htm"):
            content = file_path.read_text(encoding="utf-8", errors="replace")
            injected = inject_overlay_script(content)
            return HTMLResponse(
                injected,
                headers={"Cache-Control": "no-store, no-cache, must-revalidate"},
            )
        media_type, _ = mimetypes.guess_type(str(file_path))
        return FileResponse(
            file_path,
            media_type=media_type,
            headers={"Cache-Control": "no-cache"},
        )

    async def serve_root_route(_request: Request) -> Response:
        if entry_file is not None:
            if entry_url != "/":
                return RedirectResponse(entry_url, status_code=302)
            return _serve_file_path(entry_file)
        return HTMLResponse(
            _render_directory_index(serve_root),
            headers={"Cache-Control": "no-store"},
        )

    async def serve_static_route(request: Request) -> Response:
        rel_path = request.path_params.get("path", "")
        if rel_path.startswith("__nits__"):
            return JSONResponse({"error": "Not found"}, status_code=404)
        resolved = _safe_under(serve_root, rel_path)
        if resolved is None:
            return JSONResponse({"error": "Forbidden"}, status_code=403)
        if resolved.is_dir():
            idx = resolved / "index.html"
            if idx.is_file():
                return _serve_file_path(idx)
            return HTMLResponse(
                _render_directory_index(resolved),
                headers={"Cache-Control": "no-store"},
            )
        if not resolved.is_file():
            return JSONResponse({"error": "Not found"}, status_code=404)
        return _serve_file_path(resolved)

    routes = [
        Route("/__nits__/overlay.js", serve_overlay, methods=["GET"]),
        Route("/__nits__/html2canvas.min.js", serve_html2canvas, methods=["GET"]),
        Route("/__nits__/health", health, methods=["GET"]),
        Route("/__nits__/issues", get_issues, methods=["GET"]),
        Route("/__nits__/issues", post_issue, methods=["POST"]),
        Route("/", serve_root_route, methods=["GET"]),
        Route("/{path:path}", serve_static_route, methods=["GET"]),
    ]

    return Starlette(routes=routes)
