import Foundation

public struct ActivityLogCLIResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String = "", stderr: String = "") {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Zero-AppKit headless query CLI for Mizanu's daily JSONL activity logs.
public enum ActivityLogCLI {
    public static let versionString = "Mizanu 1.0 (MI-ZA-NU)"
    private static let maxDays = 3_650
    private static let maxLimit = 10_000

    /// Returns true if the process arguments invoke a CLI command (or unknown CLI flag/typo)
    /// rather than a normal GUI / macOS LaunchServices launch.
    public static func shouldHandle(arguments: [String]) -> Bool {
        guard !arguments.isEmpty else { return false }
        // If every argument is a known GUI / AppKit / LaunchServices flag, let AppKit launch the menu bar app.
        let isPureGUILaunch = arguments.allSatisfy { arg in
            arg == "--test-alert"
                || arg.hasPrefix("-psn_")
                || arg.hasPrefix("-NS")
                || arg.hasPrefix("-Apple")
                || arg.hasPrefix("-com.apple.")
        }
        return !isPureGUILaunch
    }

    public static func run(
        arguments: [String],
        store: ActivityLogStore = ActivityLogStore(),
        referenceDate: Date = Date()
    ) -> ActivityLogCLIResult {
        var args = arguments
        if args.first == "log" {
            args.removeFirst()
        }

        guard let command = args.first else {
            return ActivityLogCLIResult(exitCode: 0, stdout: usageText(store: store))
        }

        let rest = Array(args.dropFirst())
        switch command {
        case "help", "--help", "-h":
            return ActivityLogCLIResult(exitCode: 0, stdout: usageText(store: store))
        case "version", "--version", "-V":
            return ActivityLogCLIResult(exitCode: 0, stdout: versionString + "\n")
        case "top":
            return runTop(args: rest, store: store, referenceDate: referenceDate)
        case "summary":
            return runSummary(args: rest, store: store, referenceDate: referenceDate)
        case "search":
            return runSearch(args: rest, store: store, referenceDate: referenceDate)
        case "paths":
            return runPaths(args: rest, store: store)
        default:
            return ActivityLogCLIResult(
                exitCode: 2,
                stderr: "Unknown subcommand '\(command)'. Run 'mizanu --help' for usage.\n"
            )
        }
    }

    // MARK: - Option Parsing

    private struct QueryOptions {
        var localDate: String?
        var days: Int
        var hasExplicitDays: Bool = false
        var kind: DiskActivityKind?
        var groupBy: ActivityGroupBy = .process
        var hasExplicitGroupBy: Bool = false
        var minBytes: UInt64 = 0
        var alertsOnly: Bool = false
        var limit: Int
        var json: Bool = false
        var positionals: [String] = []
    }

    private enum ParseError: Error {
        case help
        case message(String)
    }

