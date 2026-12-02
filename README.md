# nits

Serve any local HTML file with a toggleable visual debug overlay so you can lasso areas on the page, record voice notes (transcribed locally via [whisper.cpp](https://github.com/ggml-org/whisper.cpp)), and save structured issues into `issues/` for a coding agent to read and act on.

## Install

Requires Python 3.10+ and [`uv`](https://docs.astral.sh/uv/) (or `pip`).

```bash
# Install globally as a CLI tool via uv
uv tool install .

# Or run directly from the repo without installing
uv run nits path/to/index.html
```

On the first run, `pywhispercpp` downloads the Whisper model (~150 MB for `base.en`) if it isn't already cached locally. No API keys or `ffmpeg` are required — the browser encodes recorded voice notes directly as 16 kHz mono WAV before uploading.

## Usage

```bash
nits path/to/page.html
```

You can also pass a directory (serves `index.html` inside it, or lists `.html` files):

```bash
nits ./site/
```

### Options

| Flag | Default | Description |
|---|---|---|
| `-p, --port` | `8765` | Port to bind (auto-increments if default is busy) |
| `--host` | `127.0.0.1` | Host interface (`localhost` / `127.0.0.1` allows mic access over HTTP) |
| `-o, --issues-dir` | `./issues` | Directory where per-issue subdirectories are saved |
| `-m, --model` | `base.en` | `whisper.cpp` model (`tiny.en`, `base.en`, `small.en`, `medium.en`, `large-v3`, or `$NITS_MODEL`) |
| `--no-open` | off | Do not automatically open the URL in your browser |
| `--no-preload` | off | Load the Whisper model lazily on first upload instead of at startup |
| `--no-stt` | off | Save audio files without running speech-to-text |

## In-browser workflow

1. **Press `-`** to toggle debug mode on or off (ignored while typing in form inputs or note fields; `Cmd/Ctrl+-` browser zoom still works).
2. **Click and drag** to lasso one or more areas on the page. Each lasso is numbered (`1`, `2`, `3`, …).
3. **Click a lasso** (or click its numbered badge directly) to attach a **voice note** and/or **typed text note**, or delete it.
4. Optionally click **Overall Note** in the top bar to record or type a note about the page as a whole.
5. Drag **SUBMIT ISSUE** anywhere if it's in your way, or click it to capture the annotated screenshot, upload audio, run local Whisper transcription, and save the issue.

## Output layout

Each submission is written atomically into its own subdirectory under `issues/`:

```text
issues/
└── 001-20261202-164510/
    ├── issue.md           # Agent- & human-friendly summary (transcripts, notes, bounds, DOM selectors)
    ├── issue.json         # Full structured metadata
    ├── screenshot.png     # Annotated viewport screenshot with numbered red lassos
    ├── audio-overall.wav  # (if recorded)
    └── audio-region-1.wav # (one per lasso with audio)
```

### Example `issue.md`

```markdown
# Issue 001-20261202-164510

- **Target file:** `/path/to/index.html`
- **Page URL:** `http://127.0.0.1:8765/index.html`
- **Created:** `2026-12-02T16:45:10Z`
- **Viewport:** `1440x900` (DPR `2`, scroll `(0, 120)`)
- **Screenshot:** `screenshot.png` (red lassos are numbered to match the regions below)

## Regions

### Region 1

- **Voice transcript** (`audio-region-1.wav`):
  > Make this button wider and change the label to Get Started.
- **Bounds:** `x: 412..580, y: 220..268` (page: `x: 412..580, y: 340..388`)
- **Elements under lasso:**
  - `button#cta.btn.primary` — "Start"
```

Point your coding agent at `issues/` (e.g. *"Read `issues/001-*/issue.md` and `screenshot.png` and apply the requested edits to `index.html`."*).

## Development

```bash
uv sync
uv run pytest
```

## Credits

The debug overlay workflow is adapted from the bug-report capture UI in `dungeons-below` and uses [html2canvas](https://html2canvas.hertzen.com/) (MIT) and [pywhispercpp](https://github.com/absadiki/pywhispercpp).
