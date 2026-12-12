# Takarir AI: Auto-Typeset — Aegisub Automation 4 Plugin

Automatically typesets and translates in-video signs from a `{\clip(m ...)}` template line in Aegisub. Uses `ffmpeg`/`ffprobe` for frame & high-res sign crop extraction, pure-Lua 5.1 perspective geometry math (`\org`, `\frz`, `\fax`, `\frx`, `\fry`), and AI vision (`agy` CLI or Gemini REST API fallback) to generate a Layer 0 cover mask and Layer 1 perspective-matched text lines.

Supports **macOS**, **Linux**, and **Windows**.

## Example Workflow

| 1. Source | 2. Clipped (`\clip`) | 3. Processed with Takarir AI: Auto-Typeset |
| :---: | :---: | :---: |
| ![Source](./assets/example-1-source.jpg) | ![Clipped](./assets/example-2-clipped.jpg) | ![Auto-Typeset Result](./assets/example-3-result.jpg) |
| ![Handwritten Source](./assets/example-2-1-source.jpg) | ![Handwritten Clipped](./assets/example-2-2-clipped.jpg) | ![Handwritten Auto-Typeset Result](./assets/example-2-3-result.jpg) |

## Requirements

1. **Aegisub** (Automation 4 / Lua 5.1) with a video loaded.
2. **`ffmpeg` and `ffprobe`** installed and available on `PATH` (or standard locations):
   - **macOS:** `brew install ffmpeg` (`/opt/homebrew/bin` or `/usr/local/bin`)
   - **Windows:** `winget install Gyan.FFmpeg` (or `C:\ffmpeg\bin\`)
   - **Linux:** `sudo apt install ffmpeg` (`/usr/bin`)
3. **AI Vision Backend** (at least one):
   - **`agy` CLI** (recommended): `agy login`
   - **Gemini REST API fallback:** Set `GEMINI_API_KEY` in your environment or paste it in the plugin dialog (uses `gemini-2.5-flash` via `curl` / `curl.exe`).

## Installation

### macOS

```bash
mkdir -p ~/Library/Application\ Support/Aegisub/automation/autoload/
cp takarir-typeset.lua ~/Library/Application\ Support/Aegisub/automation/autoload/
```

### Windows

```powershell
New-Item -ItemType Directory -Force -Path "$env:APPDATA\Aegisub\automation\autoload" | Out-Null
Copy-Item .\takarir-typeset.lua "$env:APPDATA\Aegisub\automation\autoload\takarir-typeset.lua"
```

### Linux

Copy `takarir-typeset.lua` to `~/.aegisub/automation/autoload/`.

Restart Aegisub (or click **Automation → Automation... → Rescan Autoload Dir**).

## Usage

1. Open your video and `.ass` subtitle file in Aegisub, and seek to the frame where the sign is clearly visible.
2. Create or select a dialogue line covering the sign's timing, and draw a **4-point (or N-point) rectangular `{\clip(m ...)}` polygon** around the sign using Aegisub's Rectangular/Vector Clip tool.
3. With that line selected/active, run **Automation → Takarir AI: Auto-Typeset**.
4. Configure options in the dialog:
   - **Target Language:** `Indonesian` (default), `English`, or `Keep Original (Clean + Restyle)`.
   - **Mode:** `Cover Mask + Perspective Text` (default), `Cover Mask Only (Layer 0)`, or `Perspective Text Only (No Mask)`.
   - **Model (`agy`):** `gemini-4-neon-low` (default), `gemini-4-neon-medium`, or `gemini-4-carbon-low`.
   - **Mask Edge Blur:** Default `1.4`.
   - **Auto-match font, outline & shadow:** Enabled by default. Automatically matches the sign's typography (`sans`, `sans_rounded`, `serif`, `condensed`, `heavy_display`, `handwritten`, `mono`), outline (`\bord`/`\3c`), letter spacing (`\fsp`), blur, and crisp or soft-diffused drop shadows (duplicating a blurred Layer 1 shadow beneath Layer 2 foreground text).
   - **Auto-download Google Fonts (install + fonts/):** Enabled by default. Automatically downloads static `.ttf` Google Fonts (`Lato`, `Rounded Mplus 1c`, `PT Serif`, `Bebas Neue`, `Anton`, `Patrick Hand`, `Share Tech Mono`) into your OS user Fonts folder (`~/Library/Fonts` on macOS, `%LOCALAPPDATA%\Microsoft\Windows\Fonts` on Windows, `~/.local/share/fonts` on Linux) and copies them to `<script_dir>/fonts/` for easy MKV muxing. Gracefully falls back to built-in OS fonts if offline.
   - **Gradient (`Auto`, `Horizontal`, `Vertical`, `Off`) & Gradient strip (px):** Defaults to `Auto` (`6 px` strip size, range `2–30`). Samples a 15×15 grid inside the `\clip` quad via `ffmpeg`, filters out ink/text/borders using a 12-unit luma histogram, runs 2D plane regression to pick Horizontal vs. Vertical automatically (or forces your chosen direction), and emits flush integer `\clip(x1,y1,x2,y2)` strips (capped at 120 strips) with 5-stop piecewise-linear `\c&HBBGGRR&` colors. Text blocks also inherit matching lighting gradients when a real surface gradient is detected.
   - **GEMINI_API_KEY:** Optional fallback (pre-filled from environment if set).
5. Click **Auto-Typeset**. The plugin will:
   - Extract the full frame and a `+48px`-padded sign crop via `ffmpeg`.
   - Solve perspective angles (`\org`, `\frz`, `\fax`, `\frx`, `\fry`) from the `\clip` polygon.
   - Query the AI vision backend for background mask color, text blocks, fonts, colors, and normalized positions.
   - Comment out the original `\clip` template line and insert the Layer 0 cover mask (`\p1`) and Layer 1 perspective text lines with a single Undo point (`Cmd+Z` / `Ctrl+Z`).