    private static func parseOptions(
        _ args: [String],
        defaultDays: Int,
        defaultLimit: Int,
        allowGroupBy: Bool,
        allowPositionals: Bool
    ) -> Result<QueryOptions, ParseError> {
        var opts = QueryOptions(days: defaultDays, limit: defaultLimit)
        var idx = 0

        func consumeValue(flag: String, inlineValue: String?) -> Result<String, ParseError> {
            if let inlineValue {
                return .success(inlineValue)
            }
            idx += 1
            guard idx < args.count else {
                return .failure(.message("Missing value for \(flag)."))
            }
            return .success(args[idx])
        }

        while idx < args.count {
            let rawToken = args[idx]
            if rawToken == "--" {
                opts.positionals.append(contentsOf: args[(idx + 1)...])
                break
            }

            let flag: String
            let inlineValue: String?
            if rawToken.hasPrefix("--"), let eqIdx = rawToken.firstIndex(of: "=") {
                flag = String(rawToken[..<eqIdx])
                inlineValue = String(rawToken[rawToken.index(after: eqIdx)...])
            } else {
                flag = rawToken
                inlineValue = nil
            }

            switch flag {
            case "--day", "--date":
                switch consumeValue(flag: flag, inlineValue: inlineValue) {
                case .success(let val):
                    guard ActivityLogStore.isValidLocalDate(val) else {
                        return .failure(.message("Invalid date '\(val)'. Expected a valid YYYY-MM-DD calendar date."))
                    }
                    opts.localDate = val
                case .failure(let err):
                    return .failure(err)
                }
            case "--days":
                switch consumeValue(flag: flag, inlineValue: inlineValue) {
                case .success(let val):
                    guard let n = Int(val), (1...maxDays).contains(n) else {
                        return .failure(.message("Invalid value for --days: '\(val)'. Expected an integer between 1 and \(maxDays)."))
                    }
                    opts.days = n
                    opts.hasExplicitDays = true
                case .failure(let err):
                    return .failure(err)
                }
            case "--kind":
                switch consumeValue(flag: flag, inlineValue: inlineValue) {
                case .success(let val):
                    switch val.lowercased() {
                    case "write", "writes":
                        opts.kind = .write
                    case "deletion", "deletions", "delete", "freed":
                        opts.kind = .deletion
                    case "all":
                        opts.kind = nil
                    default:
                        return .failure(.message("Invalid --kind '\(val)'. Use write, deletion, or all."))
                    }
                case .failure(let err):
                    return .failure(err)
                }
            case "--group-by":
                guard allowGroupBy else {
                    return .failure(.message("Option --group-by is only supported with 'summary'."))
                }
                switch consumeValue(flag: flag, inlineValue: inlineValue) {
                case .success(let val):
                    guard let gb = ActivityGroupBy(rawValue: val.lowercased()) else {
                        return .failure(.message("Invalid --group-by '\(val)'. Use process, folder, or volume."))
                    }
                    opts.groupBy = gb
                    opts.hasExplicitGroupBy = true
                case .failure(let err):
                    return .failure(err)
                }
            case "--min-mb":
                switch consumeValue(flag: flag, inlineValue: inlineValue) {
                case .success(let val):
                    guard let mb = Double(val), mb.isFinite, mb >= 0 else {
                        return .failure(.message("Invalid --min-mb '\(val)'. Expected a finite non-negative number."))
                    }
                    let scaled = (mb * 1_000_000).rounded(.towardZero)
                    // 2^64 (18446744073709551616.0) overflows UInt64(...)
                    guard scaled < 18_446_744_073_709_551_616.0 else {
                        return .failure(.message("Value for --min-mb '\(val)' is too large."))
                    }
                    opts.minBytes = UInt64(scaled)
                case .failure(let err):
                    return .failure(err)
                }
            case "--limit", "-n":
                switch consumeValue(flag: flag, inlineValue: inlineValue) {
                case .success(let val):
                    guard let n = Int(val), (1...maxLimit).contains(n) else {
                        return .failure(.message("Invalid \(flag) '\(val)'. Expected an integer between 1 and \(maxLimit)."))
                    }
                    opts.limit = n
                case .failure(let err):
                    return .failure(err)
                }
            case "--alerts-only":
                guard inlineValue == nil else {
                    return .failure(.message("Option --alerts-only does not take a value."))
                }
                opts.alertsOnly = true
            case "--json":
                guard inlineValue == nil else {
                    return .failure(.message("Option --json does not take a value."))
                }
                opts.json = true
            case "--help", "-h":
                return .failure(.help)
            default:
                if rawToken.hasPrefix("-") && rawToken != "-" {
                    return .failure(.message("Unknown option '\(rawToken)'."))
                }
                opts.positionals.append(rawToken)
            }
            idx += 1
        }

        if opts.localDate != nil && opts.hasExplicitDays {
            return .failure(.message("Cannot combine --day with --days."))
        }
        if !allowPositionals && !opts.positionals.isEmpty {
            return .failure(.message("Unexpected argument '\(opts.positionals[0])'."))
        }

        return .success(opts)
    }

