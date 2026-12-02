"""Atomic persistence for captured issues in `issues/<id>/`."""

from __future__ import annotations

import json
import os
import re
import secrets
import shutil
import threading
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from .stt import Transcriber

_SEQ_RE = re.compile(r"^(\d+)-")
_ALLOC_LOCK = threading.Lock()


def extension_for_mime(mime: str, fallback: str) -> str:
    lower = (mime or "").lower()
    if "png" in lower:
        return ".png"
    if "jpeg" in lower or "jpg" in lower:
        return ".jpg"
    if "webp" in lower:
        return ".webp"
    if "wav" in lower:
        return ".wav"
    if "mp4" in lower or "m4a" in lower:
        return ".m4a"
    if "ogg" in lower:
        return ".ogg"
    if "mpeg" in lower or "mp3" in lower:
        return ".mp3"
    if "webm" in lower:
        return ".webm"
    return fallback


def _next_issue_id(issues_dir: Path, now: datetime) -> str:
    max_seq = 0
    if issues_dir.exists():
        for entry in issues_dir.iterdir():
            if not entry.is_dir() or entry.name.startswith("."):
                continue
            match = _SEQ_RE.match(entry.name)
            if match:
                max_seq = max(max_seq, int(match.group(1)))
    seq = max_seq + 1
    stamp = now.strftime("%Y%m%d-%H%M%S")
    candidate = f"{seq:03d}-{stamp}"
    if (issues_dir / candidate).exists():
        candidate = f"{seq:03d}-{stamp}-{secrets.token_hex(2)}"
    return candidate


def list_issues(issues_dir: Path) -> list[dict[str, Any]]:
    """List saved issue subdirectories in chronological order."""
    if not issues_dir.exists():
        return []
    items: list[dict[str, Any]] = []
    for entry in sorted(issues_dir.iterdir()):
        if not entry.is_dir() or entry.name.startswith("."):
            continue
        meta_path = entry / "issue.json"
        if meta_path.is_file():
            try:
                data = json.loads(meta_path.read_text(encoding="utf-8"))
                items.append(
                    {
                        "id": data.get("id", entry.name),
                        "createdAt": data.get("createdAt"),
                        "regionCount": len(data.get("regions", [])),
                        "dir": str(entry),
                    }
                )
                continue
            except Exception:
                pass
        items.append({"id": entry.name, "dir": str(entry)})
    return items


def _quote_block(text: str) -> str:
    lines = text.strip().splitlines()
    return "\n".join(f"> {line}" if line.strip() else ">" for line in lines)


