# Mizanu (`𐘻𐘍𐘯` · `MI-ZA-NU`)

Native macOS menu bar utility (Swift 6 + SwiftUI + AppKit, zero external dependencies) that weighs your Mac's available disk space at a glance and alerts you with a live floating HUD whenever more than **100 MB** is written or freed—showing both **origin** (process, parent lineage, source file/download URL) and **destination** (volume + file/folder path).

> **Name:** **Mizanu** (*mīzānu*, Linear A `MI-ZA-NU` `𐘻𐘍𐘯`, "scales, balance")—rendered via Kaphtor's **Melitz** engine (root `K0162` `*mVzVn-`, score `-0.087`, *pattern attested* across Ugaritic *mzn*, Punic *mʾzn*, Hebrew *mōʾznayim*, Eblaite *wa-za-núm*, Arabic *mīzān*, and Geʿez *mazzana*).

## Screenshots

### Menu Bar & APFS Storage Popover

![Mizanu menu bar popover showing APFS storage breakdown and color-coded write and deletion activity](assets/popover-preview.png)

### Floating HUD: Large Writes vs. Deletions & Space Freed

![Mizanu floating HUD comparing orange Large Write alerts and teal Space Freed deletion alerts](assets/hud-alerts-preview.png)

## Features

- **Menu Bar Space Indicator**: Compact drive icon + monospaced tabular available space (APFS-aware), tinting amber/red on low space, orange during an active large write, and teal during an active large deletion.
- **APFS-Aware Storage Popover**: Displays *Available* (Finder / important usage), *Strictly Free* (`statfs`), and *Purgeable* capacity for internal and mounted external volumes, with one-click Reveal and Eject actions.
- **Distinct Styling for Writes vs. Deletions / Space Freed**:
  - **Large Writes (≥100 MB consumed)**: Warm **orange** HUD (`LARGE WRITE` / `WRITE COMPLETE`) & popover (`WRITING` / `WRITTEN`) badges, `+MB` counter, `ORIGIN` → `DESTINATION`, orange drive icon in the menu bar.
  - **Deletions & Space-Reclaiming Compactions (≥100 MB freed)**: Cool **teal** HUD (`DELETING` / `SPACE FREED`) & popover (`DELETING` / `FREED`) badges, `−MB` counter (*plus `Rewrote X` when a log strip or SQLite `VACUUM` frees net space*), `DELETED BY` → `DELETED FROM`, teal trash icon in the menu bar.
- **Live >100 MB Activity Popup (Floating HUD + Optional macOS Notification)**:
  - **Origin**: App icon, process name, PID, ancestor lineage (e.g., `Ghostty → zsh`), plus best-effort source provenance (open read-only source file for copies/transcodes or `kMDItemWhereFroms` URL for downloads).
  - **Destination**: Target volume badge + human-readable path (automatically collapsing multi-file bursts into `~/dir (N files)` without collapsing to broad roots like `~` or `/`).
  - **One-Click Controls**: Reveal destination / open parent folder in Finder, Pause (`SIGSTOP`) / Resume (`SIGCONT`) a runaway writer (with critical macOS daemon protection and automatic resume on dismiss/quit), Mute app, Ignore folder, or Dismiss.
- **Zero-Root Default Architecture**: Uses `proc_pid_rusage(RUSAGE_INFO_V6)` (`ri_logical_writes` + `ri_diskio_byteswritten` tracked separately to avoid page-cache double-counting), `proc_pidinfo(PROC_PIDLISTFDS)` + `proc_pidfdinfo(PROC_PIDFDVNODEPATHINFO)` with XNU `FREAD`/`FWRITE` flags, lightweight APFS-container-deduplicated & VM-swap-invariant `statfs` free-block deltas, and a passive `FSEvents` correlator—no restricted Endpoint Security entitlement required.
- **Agent-Friendly Daily Activity Log & Headless CLI**: Appends every completed write or deletion burst ≥ **10 MB** (configurable quiet log floor) to daily JSONL files at `~/Library/Application Support/Mizanu/logs/YYYY-MM-DD.jsonl` with automatic 30-day pruning, hydrates recent alerted popover history across restarts, and exposes a zero-GUI CLI (`top`, `summary`, `search`, `paths` with `--json`) directly inside the `Mizanu` binary.
- **Single-Instance & Low Overhead**: Enforces one running instance via bundle ID + `flock`, caches immutable process metadata per `(pid, startAbsTime)`, and runs all polling off `@MainActor`.

## Daily Activity Log & Agent CLI

Mizanu writes completed bursts ≥ **10 MB** (configurable quiet log floor) to daily `0600` JSONL files at `~/Library/Application Support/Mizanu/logs/YYYY-MM-DD.jsonl` (30-day retention) and embeds a zero-GUI CLI inside the app binary:

```bash
# Optional: symlink onto your PATH
ln -sf /Applications/Mizanu.app/Contents/MacOS/Mizanu ~/.local/bin/mizanu
# Or from the repo root after ./scripts/build-app.sh:
ln -sf "$PWD/build/Mizanu.app/Contents/MacOS/Mizanu" ~/.local/bin/mizanu

mizanu top --kind=write --limit=15            # biggest writes today (--json for agents)
mizanu summary --group-by=folder --days=7     # totals grouped by process, folder, or volume
mizanu search codex --kind=write --json       # search process, lineage, volume, URL, or path
mizanu paths --json                           # list daily JSONL log files
```

See [docs/activity-logging.md](docs/activity-logging.md) for the full JSONL schema, CLI flags, exit codes, and agent recipes.

## Build & Run

Requires **macOS 15.0+** and **Swift 6** (Xcode 16+ / Command Line Tools). By default `build-app.sh` ad-hoc signs (`-`); set `MIZANU_SIGN_IDENTITY="Apple Development: ..."` to preserve TCC & Login Items across rebuilds.

```bash
# Run all unit & live 105 MB macOS integration tests
swift test

# Build standalone signed Mizanu.app bundle (LSUIElement menu bar app + AppIcon.icns)
./scripts/build-app.sh

# Launch into the top menu bar
open build/Mizanu.app

# Preview the HUD directly (quit any running instance first, or use the popover bell menu)
./build/Mizanu.app/Contents/MacOS/Mizanu --test-alert
```

To keep Mizanu running across reboots with **Launch at Login**, copy `build/Mizanu.app` into `/Applications/`.

## Architecture

- `Sources/MizanuCore/`: Testable core library (`VolumeSpaceMonitor`, `LibProcInspector`, `FSEventsTracker`, `DestinationResolver`, `WriteSessionTracker`, `ActivityLogStore`, `ActivityLogCLI`, `Models`).
- `Sources/MizanuApp/`: Native macOS menu bar UI (`MizanuApp`, `MizanuViewModel`, `MenuBarPopoverView`, `WriteAlertPanel`, `SettingsView`, `PreferencesStore`, `DesignTokens`).
- `Tests/MizanuCoreTests/`: 30 Swift Testing unit & live integration tests covering `proc_listallpids`, buffered+flush non-double-counting, slow writes, pause/resume safety, FSEvents zero-growth filtering, APFS ignore rules, bulk deletions, oscillation resistance, sleep/unmount safety, space-reclaiming compactions, Trash attribution, daily JSONL persistence/pruning/permissions, headless CLI validation & queries, and live 105 MB write attribution.
- `docs/`: Daily activity log schema and headless agent CLI reference ([activity-logging.md](docs/activity-logging.md)).
- `scripts/`: Standalone release `.app` bundler (`build-app.sh`) and `.icns` generator (`generate-icon.swift`).