    // MARK: - JSON Payloads

    private struct EntriesJSONPayload: Codable {
        let logDirectory: String
        let range: String
        let count: Int
        let totalMatched: Int
        let truncated: Bool
        let entries: [ActivityLogEntry]
    }

    private struct SearchJSONPayload: Codable {
        let logDirectory: String
        let query: String
        let range: String
        let count: Int
        let totalMatched: Int
        let truncated: Bool
        let entries: [ActivityLogEntry]
    }

    private struct SummaryJSONPayload: Codable {
        let logDirectory: String
        let range: String
        let groupBy: ActivityGroupBy
        let eventCount: Int
        let writeCount: Int
        let deletionCount: Int
        let totalBytesWritten: UInt64
        let totalBytesFreed: UInt64
        let netBytesDelta: Int64
        let count: Int
        let totalGroupCount: Int
        let truncated: Bool
        let groups: [ActivityAggregateGroup]
    }

    private struct PathsJSONPayload: Codable {
        let logDirectory: String
        let count: Int
        let files: [ActivityLogFileInfo]
    }

    // MARK: - Subcommands

    private static func runTop(
        args: [String],
        store: ActivityLogStore,
        referenceDate: Date
    ) -> ActivityLogCLIResult {
        switch parseOptions(args, defaultDays: 1, defaultLimit: 20, allowGroupBy: false, allowPositionals: false) {
        case .failure(.help):
            return ActivityLogCLIResult(exitCode: 0, stdout: usageText(store: store))
        case .failure(.message(let err)):
            return ActivityLogCLIResult(exitCode: 2, stderr: err + "\n")
        case .success(let opts):
            let result = store.topEntriesWithTotal(
                localDate: opts.localDate,
                days: opts.days,
                kind: opts.kind,
                minBytes: opts.minBytes,
                alertsOnly: opts.alertsOnly,
                limit: opts.limit,
                referenceDate: referenceDate
            )
            let range = rangeLabel(localDate: opts.localDate, days: opts.days, referenceDate: referenceDate)

            if opts.json {
                let payload = EntriesJSONPayload(
                    logDirectory: store.directoryURL.path,
                    range: range,
                    count: result.entries.count,
                    totalMatched: result.totalMatched,
                    truncated: result.totalMatched > result.entries.count,
                    entries: result.entries
                )
                return encodeJSONResult(payload)
            }

            if result.entries.isEmpty {
                return ActivityLogCLIResult(
                    exitCode: 0,
                    stdout: "No logged disk activity for \(range).\nLog directory: \(ByteFormatting.abbreviateHomePath(store.directoryURL.path))\n"
                )
            }

            let showDate = opts.localDate == nil && (opts.days > 1 || Set(result.entries.map(\.localDate)).count > 1)
            var lines: [String] = []
            let countNote = result.totalMatched > result.entries.count
                ? "\(result.entries.count) of \(result.totalMatched) events"
                : "\(result.entries.count) event\(result.entries.count == 1 ? "" : "s")"
            lines.append("Top disk activity (\(range)) — \(countNote)")
            lines.append("")
            lines.append(formatEntryTable(result.entries, includeDate: showDate))
            return ActivityLogCLIResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
        }
    }