def render_issue_markdown(record: dict[str, Any]) -> str:
    """Render a concise, agent-friendly Markdown summary of an issue."""
    lines: list[str] = [f"# Issue {record['id']}", ""]

    target_file = record.get("targetFile")
    if target_file:
        lines.append(f"- **Target file:** `{target_file}`")
    if record.get("url"):
        lines.append(f"- **Page URL:** `{record['url']}`")
    if record.get("createdAt"):
        lines.append(f"- **Created:** `{record['createdAt']}`")

    vp = record.get("viewport") or {}
    if vp:
        scroll = record.get("scroll") or {}
        scroll_str = f", scroll `({scroll.get('x', 0)}, {scroll.get('y', 0)})`" if scroll else ""
        dpr = vp.get("devicePixelRatio", 1)
        lines.append(
            f"- **Viewport:** `{vp.get('width', '?')}x{vp.get('height', '?')}` (DPR `{dpr}`{scroll_str})"
        )

    screenshot = (record.get("files") or {}).get("screenshot")
    if screenshot:
        lines.append(
            f"- **Screenshot:** `{screenshot}` (red lassos are numbered to match the regions below)"
        )

    overall = record.get("overall") or {}
    overall_text = (overall.get("textNote") or "").strip()
    overall_transcript = (overall.get("transcript") or "").strip()
    overall_audio = overall.get("audioFile")
    overall_err = overall.get("transcriptError")

    if overall_text or overall_transcript or overall_audio or overall_err:
        lines.extend(["", "## Overall Note", ""])
        if overall_transcript:
            label = f"**Voice transcript** (`{overall_audio}`):" if overall_audio else "**Voice transcript:**"
            lines.append(label)
            lines.append(_quote_block(overall_transcript))
            lines.append("")
        elif overall_audio:
            err_suffix = f" — transcription error: {overall_err}" if overall_err else " — (empty transcript)"
            lines.append(f"**Voice audio:** `{overall_audio}`{err_suffix}")
            lines.append("")
        if overall_text:
            lines.append("**Typed note:**")
            lines.append(_quote_block(overall_text))
            lines.append("")

    regions = record.get("regions") or []
    if regions:
        lines.extend(["", "## Regions", ""])
        for region in regions:
            num = region.get("number", "?")
            lines.append(f"### Region {num}")
            lines.append("")

            transcript = (region.get("transcript") or "").strip()
            audio_file = region.get("audioFile")
            transcript_err = region.get("transcriptError")
            text_note = (region.get("textNote") or "").strip()

            if transcript:
                label = f"- **Voice transcript** (`{audio_file}`):" if audio_file else "- **Voice transcript:**"
                lines.append(label)
                for qline in _quote_block(transcript).splitlines():
                    lines.append(f"  {qline}")
            elif audio_file:
                err_suffix = f" (transcription error: {transcript_err})" if transcript_err else " (empty transcript)"
                lines.append(f"- **Voice audio:** `{audio_file}`{err_suffix}")

            if text_note:
                lines.append("- **Typed note:**")
                for qline in _quote_block(text_note).splitlines():
                    lines.append(f"  {qline}")

            if not transcript and not audio_file and not text_note:
                lines.append("- *(Visual highlight only — no attached note)*")

            bounds = region.get("bounds") or {}
            page_bounds = region.get("pageBounds") or {}
            if bounds:
                b_str = (
                    f"`x: {round(bounds.get('minX', 0))}..{round(bounds.get('maxX', 0))}, "
                    f"y: {round(bounds.get('minY', 0))}..{round(bounds.get('maxY', 0))}`"
                )
                if page_bounds:
                    pb_str = (
                        f" (page: `x: {round(page_bounds.get('minX', 0))}..{round(page_bounds.get('maxX', 0))}, "
                        f"y: {round(page_bounds.get('minY', 0))}..{round(page_bounds.get('maxY', 0))}`)"
                    )
                else:
                    pb_str = ""
                lines.append(f"- **Bounds:** {b_str}{pb_str}")

            elements = region.get("elements") or []
            if elements:
                lines.append("- **Elements under lasso:**")
                for el in elements:
                    sel = el.get("selector") or el.get("tag") or "element"
                    snippet = (el.get("text") or "").strip()
                    if snippet:
                        lines.append(f'  - `{sel}` — "{snippet}"')
                    else:
                        lines.append(f"  - `{sel}`")
            lines.append("")

    return "\n".join(lines).rstrip() + "\n"


