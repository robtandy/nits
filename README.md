# nits

Serve a local HTML file (and its JS/CSS/image assets) with a `-`-toggleable debug overlay for lassoing areas, recording voice/text notes transcribed locally via [whisper.cpp](https://github.com/ggml-org/whisper.cpp), and saving agent-ready issues to `./nits-found/`.

## Install

Requires Python 3.10+ and [`uv`](https://docs.astral.sh/uv/). No API keys or `ffmpeg` needed.

```bash
uv tool install git+https://github.com/robtandy/nits
# or from a local clone:
uv tool install .
```

First run downloads the `base.en` Whisper model (~150 MB) if not already cached locally.

## Usage

```bash
nits path/to/index.html
nits ./site/              # serves index.html or lists .html files
```

1. **Press `-`** in the browser to toggle debug mode on/off.
2. **Drag** to lasso areas (each gets a number `1`, `2`, …).
3. **Click a lasso or badge** to record a voice note and/or type text (or click **Overall Note** for a page-wide note).
4. **Click SUBMIT ISSUE** (draggable anywhere) to capture the annotated screenshot, transcribe audio locally, and save.

### Options

| Flag | Default | Description |
|---|---|---|
| `-p, --port` | `8765` | Port to listen on (auto-increments if busy) |
| `--host` | `127.0.0.1` | Host interface (`127.0.0.1` allows mic access over HTTP) |
| `-o, --issues-dir` | `./nits-found` | Output directory for captured issues |
| `-m, --model` | `base.en` | `whisper.cpp` model (`tiny.en`, `base.en`, `small.en`, …, or `$NITS_MODEL`) |
| `--no-open` | off | Do not auto-open the browser |
| `--no-preload` | off | Load Whisper lazily on first upload instead of at startup |
| `--no-stt` | off | Save audio without transcribing |

## Output (`nits-found/`)

Each submission is written atomically to its own numbered folder, along with a `nits-found/README.md` explaining the layout for coding agents:

```text
nits-found/
├── README.md                  # Instructions for coding agents on reading this directory
└── 001-20261202-164510/
    ├── issue.md               # Transcripts, typed notes, bounds, and sampled DOM selectors
    ├── issue.json             # Structured metadata
    ├── screenshot.png         # Viewport screenshot with numbered red lassos
    ├── audio-overall.wav      # (optional)
    └── audio-region-1.wav     # (per lasso with audio)
```

Point a coding agent at `nits-found/` to apply the requested edits.

## Development

```bash
uv sync
uv run pytest
```
