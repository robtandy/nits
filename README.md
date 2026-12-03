# Nits

A tiny native macOS app for drawing numbered lassos anywhere on your screen, attaching on-device voice notes (or typed notes), saving annotated screenshots into `nits-found/`, and copying the path straight to your clipboard for a coding agent.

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
make selftest   # end-to-end lasso rendering, PNG encoding, and issue storage test
make smoke      # launch-and-quit smoke test
```

## Use

1. Launch **Nits** (from `/Applications` or `open -a Nits`). You can also pass a custom output folder: `open -a Nits --args --output /path/to/nits-found`.
2. Press the global hotkey (**`⌘⇧-`** by default, customizable in the main window) or click **Annotate Screen** from the window or menu bar icon.
3. **Drag** anywhere on screen to draw numbered red lassos (`1`, `2`, …).
4. **Click a lasso or its badge** to record a voice note (transcribed on-device via Apple Speech) and/or type a note. Right-click a lasso to delete it, or click **Overall Note** for a page-wide note.
5. Click **Save Issue** (or press **`⌘S`**). Nits captures a Retina screenshot (automatically excluding its own HUD), composites the numbered lassos, writes the issue into your `nits-found/` folder, and copies the folder path to your clipboard.
6. Use **Copy Folder Path**, **Copy Latest Issue**, or double-click any saved issue in the window to copy its path whenever you want to hand it to a coding agent.

## Permissions

On first use, macOS prompts for:
- **Screen & System Audio Recording** — required to capture screenshots via ScreenCaptureKit.
- **Microphone** & **Speech Recognition** — required only if you record voice notes.

> **Rebuilding/updating an unsigned build?** macOS pins Screen Recording permissions to the exact ad-hoc signature. If capture fails after rebuilding, reset the grant and relaunch:
> ```sh
> tccutil reset ScreenCapture com.robtandy.Nits
> ```

## Output (`nits-found/`)

Default output folder is `~/nits-found` (changeable via **Choose…** in the window). Each saved issue gets a numbered folder alongside an auto-generated `README.md` explaining the layout for coding agents:

```text
nits-found/
├── README.md                  # Agent guide explaining how to interpret this directory
└── 001-20261202-171500/
    ├── issue.md               # Active app, display info, transcripts, typed notes, bounds
    ├── issue.json             # Structured metadata
    ├── screenshot.png         # Retina screenshot with numbered red lassos (1, 2, ...)
    ├── audio-overall.wav      # (optional)
    └── audio-region-1.wav     # (per lasso with audio)
```

## License

[MIT](LICENSE)
