# Daily Activity Logging & Agent CLI Reference

Mizanu maintains a lightweight, append-only daily JSONL ledger of significant disk writes, bulk deletions, and space-reclaiming compactions, paired with a zero-GUI CLI compiled directly into the `Mizanu` binary.

## Storage & Retention

| Property | Value |
| --- | --- |
| Directory | `~/Library/Application Support/Mizanu/logs/` (`0700`) |
| Daily files | `YYYY-MM-DD.jsonl` (local calendar date, `0600`, atomic `O_APPEND \| O_CLOEXEC \| O_NOFOLLOW`) |
| Quiet log floor | Default **10 MB** (configurable in **Settings → Activity Log & CLI**: `Alerts Only`, `5 MB`, `10 MB`, `25 MB`, `50 MB`, `100 MB`; automatically kept below the alert threshold) |
| Live popup threshold | Default **100 MB** (`"alerted": true` in JSONL) |
| Retention | **30 days** (strict Gregorian `YYYY-MM-DD.jsonl` files older than `retentionDays` are pruned on startup and daily append; non-date files are never touched) |
| Popover hydration | Recent alerted entries (`alerted: true`) hydrate the menu bar popover on launch off `@MainActor`. Clicking **Clear** sets a `historyClearedAt` cutoff for the UI without deleting JSONL logs. |

### Recording Lifecycle

- **Alerted writes & deletions (`≥ thresholdBytes`)**: Logged when the session finishes (idle or process exit) with `"alerted": true`. If a user manually dismisses a live HUD popup, Mizanu keeps tracking the session silently and logs the final total on completion.
- **Quiet bursts (`logThresholdBytes ≤ size < thresholdBytes`)**: Logged silently on completion with `"alerted": false` without firing a HUD popup or notification, so cumulative disk usage from smaller repeated bursts is still visible in daily summaries.
- **Compactions & bulk deletions**: Space-reclaiming rewrites (e.g., SQLite `VACUUM`, log stripping) are logged once with `kind: "deletion"`, `bytesFreed`, and `bytesWritten` (rewritten bytes). Pure bulk deletions preserve `peakNetFreedBytes` so concurrent writes during the idle window cannot shrink the logged total.
- **Graceful shutdown & exclusions**: App quit and toggling monitoring off flush in-flight sessions meeting alert or quiet floors. Muted processes and ignored destination folders are pruned from both alerted and quiet tracking so excluded paths never leak into the log.

## JSONL Record Schema

Each line is a single newline-terminated JSON object encoded with sorted keys, fractional-second ISO-8601 UTC timestamps, and unescaped path slashes (ready for `rg`, `jq`, or `python3`):

```json
{"alerted":true,"bytesFreed":0,"bytesWritten":250000000,"destinationDirectory":"/Users/you/.codex/sessions","destinationPath":"/Users/you/.codex/sessions/rollout.jsonl","displayPath":"~/.codex/sessions/rollout.jsonl","durationSeconds":3.1,"executablePath":"/usr/local/bin/codex","fileCount":1,"id":"9A4F7B12-1B42-4F55-9A9C-3E8A7D9B41C0","kind":"write","localDate":"2026-12-09","parentChain":["Ghostty","zsh"],"peakBytesPerSecond":80000000,"pid":777,"processName":"codex","sourcePath":null,"sourceURL":null,"timestamp":"2026-12-09T23:05:12.418Z","volumeName":"Macintosh HD"}
```

| Field | Type | Description |
| --- | --- | --- |
| `id` | `string` (UUID) | Unique session identifier |
| `timestamp` | `string` (ISO-8601) | Completion timestamp in UTC with fractional seconds |
| `localDate` | `string` (`YYYY-MM-DD`) | Local calendar date matching the daily `.jsonl` filename |
| `kind` | `"write"` \| `"deletion"` | Disk write vs. deletion / space-reclaiming compaction |
| `alerted` | `bool` | `true` if the burst crossed the live popup threshold; `false` for quiet log floor |
| `bytesWritten` | `uint64` | Total bytes written during the session (SI decimal bytes) |
| `bytesFreed` | `uint64` | Net bytes reclaimed on the volume (non-zero for deletions/compactions) |
| `peakBytesPerSecond` | `number` | Peak observed write or reclaim throughput (bytes/sec) |
| `durationSeconds` | `number` | Session duration rounded to 0.1s |
| `processName` | `string` | App/process name (`Finder / Trash` or `Filesystem Cleanup` for pure unattributed deletions) |
| `pid` | `int32` | Process ID (`-1` for synthetic volume-level deletions) |
| `executablePath` | `string` | Full executable path (empty for synthetic deletions) |
| `bundlePath` | `string?` | Owning `.app` bundle path, if any |
| `parentChain` | `string[]` | Ancestor lineage (e.g., `["Ghostty", "zsh"]`) |
| `sourcePath` | `string?` | Open read-only input file path for copies/transcodes, when detected |
| `sourceURL` | `string?` | `kMDItemWhereFroms` download origin URL, when present |
| `destinationPath` | `string` | Primary written/deleted file or folder path |
| `destinationDirectory` | `string` | Parent directory path used for `--group-by folder` aggregation |
| `displayPath` | `string` | Home-abbreviated path (collapses multi-file bursts into `~/dir (N files)`) |
| `volumeName` | `string` | Target volume display name (e.g., `Macintosh HD`) |
| `fileCount` | `int` | Number of distinct files touched in the burst |

