# Antigravity Context Pill

A tiny, zero-dependency **Windows floating context monitor & auto-compactor** for **Google Antigravity**.

Sits as an always-on-top Obsidian Glass pill near the top of your screen, reading exact `input_tokens` and `cache_read_tokens` directly from Antigravity's local `transcript.jsonl` logs — **zero extra LLM tokens, zero RPC setup, zero Electron/Node overhead.**

## Features

- **Exact live token meter:** Shows `%`, `used/256K`, **`~Nm` msgs left**, status dot (green → amber → red), and progress bar with threshold tick mark.
- **Real Auto-Compact (`AUTO` / `MANUAL`):** When your active chat crosses your threshold (`50%`–`90%`) **and Antigravity is the focused window**, it displays a **1-second cancelable countdown**, then sends `/compact` + `Enter` with a 90s cooldown so it never loops or types into other apps.
- **Expanded Obsidian Glass drawer (`▾`):**
  - **KPIs:** `USED / free`, `CACHE HIT %` (`in` / `out`), `BURN / TURN` (`~X turns`), and **`MSGS LEFT`** (scans `USER_INPUT` deltas in the active chat with an 8-chat historical average fallback; hover for `to threshold` vs `to 256K`).
  - **Sparkline chart:** Live growth over the last 14 turns with a dashed threshold line.
  - **Auto-compacts counter**, **`Only over Antigravity`** auto-hide toggle, **`Copy /compact`**, and **`Compact Now`**.
- **Draggable** anywhere on screen.
- **Syncs** with `antigravity-context-monitor` if installed (`compact-helper.json`).

## Requirements

- Windows 10 / 11
- PowerShell 5.1+ (built into Windows)
- Google Antigravity (reads `%USERPROFILE%\.gemini\antigravity\brain\...\transcript.jsonl`)

## Quick Start

```powershell
git clone https://github.com/amralhakim/antigravity-context-pill.git
cd antigravity-context-pill
.\start_context_pill.vbs
```

Or run directly in PowerShell:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File .\context_pill.ps1
```

To launch automatically on Windows boot, place a shortcut to `start_context_pill.vbs` in:
```
%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup
```

## Notes

- All data stays 100% local on your machine.
- `config.json` stores your threshold (`thresholdPct`), `autoCompact`, and `onlyInAgy` preferences locally.
- Auto-compact only sends `/compact` when `GetForegroundWindow()` belongs to `Antigravity.exe` so it will never paste into another app.

## License

MIT