    private static func runSummary(
        args: [String],
        store: ActivityLogStore,
        referenceDate: Date
    ) -> ActivityLogCLIResult {
        switch parseOptions(args, defaultDays: 1, defaultLimit: 15, allowGroupBy: true, allowPositionals: false) {
        case .failure(.help):
            return ActivityLogCLIResult(exitCode: 0, stdout: usageText(store: store))
        case .failure(.message(let err)):
            return ActivityLogCLIResult(exitCode: 2, stderr: err + "\n")
        case .success(let opts):
            let report = store.summarize(
                localDate: opts.localDate,
                days: opts.days,
                kind: opts.kind,
                groupBy: opts.groupBy,
                minBytes: opts.minBytes,
                alertsOnly: opts.alertsOnly,
                limit: opts.limit,
                referenceDate: referenceDate
            )

            if opts.json {
                let payload = SummaryJSONPayload(
                    logDirectory: store.directoryURL.path,
                    range: report.rangeLabel,
                    groupBy: report.groupBy,
                    eventCount: report.eventCount,
                    writeCount: report.writeCount,
                    deletionCount: report.deletionCount,
                    totalBytesWritten: report.totalBytesWritten,
                    totalBytesFreed: report.totalBytesFreed,
                    netBytesDelta: report.netBytesDelta,
                    count: report.groups.count,
                    totalGroupCount: report.totalGroupCount,
                    truncated: report.totalGroupCount > report.groups.count,
                    groups: report.groups
                )
                return encodeJSONResult(payload)
            }

            if report.eventCount == 0 {
                return ActivityLogCLIResult(
                    exitCode: 0,
                    stdout: "No logged disk activity for \(report.rangeLabel).\nLog directory: \(ByteFormatting.abbreviateHomePath(store.directoryURL.path))\n"
                )
            }

            var lines: [String] = []
            lines.append("Mizanu Summary (\(report.rangeLabel)) — grouped by \(report.groupBy.rawValue)")
            let netSign = report.netBytesDelta >= 0 ? "+" : "-"
            let netAbs = report.netBytesDelta.magnitude
            lines.append(
                "Events: \(report.eventCount) (\(report.writeCount) writes, \(report.deletionCount) deletions) | "
                    + "Written: \(ByteFormatting.formatBytes(report.totalBytesWritten)) | "
                    + "Freed: \(ByteFormatting.formatBytes(report.totalBytesFreed)) | "
                    + "Net: \(netSign)\(ByteFormatting.formatBytes(netAbs))"
            )
            lines.append("")

            let header = [
                padRight(report.groupBy.rawValue.uppercased(), to: 34),
                padLeft("EVENTS", to: 6),
                padLeft("WRITTEN", to: 11),
                padLeft("FREED", to: 11),
                padLeft("MAX BURST", to: 11)
            ].joined(separator: "  ")
            lines.append(header)
            lines.append(String(repeating: "-", count: header.count))

            for group in report.groups {
                let keyDisplay = truncateMiddle(sanitizeCell(group.key), maxLength: 34)
                let writtenStr = group.totalBytesWritten > 0 ? ByteFormatting.formatBytes(group.totalBytesWritten) : "—"
                let freedStr = group.totalBytesFreed > 0 ? ByteFormatting.formatBytes(group.totalBytesFreed) : "—"
                let maxStr = ByteFormatting.formatBytes(group.maxSingleEventBytes)
                let row = [
                    padRight(keyDisplay, to: 34),
                    padLeft("\(group.eventCount)", to: 6),
                    padLeft(writtenStr, to: 11),
                    padLeft(freedStr, to: 11),
                    padLeft(maxStr, to: 11)
                ].joined(separator: "  ")
                lines.append(row)
            }
            if report.totalGroupCount > report.groups.count {
                lines.append("… showing top \(report.groups.count) of \(report.totalGroupCount) groups (use --limit to see more)")
            }
            return ActivityLogCLIResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
        }
    }

