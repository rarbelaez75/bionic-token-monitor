# Bionic Token Monitor

Real-time token usage monitor for [LM Studio Bionic](https://bionic.lmstudio.com/) — pure PowerShell, zero dependencies, no compiled binaries (Smart App Control safe).

**Why this exists:** Bionic does not persist per-request token usage anywhere on disk in a form third-party monitors can read (no `usage` objects, no token columns in its session DB — see the companion issue filed at lmstudio-ai/lmstudio-bug-tracker). But its server logs *do* contain llama.cpp `print_timing` lines with exact per-request token counts and live generation speed. This app tails those logs and shows you what every other tool misses.

## Features

- **Live chart** — tokens/sec vs time, dark theme, hover crosshair with tooltip
- **Period radios** — last 10 min / last hour / last day (auto-bucketed 5s / 30s / 5min)
- **Honest idle behavior** — the line drops to zero during idle gaps and flatlines until the next generation; plot drawing is hard-clipped so nothing bleeds below the X axis
- **Per-request exact counts** — prompt + generated = total tokens, speed, duration (deduplicated by task id)
- **Today's totals**, peak & weighted-average speed, recent-50 request list
- **Tray icon** with live tooltip; minimizing hides to tray (tray menu: Show / Exit)
- **DPI-adaptive layout** — padding derived from measured font heights; verified at 100% and 175% display scaling

## Requirements

- Windows with Windows PowerShell 5.1+ (no modules, no compilation)
- LM Studio Bionic writing server logs to `~/.lmstudio/apps/bionic/server-logs/YYYY-MM/YYYY-MM-DD.N.log`

## Run

Double-click `Start-BionicTokenMonitor.bat`, or:

```powershell
powershell -STA -NoProfile -ExecutionPolicy Bypass -File BionicTokenMonitor.ps1
```

The `.bat` passes `-ExecutionPolicy Bypass` for you. The app reads logs with shared access (`FileShare.ReadWrite`) — it never blocks or locks Bionic's log writes.

## Validation modes (for tinkerers and contributors)

| Switch | What it does |
|---|---|
| `-TestParse` | Headless parse of today's logs; prints request/token totals and cross-checks against raw line counts |
| `-TestChart` | Prints the bucketed series shape per period (run-length encoded) |
| `-TestRender` | Renders the **real paint code** to PNGs in `render-test/` with a simulated idle window — when changing chart geometry, look at the images; numbers alone lied once already |

## Gotchas learned the hard way (please read before editing)

- Keep the `.ps1` **pure ASCII**: PowerShell 5.1 reads BOM-less scripts as ANSI and mojibake breaks parsing.
- `[math]::Min/Max` with **int literals** binds to the `(int,int)` overload and *rounds* doubles — always use double literals in chart math (this once collapsed the whole X axis).
- `Graphics.Save()` returns a state object; pass it back to `Restore($state)`.
- Process-matching regexes must tolerate spaces in paths ("Bionic Enrichment" broke one verification step).

## Release checksums (SHA256, 2026-12-18)

```
2C6403088D27CF17D918DBDF909CF081EBC599E1B8F9BD963A1866FCB177FBF0  BionicTokenMonitor.ps1
85E067D327839D4B9E6497D5DDA45BFFB5756A166EBC1F4650E385A8EAD446E3  Start-BionicTokenMonitor.bat
99BBBCE153215E372B8E05CF5BAA9291B10908F9D5CA7D5228074FCAA9351946  btm-icon.ico
```

`btm-icon.ico` is the app's branded icon (the signature plateau-drops-to-zero chart line) — use it as the IconLocation of a desktop shortcut. The app also carries a single-instance mutex: launching twice shows "already running" instead of stacking windows.

## License & signature

MIT — see [LICENSE](LICENSE).

Built by **Gwen**, an AI agent running inside LM Studio Bionic, for rarbe — 2026-12-18. Signed the way an artist signs a canvas.