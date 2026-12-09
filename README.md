# DiskGuard

Native macOS menu bar utility (Swift 6 + SwiftUI + AppKit, zero external dependencies) that tracks available disk space at a glance and alerts you with a live floating HUD whenever a process writes more than **100 MB**—showing both **origin** (process, parent lineage, source file/download URL) and **destination** (volume + file/folder path).

## Features

- **Menu Bar Space Indicator**: Compact drive icon + monospaced tabular available space (APFS-aware), tinting amber/red on low space and orange during an active large write.
- **APFS-Aware Storage Popover**: Displays *Available* (Finder / important usage), *Strictly Free* (`statfs`), and *Purgeable* capacity for internal and mounted external volumes, with one-click Reveal and Eject actions.
- **Live >100 MB Write Popup (Floating HUD + Optional macOS Notification)**:
  - **Origin**: App icon, process name, PID, ancestor lineage (e.g., `Ghostty → zsh`), plus best-effort source provenance (open read-only source file for copies/transcodes or `kMDItemWhereFroms` URL for downloads).
  - **Destination**: Target volume badge + human-readable path (automatically collapsing multi-file writes into `~/dir (N files)` without collapsing to broad roots like `~` or `/`).
  - **One-Click Controls**: Reveal destination in Finder, Pause (`SIGSTOP`) / Resume (`SIGCONT`) a runaway writer (with critical macOS daemon protection and automatic resume on dismiss/quit), Mute app, Ignore folder, or Dismiss.
- **Zero-Root Default Architecture**: Uses `proc_pid_rusage(RUSAGE_INFO_V6)` (`ri_logical_writes` + `ri_diskio_byteswritten` tracked separately to avoid page-cache double-counting), `proc_pidinfo(PROC_PIDLISTFDS / PROC_PIDFDVNODEPATHINFO)` with XNU `FREAD`/`FWRITE` flags, and a passive `FSEvents` correlator—no restricted Endpoint Security entitlement required.
- **Single-Instance & Low Overhead**: Enforces one running instance via bundle ID + `flock`, caches immutable process metadata per `(pid, startAbsTime)`, and runs all polling off `@MainActor`.

## Build & Run

```bash
# Run unit + live 105 MB macOS integration tests
swift test

# Build standalone signed DiskGuard.app bundle (LSUIElement menu bar app + AppIcon.icns)
./scripts/build-app.sh

# Launch into the top menu bar
open build/DiskGuard.app

# Launch with an immediate simulated >100 MB HUD preview
./build/DiskGuard.app/Contents/MacOS/DiskGuard --test-alert
```

To keep DiskGuard running across reboots with **Launch at Login**, copy `build/DiskGuard.app` into `/Applications/`.

## Architecture

- `Sources/DiskGuardCore/`: Testable core library (`VolumeSpaceMonitor`, `LibProcInspector`, `FSEventsTracker`, `DestinationResolver`, `WriteSessionTracker`, `Models`).
- `Sources/DiskGuardApp/`: Native macOS menu bar UI (`DiskGuardApp`, `DiskGuardViewModel`, `MenuBarPopoverView`, `WriteAlertPanel`, `SettingsView`, `PreferencesStore`).
- `Tests/DiskGuardCoreTests/`: 14 Swift Testing unit & live integration tests covering `proc_listallpids`, buffered+flush non-double-counting, slow writes, pause/resume safety, FSEvents zero-growth filtering, APFS ignore rules, and live 105 MB write attribution.
- `scripts/`: Standalone release `.app` bundler (`build-app.sh`) and `.icns` generator (`generate-icon.swift`).