    private static func runSearch(
        args: [String],
        store: ActivityLogStore,
        referenceDate: Date
    ) -> ActivityLogCLIResult {
        switch parseOptions(args, defaultDays: 7, defaultLimit: 30, allowGroupBy: false, allowPositionals: true) {
        case .failure(.help):
            return ActivityLogCLIResult(exitCode: 0, stdout: usageText(store: store))
        case .failure(.message(let err)):
            return ActivityLogCLIResult(exitCode: 2, stderr: err + "\n")
        case .success(let opts):
            let query = opts.positionals.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                return ActivityLogCLIResult(
                    exitCode: 2,
                    stderr: "Usage: mizanu search <query> [--day YYYY-MM-DD | --days N] [--kind write|deletion|all] [--min-mb N] [--alerts-only] [--limit N] [--json]\n"
                )
            }

            let result = store.searchWithTotal(
                query: query,
                localDate: opts.localDate,
                days: opts.days,
                kind: opts.kind,
                minBytes: opts.minBytes,
                alertsOnly: opts.alertsOnly,
                limit: opts.limit,
                referenceDate: referenceDate
            )
            let range = rangeLabel(localDate: opts.localDate, days: opts.days, referenceDate: referenceDate)

            if opts.json {
                let payload = SearchJSONPayload(
                    logDirectory: store.directoryURL.path,
                    query: query,
                    range: range,
                    count: result.entries.count,
                    totalMatched: result.totalMatched,
                    truncated: result.totalMatched > result.entries.count,
                    entries: result.entries
                )
                return encodeJSONResult(payload)
            }

            if result.entries.isEmpty {
                return ActivityLogCLIResult(
                    exitCode: 0,
                    stdout: "No matches for '\(query)' (\(range)).\n"
                )
            }

            let showDate = opts.localDate == nil && (opts.days > 1 || Set(result.entries.map(\.localDate)).count > 1)
            var lines: [String] = []
            let countNote = result.totalMatched > result.entries.count
                ? "\(result.entries.count) of \(result.totalMatched) events"
                : "\(result.entries.count) event\(result.entries.count == 1 ? "" : "s")"
            lines.append("Matches for '\(sanitizeCell(query))' (\(range)) — \(countNote)")
            lines.append("")
            lines.append(formatEntryTable(result.entries, includeDate: showDate))
            return ActivityLogCLIResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
        }
    }

    private static func runPaths(args: [String], store: ActivityLogStore) -> ActivityLogCLIResult {
        var json = false
        for token in args {
            switch token {
            case "--json":
                json = true
            case "--help", "-h":
                return ActivityLogCLIResult(exitCode: 0, stdout: usageText(store: store))
            default:
                return ActivityLogCLIResult(
                    exitCode: 2,
                    stderr: "Unknown option or argument '\(token)' for 'paths'. Usage: mizanu paths [--json]\n"
                )
            }
        }

        let files = store.listLogFiles()
        if json {
            return encodeJSONResult(PathsJSONPayload(
                logDirectory: store.directoryURL.path,
                count: files.count,
                files: files
            ))
        }

        var lines: [String] = []
        lines.append("Log directory: \(store.directoryURL.path)")
        if files.isEmpty {
            lines.append("No daily log files recorded yet.")
        } else {
            lines.append("")
            for file in files {
                lines.append(
                    "  \(file.date)  \(padLeft("\(file.eventCount)", to: 5)) events  \(padLeft(ByteFormatting.formatBytes(file.sizeBytes), to: 10))  \(file.path)"
                )
            }
        }
        return ActivityLogCLIResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    // MARK: - Formatting

    private static func formatEntryTable(_ entries: [ActivityLogEntry], includeDate: Bool) -> String {
        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.dateFormat = includeDate ? "MM-dd HH:mm:ss" : "HH:mm:ss"
        timeFormatter.timeZone = .current
        let timeWidth = includeDate ? 14 : 8

        let header = [
            padRight("TIME", to: timeWidth),
            padRight("KIND", to: 5),
            padLeft("SIZE", to: 10),
            padRight("PROCESS", to: 20),
            "DESTINATION / ORIGIN"
        ].joined(separator: "  ")

        var rows = [header, String(repeating: "-", count: max(78, header.count + 10))]
        for entry in entries {
            let timeStr = timeFormatter.string(from: entry.timestamp)
            let kindStr = entry.kind == .deletion ? "FREE" : "WRITE"
            let sizeStr = (entry.kind == .deletion ? "+" : "") + ByteFormatting.formatBytes(entry.primaryBytes)
            let rawProc = entry.processName.isEmpty ? "Unknown" : sanitizeCell(entry.processName)
            let procStr = truncateEnd(rawProc, maxLength: 20)

            var detail = sanitizeCell(entry.displayPath.isEmpty ? "Unknown path" : entry.displayPath)
            if let lineage = entry.lineageSummary {
                detail += "  (via \(sanitizeCell(lineage)))"
            }
            if let src = entry.sourceURL ?? entry.sourcePath {
                detail += "  [from \(sanitizeCell(src))]"
            }

            rows.append([
                padRight(timeStr, to: timeWidth),
                padRight(kindStr, to: 5),
                padLeft(sizeStr, to: 10),
                padRight(procStr, to: 20),
                detail
            ].joined(separator: "  "))
        }
        return rows.joined(separator: "\n")
    }

    private static func encodeJSONResult<T: Encodable>(_ value: T) -> ActivityLogCLIResult {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            try container.encode(fmt.string(from: date))
        }
        guard let data = try? encoder.encode(value),
              let text = String(data: data, encoding: .utf8)
        else {
            return ActivityLogCLIResult(exitCode: 1, stderr: "Failed to encode JSON output.\n")
        }
        return ActivityLogCLIResult(exitCode: 0, stdout: text + "\n")
    }