def save_issue(
    *,
    issues_dir: Path,
    target_file: Path,
    screenshot_bytes: bytes,
    screenshot_mime: str,
    metadata: dict[str, Any],
    overall_audio: tuple[bytes, str, str] | None,
    region_audios: dict[str, tuple[bytes, str, str]],
    transcriber: Transcriber,
) -> tuple[dict[str, Any], Path]:
    """Persist an issue atomically to `issues_dir/<id>/` and transcribe audio notes.

    `overall_audio` is `(data_bytes, mime, original_filename)` or `None`.
    `region_audios` maps `region_id` (or `str(number)`) -> `(data_bytes, mime, original_filename)`.
    """
    issues_dir.mkdir(parents=True, exist_ok=True)
    now = datetime.now(timezone.utc)

    with _ALLOC_LOCK:
        issue_id = _next_issue_id(issues_dir, now)
        tmp_dir = issues_dir / f".tmp-{issue_id}-{secrets.token_hex(3)}"
        final_dir = issues_dir / issue_id
        tmp_dir.mkdir(parents=True, exist_ok=False)

    try:
        screenshot_ext = extension_for_mime(screenshot_mime, ".png")
        screenshot_name = f"screenshot{screenshot_ext}"
        (tmp_dir / screenshot_name).write_bytes(screenshot_bytes)

        audio_files: list[str] = []

        # Overall note + audio
        overall_meta = metadata.get("overall") if isinstance(metadata.get("overall"), dict) else {}
        overall_record: dict[str, Any] = {
            "textNote": str(overall_meta.get("textNote") or "").strip(),
            "audioFile": None,
            "transcript": "",
            "transcriptError": None,
        }
        if overall_audio is not None:
            data, mime, orig_name = overall_audio
            ext = extension_for_mime(mime, os.path.splitext(orig_name)[1] or ".wav")
            fname = f"audio-overall{ext}"
            (tmp_dir / fname).write_bytes(data)
            audio_files.append(fname)
            overall_record["audioFile"] = fname
            result = transcriber.transcribe_bytes(data, filename=fname)
            overall_record["transcript"] = result.text
            overall_record["audioDurationSeconds"] = round(result.duration_seconds, 2)
            overall_record["sttElapsedSeconds"] = round(result.elapsed_seconds, 2)
            if result.error:
                overall_record["transcriptError"] = result.error

        # Regions
        raw_regions = metadata.get("regions") if isinstance(metadata.get("regions"), list) else []
        region_records: list[dict[str, Any]] = []
        for idx, raw in enumerate(raw_regions, start=1):
            if not isinstance(raw, dict):
                continue
            region_id = str(raw.get("id") or f"r{idx}")
            number = int(raw.get("number") or idx)
            rec: dict[str, Any] = {
                "id": region_id,
                "number": number,
                "textNote": str(raw.get("textNote") or "").strip(),
                "audioFile": None,
                "transcript": "",
                "transcriptError": None,
                "bounds": raw.get("bounds"),
                "pageBounds": raw.get("pageBounds"),
                "points": raw.get("points") or [],
                "elements": raw.get("elements") or [],
            }

            audio_tuple = region_audios.get(region_id) or region_audios.get(str(number))
            if audio_tuple is not None:
                data, mime, orig_name = audio_tuple
                ext = extension_for_mime(mime, os.path.splitext(orig_name)[1] or ".wav")
                fname = f"audio-region-{number}{ext}"
                (tmp_dir / fname).write_bytes(data)
                audio_files.append(fname)
                rec["audioFile"] = fname
                result = transcriber.transcribe_bytes(data, filename=fname)
                rec["transcript"] = result.text
                rec["audioDurationSeconds"] = round(result.duration_seconds, 2)
                rec["sttElapsedSeconds"] = round(result.elapsed_seconds, 2)
                if result.error:
                    rec["transcriptError"] = result.error

            region_records.append(rec)

        record: dict[str, Any] = {
            "id": issue_id,
            "createdAt": now.isoformat().replace("+00:00", "Z"),
            "targetFile": str(target_file.resolve()),
            "url": metadata.get("url"),
            "title": metadata.get("title"),
            "userAgent": metadata.get("userAgent"),
            "viewport": metadata.get("viewport"),
            "scroll": metadata.get("scroll"),
            "sttModel": transcriber.model_name if transcriber.enabled else None,
            "overall": overall_record,
            "regions": region_records,
            "files": {
                "markdown": "issue.md",
                "json": "issue.json",
                "screenshot": screenshot_name,
                "audio": audio_files,
            },
        }

        (tmp_dir / "issue.json").write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
        (tmp_dir / "issue.md").write_text(render_issue_markdown(record), encoding="utf-8")

        os.replace(tmp_dir, final_dir)
        return record, final_dir
    except Exception:
        shutil.rmtree(tmp_dir, ignore_errors=True)
        raise
