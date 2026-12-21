# Nits

A native macOS app for capturing visual **nits** anywhere on your screen — using red lassos and a coarse yellow text highlighter, quick preset messages (like `"Delete this."`) or on-device voice notes — and saving them into `nits-found/` with a 1-click **Copy Path** button for coding agents.

Zero external dependencies — built directly with `swiftc`, AppKit, ScreenCaptureKit, and Apple's on-device Speech framework (macOS 14+).

## Build & Install

Requires Xcode Command Line Tools (`xcode-select --install`).

```sh
make            # build build/Nits.app
make install    # install into /Applications/Nits.app (or ~/Applications)
make universal  # universal arm64 + x86_64 build
make release    # universal build + zip in dist/
```

Run tests:

```sh
make selftest   # end-to-end lasso + highlight rendering and nit storage test
make smoke      # launch-and-quit smoke test
```

## Workflow

1. Launch **Nits** (`open -a Nits`, or pass a custom folder: `open -a Nits --args --output /path/to/nits-found`).
2. Press a global hotkey from any app (both customizable under **Settings & Saved Nits**):
   - **`⌃⌘1`** (`Ctrl + Cmd + 1`) — **Lasso** (red freehand lasso)
   - **`⌃⌘2`** (`Ctrl + Cmd + 2`) — **Highlight** (coarse yellow text highlighter)
3. Drag to draw a lasso or highlight. Each stroke **captures its own screenshot immediately** (the target **Window** by default, or **Desktop** via the dropdown) and appends it downward into the current nit's list inside the single Nits window.
4. Edit notes right inside the **right-side drawer** — click a preset button (e.g. `"Delete this."`, `"Fix typo"`, …), record an on-device voice note, or type directly in the text box.
   - Set **Default:** to auto-stamp every new lasso/highlight without opening the drawer.
5. Scroll, switch tabs, or switch apps — the **Nits window floats on top** until you click **Save Nit** (or **Discard**).
   - Click any mark in the list (or **Overall Note**) to inspect/edit it in the right-side drawer, delete marks, or click **`«`** to collapse the drawer.
6. Click **Save Nit** to write the nit into `nits-found/` and auto-copy the folder path to your clipboard (or use **Copy Folder Path** / **Copy Latest Nit** anytime).

## Output (`nits-found/`)

Default output folder is `~/nits-found` (changeable via **Choose…**). Each saved nit gets its own numbered folder alongside an auto-generated `README.md` explaining the layout for coding agents:

```text
nits-found/
├── README.md                  # Agent guide explaining how to interpret this directory
└── 001-20261203-113000/
    ├── README.md              # Agent guide for this individual nit directory
    ├── nit.md                 # Overall note + numbered marks, screenshots, transcripts, notes, bounds
    ├── nit.json               # Full structured metadata
    ├── mark-01-lasso.png      # Individual window/desktop screenshot for Mark 1
    ├── mark-02-highlight.png  # Individual window/desktop screenshot for Mark 2
    ├── audio-overall.wav      # (optional)
    └── audio-mark-01.wav      # (optional)
```

## Permissions & Voice Transcription

On first use, macOS prompts for **Screen & System Audio Recording** (screenshots) and **Microphone** (voice notes).

- **Bundled `whisper.cpp` (MIT, zero external installs):** `make` bundles a self-contained `whisper-cli` + `ggml` libraries directly inside `Nits.app/Contents/Resources/whisper/`. On a fresh Mac, Nits automatically downloads the open-source `ggml-base.en.bin` model (~148 MB) once into `~/Library/Application Support/nits/models/` on first voice note — works 100% offline with Siri & Dictation disabled.
- **Voice → Text Box:** Transcribed speech drops straight into the note text box so you can edit it immediately.

If you rebuild an unsigned binary and macOS stops allowing capture, reset the grant and relaunch:

```sh
tccutil reset ScreenCapture com.robtandy.Nits
```

## License

[MIT](LICENSE)
