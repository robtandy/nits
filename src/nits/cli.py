"""Command-line entrypoint for `nits`."""

from __future__ import annotations

import argparse
import os
import socket
import sys
import threading
import time
import webbrowser
from pathlib import Path

import uvicorn

from . import __version__
from .server import _resolve_target, create_app
from .stt import Transcriber

DEFAULT_PORT = 8765
DEFAULT_ISSUES_DIR = Path("nits-found")


def _pick_port(host: str, preferred: int | None) -> int:
    """Bind-test preferred port or find an available port."""
    if preferred is not None:
        return preferred

    for candidate in range(DEFAULT_PORT, DEFAULT_PORT + 20):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                sock.bind((host, candidate))
                return candidate
            except OSError:
                continue

    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind((host, 0))
        return int(sock.getsockname()[1])


def _open_browser_when_ready(host: str, port: int, url: str) -> None:
    """Wait briefly for the server socket to accept connections, then open the URL."""
    probe_host = "127.0.0.1" if host in ("0.0.0.0", "::", "") else host
    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline:
        try:
            with socket.create_connection((probe_host, port), timeout=0.25):
                webbrowser.open(url)
                return
        except OSError:
            time.sleep(0.08)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="nits",
        description=(
            "Serve a local HTML file with a '-' toggleable debug overlay for lassoing areas, "
            "recording voice/text notes, transcribing locally with whisper.cpp, and saving issues."
        ),
    )
    parser.add_argument(
        "target",
        type=Path,
        help="Path to a local HTML file (or directory containing index.html).",
    )
    parser.add_argument(
        "-p",
        "--port",
        type=int,
        default=None,
        help=f"Port to listen on (default: {DEFAULT_PORT}, auto-incremented if busy).",
    )
    parser.add_argument(
        "--host",
        default="127.0.0.1",
        help="Host interface to bind (default: 127.0.0.1; localhost enables mic access over HTTP).",
    )
    parser.add_argument(
        "-o",
        "--issues-dir",
        type=Path,
        default=DEFAULT_ISSUES_DIR,
        help="Directory where per-issue subdirectories are saved (default: ./nits-found).",
    )
    parser.add_argument(
        "-m",
        "--model",
        default=os.environ.get("NITS_MODEL", "base.en"),
        help="whisper.cpp model name (default: base.en, or $NITS_MODEL).",
    )
    parser.add_argument(
        "--no-open",
        action="store_true",
        help="Do not automatically open the URL in a browser.",
    )
    parser.add_argument(
        "--no-preload",
        action="store_true",
        help="Load the whisper.cpp model lazily on first audio upload instead of at startup.",
    )
    parser.add_argument(
        "--no-stt",
        action="store_true",
        help="Disable local speech-to-text transcription (audio files are still saved).",
    )
    parser.add_argument(
        "-V",
        "--version",
        action="version",
        version=f"%(prog)s {__version__}",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    target: Path = args.target.expanduser()
    if not target.exists():
        print(f"nits: target not found: {target}", file=sys.stderr)
        return 2

    issues_dir: Path = args.issues_dir.expanduser().resolve()
    _, entry_file, entry_url = _resolve_target(target)
    port = _pick_port(args.host, args.port)
    display_host = "127.0.0.1" if args.host == "0.0.0.0" else args.host
    url = f"http://{display_host}:{port}{entry_url}"

    transcriber = Transcriber(model_name=args.model, enabled=not args.no_stt)
    if not args.no_preload and not args.no_stt:
        transcriber.preload_async()

    app = create_app(target=target, issues_dir=issues_dir, transcriber=transcriber)

    stt_label = f"whisper.cpp ({args.model})" if not args.no_stt else "disabled (--no-stt)"
    print(f"nits v{__version__}", flush=True)
    print(f"  Target:  {(entry_file or target).resolve()}", flush=True)
    print(f"  URL:     {url}", flush=True)
    print(f"  Issues:  {issues_dir}", flush=True)
    print(f"  STT:     {stt_label}", flush=True)
    print("  Toggle:  Press '-' in the browser to enter/exit debug mode", flush=True)
    print("  Quit:    Ctrl+C", flush=True)

    if not args.no_open:
        threading.Thread(
            target=_open_browser_when_ready,
            args=(args.host, port, url),
            daemon=True,
        ).start()

    try:
        uvicorn.run(app, host=args.host, port=port, log_level="warning")
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