## Headless CLI Reference

CLI invocations exit inside `main()` before `NSApplication` initializes—instant startup, zero GUI flash, `SIGPIPE`-safe pipe writes, and no conflict with the running menu bar app's single-instance lock.

```bash
# Symlink onto PATH (if installed in /Applications)
ln -sf /Applications/Mizanu.app/Contents/MacOS/Mizanu ~/.local/bin/mizanu
# Or from the repo root after ./scripts/build-app.sh
ln -sf "$PWD/build/Mizanu.app/Contents/MacOS/Mizanu" ~/.local/bin/mizanu
```

### Subcommands

All subcommands accept an optional `log` prefix (e.g., `mizanu log top`), `--flag=value` syntax, and `--` to terminate options before positional search terms.

| Command | Default Scope | Description |
| --- | --- | --- |
| `mizanu top [options]` | Today (`--days 1`), `--limit 20` | Largest individual write/deletion events ranked by bytes |
| `mizanu summary [options]` | Today (`--days 1`), `--group-by process`, `--limit 15` | Totals and ranked groups by `process`, `folder`, or `volume` |
| `mizanu search <query> [options]` | Last 7 days (`--days 7`), `--limit 30` | Case-insensitive search across process, lineage, executable, bundle, paths, volume, origin URL, and exact PID |
| `mizanu paths [--json]` | All retained files | Print log directory and daily `.jsonl` files with sizes and event counts |
| `mizanu version` / `--version` / `-V` | — | Print version string |

### Options

| Flag | Applies To | Description |
| --- | --- | --- |
| `--day`, `--date YYYY-MM-DD` | `top`, `summary`, `search` | Query a specific local Gregorian date (mutually exclusive with `--days`) |
| `--days N` | `top`, `summary`, `search` | Query the last `N` days (`1..3650`) |
| `--kind write\|deletion\|all` | `top`, `summary`, `search` | Filter by activity kind (default `all`) |
| `--group-by process\|folder\|volume` | `summary` only | Grouping dimension (default `process`) |
| `--min-mb N` | `top`, `summary`, `search` | Minimum event size in decimal MB (finite, `>= 0`) |
| `--alerts-only` | `top`, `summary`, `search` | Exclude quiet bursts; only return events with `alerted: true` |
| `--limit`, `-n N` | `top`, `summary`, `search` | Max rows/groups to return (`1..10000`) |
| `--json` | `top`, `summary`, `search`, `paths` | Pretty-printed JSON output for agents and scripts |

**Exit codes**: `0` on success, `2` on invalid subcommands, unknown flags, impossible dates, or out-of-range values.

## JSON Output Contracts for Agents

Every `--json` command returns a consistent metadata envelope:

- `mizanu top --json`: `{ logDirectory, range, count, totalMatched, truncated, entries }`
- `mizanu summary --json`: `{ logDirectory, range, groupBy, eventCount, writeCount, deletionCount, totalBytesWritten, totalBytesFreed, netBytesDelta, count, totalGroupCount, truncated, groups }`
- `mizanu search <q> --json`: `{ logDirectory, query, range, count, totalMatched, truncated, entries }`
- `mizanu paths --json`: `{ logDirectory, count, files }`

### Common Agent Diagnostic Recipes

```bash
# Where did disk space go today? (top folders + net delta)
mizanu summary --group-by=folder --json

# Top 10 largest writes today (ignoring deletions)
mizanu top --kind=write --limit=10 --json

# Check if a specific tool (e.g., codex, docker, xcode) bloated disk this week
mizanu search codex --kind=write --days=7 --json

# Search for a path or name starting with a hyphen
mizanu search -- -cache --days=3 --json

# Inspect raw JSONL directly with jq
jq -s 'map(select(.kind=="write")) | sort_by(-.bytesWritten) | .[:5]' \
  ~/Library/Application\ Support/Mizanu/logs/$(date +%F).jsonl
```