    private static func rangeLabel(localDate: String?, days: Int, referenceDate: Date) -> String {
        if let localDate { return localDate }
        if days <= 1 { return ActivityLogStore.localDateString(for: referenceDate) }
        return "last \(days) days"
    }

    /// Strips ASCII control characters and ANSI escape bytes so terminal tables stay aligned and safe.
    private static func sanitizeCell(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                out.append(" ")
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static func padRight(_ text: String, to width: Int) -> String {
        if text.count >= width { return text }
        return text + String(repeating: " ", count: width - text.count)
    }

    private static func padLeft(_ text: String, to width: Int) -> String {
        if text.count >= width { return text }
        return String(repeating: " ", count: width - text.count) + text
    }

    private static func truncateEnd(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength, maxLength > 1 else { return text }
        return String(text.prefix(maxLength - 1)) + "…"
    }

    private static func truncateMiddle(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength, maxLength > 3 else { return text }
        let head = (maxLength - 1) / 2
        let tail = maxLength - 1 - head
        return String(text.prefix(head)) + "…" + String(text.suffix(tail))
    }

    private static func usageText(store: ActivityLogStore) -> String {
        """
        Mizanu Activity Log CLI (\(versionString))
        Logs: \(store.directoryURL.path)/YYYY-MM-DD.jsonl

        USAGE:
          mizanu [log] top [options]          Largest individual writes/deletions (default: today)
          mizanu [log] summary [options]      Totals grouped by process, folder, or volume (default: today)
          mizanu [log] search <query> [opts]  Search process, lineage, volume, URL, or path (default: last 7 days)
          mizanu [log] paths [--json]         Print log directory and available daily JSONL files
          mizanu version | --version | -V     Print version

        OPTIONS (top, summary, search; --flag=value supported):
          --day, --date YYYY-MM-DD            Query a specific local calendar date
          --days N                            Query the last N days (1..\(maxDays); mutually exclusive with --day)
          --kind write|deletion|all           Filter by activity kind (default: all)
          --min-mb N                          Minimum event size in MB
          --alerts-only                       Only events that triggered a live popup (≥ alert threshold)
          --limit, -n N                       Max rows to return (1..\(maxLimit))
          --json                              Machine-readable JSON output for agents and scripts

        SUMMARY ONLY:
          --group-by process|folder|volume    Grouping key (default: process)

        EXAMPLES:
          mizanu top --kind=write --limit=10
          mizanu summary --group-by folder --json
          mizanu search codex --kind write --days 7 --json
          mizanu search -- -cache --days 3
        """ + "\n"
    }
}
