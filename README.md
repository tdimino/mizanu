# Mizanu (`𐘻𐘍𐘯` · `MI-ZA-NU`)

Native macOS menu bar utility (Swift 6 + SwiftUI + AppKit, zero external dependencies) that weighs your Mac's available disk space at a glance and alerts you with a live floating HUD whenever more than **100 MB** is written or freed—showing both **origin** (process, parent lineage, source file/download URL) and **destination** (volume + file/folder path).

> **Name:** **Mizanu** (*mīzānu*, Linear A `MI-ZA-NU` `𐘻𐘍𐘯`, "scales, balance")—rendered via Kaphtor's **Melitz** engine (root `K0162` `*mVzVn-`, score `-0.087`, *pattern attested* across Ugaritic *mzn*, Punic *mʾzn*, Hebrew *mōʾznayim*, Eblaite *wa-za-núm*, Arabic *mīzān*, and Geʿez *mazzana*). Reconstructed Minoan is hypothetical under Cyrus H. Gordon's Northwest Semitic hypothesis.

## Features

- **Menu Bar Space Indicator**: Compact drive icon + monospaced tabular available space (APFS-aware), tinting amber/red on low space, orange during an active large write, and teal during an active large deletion.
- **APFS-Aware Storage Popover**: Displays *Available* (Finder / important usage), *Strictly Free* (`statfs`), and *Purgeable* capacity for internal and mounted external volumes, with one-click Reveal and Eject actions.
- **Distinct Styling for Writes vs. Deletions / Space Freed**:
  - **Large Writes (≥100 MB consumed)**: Warm **orange** HUD & popover badges (`LARGE WRITE` / `WRITTEN`), `+MB` counter, `ORIGIN` → `DESTINATION`, orange drive icon in the menu bar.
  - **Deletions & Space-Reclaiming Compactions (≥100 MB freed)**: Cool **teal/mint** HUD & popover badges (`DELETING` / `SPACE FREED`), `−MB` counter (*plus `Rewrote X` when a log strip or SQLite `VACUUM` frees net space*), `DELETED BY` → `DELETED FROM`, teal trash icon in the menu bar.
- **Live >100 MB Activity Popup (Floating HUD + Optional macOS Notification)**:
  - **Origin**: App icon, process name, PID, ancestor lineage (e.g., `Ghostty → zsh`), plus best-effort source provenance (open read-only source file for copies/transcodes or `kMDItemWhereFroms` URL for downloads).
  - **Destination**: Target volume badge + human-readable path (automatically collapsing multi-file bursts into `~/dir (N files)` without collapsing to broad roots like `~` or `/`).
  - **One-Click Controls**: Reveal destination in Finder, Pause (`SIGSTOP`) / Resume (`SIGCONT`) a runaway writer (with critical macOS daemon protection and automatic resume on dismiss/quit), Mute app, Ignore folder, or Dismiss.
- **Zero-Root Default Architecture**: Uses `proc_pid_rusage(RUSAGE_INFO_V6)` (`ri_logical_writes` + `ri_diskio_byteswritten` tracked separately to avoid page-cache double-counting), `proc_pidinfo(PROC_PIDLISTFDS / PROC_PIDFDVNODEPATHINFO)` with XNU `FREAD`/`FWRITE` flags, lightweight `statfs` free-block deltas, and a passive `FSEvents` correlator—no restricted Endpoint Security entitlement required.
- **Single-Instance & Low Overhead**: Enforces one running instance via bundle ID + `flock`, caches immutable process metadata per `(pid, startAbsTime)`, and runs all polling off `@MainActor`.

## Build & Run

```bash
# Run all 17 unit & live 105 MB macOS integration tests
swift test

# Build standalone signed Mizanu.app bundle (LSUIElement menu bar app + AppIcon.icns)
./scripts/build-app.sh

# Launch into the top menu bar
open build/Mizanu.app

# Launch with an immediate simulated >100 MB HUD preview
./build/Mizanu.app/Contents/MacOS/Mizanu --test-alert
```

To keep Mizanu running across reboots with **Launch at Login**, copy `build/Mizanu.app` into `/Applications/`.

## Architecture

- `Sources/MizanuCore/`: Testable core library (`VolumeSpaceMonitor`, `LibProcInspector`, `FSEventsTracker`, `DestinationResolver`, `WriteSessionTracker`, `Models`).
- `Sources/MizanuApp/`: Native macOS menu bar UI (`MizanuApp`, `MizanuViewModel`, `MenuBarPopoverView`, `WriteAlertPanel`, `SettingsView`, `PreferencesStore`).
- `Tests/MizanuCoreTests/`: 17 Swift Testing unit & live integration tests covering `proc_listallpids`, buffered+flush non-double-counting, slow writes, pause/resume safety, FSEvents zero-growth filtering, APFS ignore rules, bulk deletions, space-reclaiming compactions, Trash attribution, and live 105 MB write attribution.
- `scripts/`: Standalone release `.app` bundler (`build-app.sh`) and `.icns` generator (`generate-icon.swift`).
