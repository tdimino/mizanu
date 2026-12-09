import Darwin
import Foundation

public struct ActivityLogEntry: Identifiable, Sendable, Equatable, Codable {
    public let id: UUID
    public let timestamp: Date
    public let localDate: String
    public let kind: DiskActivityKind
    /// Whether this event crossed the live popup threshold (e.g. ≥100 MB) vs. quiet logging (e.g. ≥10 MB).
    public let alerted: Bool
    public let bytesWritten: UInt64
    public let bytesFreed: UInt64
    public let peakBytesPerSecond: Double
    public let durationSeconds: Double
    public let processName: String
    public let pid: Int32
    public let executablePath: String
    public let bundlePath: String?
    public let parentChain: [String]
    public let sourcePath: String?
    public let sourceURL: String?
    public let destinationPath: String
    public let destinationDirectory: String
    public let displayPath: String
    public let volumeName: String
    public let fileCount: Int

    public init(
        id: UUID,
        timestamp: Date,
        localDate: String,
        kind: DiskActivityKind,
        alerted: Bool,
        bytesWritten: UInt64,
        bytesFreed: UInt64,
        peakBytesPerSecond: Double,
        durationSeconds: Double,
        processName: String,
        pid: Int32,
        executablePath: String,
        bundlePath: String? = nil,
        parentChain: [String] = [],
        sourcePath: String? = nil,
        sourceURL: String? = nil,
        destinationPath: String,
        destinationDirectory: String,
        displayPath: String,
        volumeName: String,
        fileCount: Int = 1
    ) {
        self.id = id
        self.timestamp = timestamp
        self.localDate = ActivityLogStore.isValidLocalDate(localDate)
            ? localDate
            : ActivityLogStore.localDateString(for: timestamp)
        self.kind = kind
        self.alerted = alerted
        self.bytesWritten = bytesWritten
        self.bytesFreed = bytesFreed
        self.peakBytesPerSecond = (peakBytesPerSecond.isFinite && peakBytesPerSecond >= 0) ? peakBytesPerSecond : 0
        self.durationSeconds = (durationSeconds.isFinite && durationSeconds >= 0) ? durationSeconds : 0
        self.processName = processName
        self.pid = pid
        self.executablePath = executablePath
        self.bundlePath = bundlePath
        self.parentChain = parentChain
        self.sourcePath = sourcePath
        self.sourceURL = sourceURL
        self.destinationPath = destinationPath
        self.destinationDirectory = destinationDirectory
        self.displayPath = displayPath
        self.volumeName = volumeName
        self.fileCount = max(0, fileCount)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        let decodedTimestamp = try c.decode(Date.self, forKey: .timestamp)
        let decodedDate = (try? c.decodeIfPresent(String.self, forKey: .localDate))
            ?? ActivityLogStore.localDateString(for: decodedTimestamp)
        let decodedKind = (try? c.decodeIfPresent(DiskActivityKind.self, forKey: .kind)) ?? .write
        let decodedAlerted = (try? c.decodeIfPresent(Bool.self, forKey: .alerted)) ?? false
        let decodedWritten = (try? c.decodeIfPresent(UInt64.self, forKey: .bytesWritten)) ?? 0
        let decodedFreed = (try? c.decodeIfPresent(UInt64.self, forKey: .bytesFreed)) ?? 0
        let decodedPeak = (try? c.decodeIfPresent(Double.self, forKey: .peakBytesPerSecond)) ?? 0
        let decodedDuration = (try? c.decodeIfPresent(Double.self, forKey: .durationSeconds)) ?? 0
        let decodedProcess = (try? c.decodeIfPresent(String.self, forKey: .processName)) ?? "Unknown"
        let decodedPid = (try? c.decodeIfPresent(Int32.self, forKey: .pid)) ?? 0
        let decodedExec = (try? c.decodeIfPresent(String.self, forKey: .executablePath)) ?? ""
        let decodedBundle = try? c.decodeIfPresent(String.self, forKey: .bundlePath)
        let decodedParents = (try? c.decodeIfPresent([String].self, forKey: .parentChain)) ?? []
        let decodedSourcePath = try? c.decodeIfPresent(String.self, forKey: .sourcePath)
        let decodedSourceURL = try? c.decodeIfPresent(String.self, forKey: .sourceURL)
        let decodedDestPath = (try? c.decodeIfPresent(String.self, forKey: .destinationPath)) ?? ""
        let decodedDestDir = (try? c.decodeIfPresent(String.self, forKey: .destinationDirectory)) ?? ""
        let decodedDisplay = (try? c.decodeIfPresent(String.self, forKey: .displayPath)) ?? "Unknown path"
        let decodedVolume = (try? c.decodeIfPresent(String.self, forKey: .volumeName)) ?? "Macintosh HD"
        let decodedFileCount = (try? c.decodeIfPresent(Int.self, forKey: .fileCount)) ?? 1

        self.init(
            id: decodedID,
            timestamp: decodedTimestamp,
            localDate: decodedDate,
            kind: decodedKind,
            alerted: decodedAlerted,
            bytesWritten: decodedWritten,
            bytesFreed: decodedFreed,
            peakBytesPerSecond: decodedPeak,
            durationSeconds: decodedDuration,
            processName: decodedProcess,
            pid: decodedPid,
            executablePath: decodedExec,
            bundlePath: decodedBundle,
            parentChain: decodedParents,
            sourcePath: decodedSourcePath,
            sourceURL: decodedSourceURL,
            destinationPath: decodedDestPath,
            destinationDirectory: decodedDestDir,
            displayPath: decodedDisplay,
            volumeName: decodedVolume,
            fileCount: decodedFileCount
        )
    }

    public init(from alert: WriteAlert, alerted: Bool) {
        let endTime = alert.lastUpdatedAt
        let rawDuration = max(0, endTime.timeIntervalSince(alert.startedAt))
        let roundedDuration = rawDuration.isFinite ? (rawDuration * 10).rounded() / 10 : 0
        let cleanDisplayPath = (alert.destination.displayPath == "Resolving path…" || alert.destination.displayPath.isEmpty)
            ? "Unknown path"
            : alert.destination.displayPath

        self.init(
            id: alert.id,
            timestamp: endTime,
            localDate: ActivityLogStore.localDateString(for: endTime),
            kind: alert.kind,
            alerted: alerted,
            bytesWritten: alert.bytesWritten,
            bytesFreed: alert.bytesFreed,
            peakBytesPerSecond: alert.peakBytesPerSecond,
            durationSeconds: roundedDuration,
            processName: alert.origin.name,
            pid: alert.origin.key.pid,
            executablePath: alert.origin.executablePath,
            bundlePath: alert.origin.bundlePath,
            parentChain: alert.origin.parentChain,
            sourcePath: alert.origin.sourcePath,
            sourceURL: alert.origin.sourceURL,
            destinationPath: alert.destination.primaryPath,
            destinationDirectory: alert.destination.directoryPath,
            displayPath: cleanDisplayPath,
            volumeName: alert.destination.volumeName,
            fileCount: alert.destination.fileCount
        )
    }

    public var primaryBytes: UInt64 {
        kind == .deletion ? bytesFreed : bytesWritten
    }

    public var lineageSummary: String? {
        parentChain.isEmpty ? nil : parentChain.joined(separator: " → ")
    }

    /// Reconstructs a completed WriteAlert for hydrating the popover history on app launch.
    public func toCompletedWriteAlert() -> WriteAlert {
        let key = ProcessKey(pid: pid, startTimeSec: UInt64(max(0, timestamp.timeIntervalSince1970)), startAbsTime: 0)
        let origin = ProcessOrigin(
            key: key,
            name: processName,
            executablePath: executablePath,
            bundlePath: bundlePath,
            parentChain: parentChain,
            sourcePath: sourcePath,
            sourceURL: sourceURL
        )
        let destination = WriteDestination(
            primaryPath: destinationPath,
            directoryPath: destinationDirectory,
            displayPath: displayPath,
            volumeName: volumeName,
            fileCount: fileCount
        )
        return WriteAlert(
            id: id,
            sessionKey: key,
            kind: kind,
            origin: origin,
            destination: destination,
            bytesWritten: bytesWritten,
            bytesFreed: bytesFreed,
            bytesPerSecond: 0,
            peakBytesPerSecond: peakBytesPerSecond,
            startedAt: timestamp.addingTimeInterval(-durationSeconds),
            lastUpdatedAt: timestamp,
            state: .completed
        )
    }
}

public enum ActivityGroupBy: String, CaseIterable, Sendable, Codable {
    case process
    case folder
    case volume
}

public struct ActivityAggregateGroup: Sendable, Equatable, Codable {
    public let key: String
    public let eventCount: Int
    public let totalBytesWritten: UInt64
    public let totalBytesFreed: UInt64
    public let maxSingleEventBytes: UInt64
    public let sampleDestination: String

    public init(
        key: String,
        eventCount: Int,
        totalBytesWritten: UInt64,
        totalBytesFreed: UInt64,
        maxSingleEventBytes: UInt64,
        sampleDestination: String
    ) {
        self.key = key
        self.eventCount = eventCount
        self.totalBytesWritten = totalBytesWritten
        self.totalBytesFreed = totalBytesFreed
        self.maxSingleEventBytes = maxSingleEventBytes
        self.sampleDestination = sampleDestination
    }

    public var totalCombinedBytes: UInt64 {
        let (sum, overflow) = totalBytesWritten.addingReportingOverflow(totalBytesFreed)
        return overflow ? UInt64.max : sum
    }

    public var sortBytes: UInt64 {
        totalCombinedBytes
    }
}

public struct ActivitySummaryReport: Sendable, Equatable, Codable {
    public let rangeLabel: String
    public let groupBy: ActivityGroupBy
    public let eventCount: Int
    public let writeCount: Int
    public let deletionCount: Int
    public let totalBytesWritten: UInt64
    public let totalBytesFreed: UInt64
    public let totalGroupCount: Int
    public let groups: [ActivityAggregateGroup]

    public init(
        rangeLabel: String,
        groupBy: ActivityGroupBy,
        eventCount: Int,
        writeCount: Int,
        deletionCount: Int,
        totalBytesWritten: UInt64,
        totalBytesFreed: UInt64,
        totalGroupCount: Int? = nil,
        groups: [ActivityAggregateGroup]
    ) {
        self.rangeLabel = rangeLabel
        self.groupBy = groupBy
        self.eventCount = eventCount
        self.writeCount = writeCount
        self.deletionCount = deletionCount
        self.totalBytesWritten = totalBytesWritten
        self.totalBytesFreed = totalBytesFreed
        self.totalGroupCount = totalGroupCount ?? groups.count
        self.groups = groups
    }

    public var netBytesDelta: Int64 {
        let written = Int64(min(totalBytesWritten, UInt64(Int64.max)))
        let freed = Int64(min(totalBytesFreed, UInt64(Int64.max)))
        return written - freed
    }
}

public struct ActivityLogFileInfo: Sendable, Equatable, Codable {
    public let date: String
    public let path: String
    public let sizeBytes: UInt64
    public let eventCount: Int

    public init(date: String, path: String, sizeBytes: UInt64, eventCount: Int) {
        self.date = date
        self.path = path
        self.sizeBytes = sizeBytes
        self.eventCount = eventCount
    }
}

public struct ActivityLogQueryResult: Sendable, Equatable {
    public let entries: [ActivityLogEntry]
    public let totalMatched: Int

    public init(entries: [ActivityLogEntry], totalMatched: Int) {
        self.entries = entries
        self.totalMatched = totalMatched
    }
}

/// Lightweight, daily append-only JSONL ledger stored under `~/Library/Application Support/Mizanu/logs/YYYY-MM-DD.jsonl`.
public final class ActivityLogStore: @unchecked Sendable {
    private let lock = NSLock()
    public let directoryURL: URL
    private var retentionDays: Int
    private var lastPrunedLocalDate: String?

    public static var defaultDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Mizanu", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
    }

    public init(directoryURL: URL = ActivityLogStore.defaultDirectoryURL, retentionDays: Int = MizanuSettings.defaultLogRetentionDays) {
        self.directoryURL = directoryURL
        self.retentionDays = max(1, retentionDays)
    }

    public func updateRetentionDays(_ days: Int) {
        let clamped = max(1, days)
        lock.lock()
        defer { lock.unlock() }
        if retentionDays != clamped {
            retentionDays = clamped
            lastPrunedLocalDate = nil
        }
    }

    public static func localDateString(for date: Date = Date(), timeZone: TimeZone = .current) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    /// Strict Gregorian YYYY-MM-DD validator (rejects path traversal, non-ASCII digits, signs, and impossible dates like 2026-02-31).
    public static func isValidLocalDate(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 10, bytes[4] == 0x2D, bytes[7] == 0x2D else { return false }
        for idx in [0, 1, 2, 3, 5, 6, 8, 9] {
            guard bytes[idx] >= 0x30 && bytes[idx] <= 0x39 else { return false }
        }
        let year = Int(value.prefix(4)) ?? -1
        let monthStart = value.index(value.startIndex, offsetBy: 5)
        let monthEnd = value.index(monthStart, offsetBy: 2)
        let dayStart = value.index(value.startIndex, offsetBy: 8)
        guard let month = Int(value[monthStart..<monthEnd]),
              let day = Int(value[dayStart...]),
              (1...9999).contains(year),
              (1...12).contains(month),
              (1...31).contains(day)
        else { return false }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        var comps = DateComponents()
        comps.calendar = cal
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = 12
        guard let date = cal.date(from: comps) else { return false }
        let check = cal.dateComponents([.year, .month, .day], from: date)
        return check.year == year && check.month == month && check.day == day
    }

    public func fileURL(forLocalDate dateString: String) -> URL {
        let safeStem = Self.isValidLocalDate(dateString)
            ? dateString
            : Self.localDateString(for: Date())
        return directoryURL.appendingPathComponent("\(safeStem).jsonl")
    }

    /// Appends one entry as a single newline-terminated JSON line using atomic O_APPEND writes (mode 0600).
    public func append(_ entry: ActivityLogEntry) {
        let encoder = Self.makeEncoder()
        guard var data = try? encoder.encode(entry) else { return }
        data.append(0x0A) // '\n'

        let now = Date()
        let pruneRef = min(entry.timestamp, now)
        let pruneDayStr = Self.localDateString(for: pruneRef)

        lock.lock()
        defer { lock.unlock() }

        try? FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let targetURL = fileURL(forLocalDate: entry.localDate)
        let fd = Self.openForAppend(path: targetURL.path)
        if fd >= 0 {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                var hardError = false
                while written < raw.count {
                    let n = write(fd, base.advanced(by: written), raw.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        hardError = true
                        break
                    }
                    if n == 0 {
                        hardError = true
                        break
                    }
                    written += n
                }
                if hardError && written > 0 && written < raw.count {
                    var newline: UInt8 = 0x0A
                    _ = write(fd, &newline, 1)
                }
            }
            close(fd)
        }

        if lastPrunedLocalDate == nil || pruneDayStr > lastPrunedLocalDate! {
            lastPrunedLocalDate = pruneDayStr
            pruneOldLogsLocked(referenceDate: pruneRef, excludingLocalDate: entry.localDate)
        }
    }

    public func loadEntries(forLocalDate dateString: String) -> [ActivityLogEntry] {
        guard Self.isValidLocalDate(dateString) else { return [] }
        lock.lock()
        defer { lock.unlock() }
        return parseJSONLFile(at: directoryURL.appendingPathComponent("\(dateString).jsonl"))
    }

    public func loadEntries(lastDays days: Int, referenceDate: Date = Date()) -> [ActivityLogEntry] {
        let clampedDays = max(1, days)
        let tz = TimeZone.current
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz

        let todayStart = cal.startOfDay(for: referenceDate)
        let todayStr = Self.localDateString(for: todayStart, timeZone: tz)
        let cutoffStart = cal.date(byAdding: .day, value: -(clampedDays - 1), to: todayStart) ?? todayStart
        let cutoffStr = Self.localDateString(for: cutoffStart, timeZone: tz)

        lock.lock()
        defer { lock.unlock() }

        // List actual files once: O(existing files) instead of O(days), eliminating hangs on huge --days.
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let matchingURLs = urls
            .filter { url in
                guard url.pathExtension == "jsonl" else { return false }
                let stem = url.deletingPathExtension().lastPathComponent
                return Self.isValidLocalDate(stem) && stem >= cutoffStr && stem <= todayStr
            }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }

        var indexed: [(entry: ActivityLogEntry, fileOrder: Int)] = []
        var orderCounter = 0
        for url in matchingURLs {
            // Reversing intra-file order ensures newer same-timestamp entries sort ahead of older ones.
            let fileEntries = parseJSONLFile(at: url)
            for entry in fileEntries.reversed() {
                indexed.append((entry, orderCounter))
                orderCounter += 1
            }
        }

        return indexed
            .sorted { lhs, rhs in
                if lhs.entry.timestamp != rhs.entry.timestamp {
                    return lhs.entry.timestamp > rhs.entry.timestamp
                }
                return lhs.fileOrder < rhs.fileOrder
            }
            .map(\.entry)
    }

    public func recentAlertedHistory(
        limit: Int = 30,
        days: Int = 2,
        since: Date? = nil,
        referenceDate: Date = Date()
    ) -> [WriteAlert] {
        let maxCount = max(0, limit)
        guard maxCount > 0 else { return [] }
        let all = loadEntries(lastDays: days, referenceDate: referenceDate)
        var seen = Set<UUID>()
        var result: [WriteAlert] = []
        result.reserveCapacity(min(maxCount, all.count))

        for entry in all where entry.alerted {
            if let since, entry.timestamp <= since { continue }
            guard seen.insert(entry.id).inserted else { continue }
            result.append(entry.toCompletedWriteAlert())
            if result.count >= maxCount { break }
        }
        return result
    }

    public func topEntries(
        localDate: String? = nil,
        days: Int = 1,
        kind: DiskActivityKind? = nil,
        minBytes: UInt64 = 0,
        alertsOnly: Bool = false,
        limit: Int = 20,
        referenceDate: Date = Date()
    ) -> [ActivityLogEntry] {
        topEntriesWithTotal(
            localDate: localDate,
            days: days,
            kind: kind,
            minBytes: minBytes,
            alertsOnly: alertsOnly,
            limit: limit,
            referenceDate: referenceDate
        ).entries
    }

    public func topEntriesWithTotal(
        localDate: String? = nil,
        days: Int = 1,
        kind: DiskActivityKind? = nil,
        minBytes: UInt64 = 0,
        alertsOnly: Bool = false,
        limit: Int = 20,
        referenceDate: Date = Date()
    ) -> ActivityLogQueryResult {
        let matched = loadScope(localDate: localDate, days: days, referenceDate: referenceDate)
            .filter { entry in
                if let kind, entry.kind != kind { return false }
                if alertsOnly && !entry.alerted { return false }
                if entry.primaryBytes < minBytes { return false }
                return true
            }
            .sorted { lhs, rhs in
                if lhs.primaryBytes != rhs.primaryBytes {
                    return lhs.primaryBytes > rhs.primaryBytes
                }
                return lhs.timestamp > rhs.timestamp
            }

        return ActivityLogQueryResult(
            entries: Array(matched.prefix(max(1, limit))),
            totalMatched: matched.count
        )
    }

    public func summarize(
        localDate: String? = nil,
        days: Int = 1,
        kind: DiskActivityKind? = nil,
        groupBy: ActivityGroupBy = .process,
        minBytes: UInt64 = 0,
        alertsOnly: Bool = false,
        limit: Int = 15,
        referenceDate: Date = Date()
    ) -> ActivitySummaryReport {
        let source = loadScope(localDate: localDate, days: days, referenceDate: referenceDate)
            .filter { entry in
                if let kind, entry.kind != kind { return false }
                if alertsOnly && !entry.alerted { return false }
                if entry.primaryBytes < minBytes { return false }
                return true
            }

        var totalWritten: UInt64 = 0
        var totalFreed: UInt64 = 0
        var writeCount = 0
        var deletionCount = 0

        struct Acc {
            var count = 0
            var written: UInt64 = 0
            var freed: UInt64 = 0
            var maxSingle: UInt64 = 0
            var sampleDest = ""
        }
        var grouped: [String: Acc] = [:]

        for entry in source {
            totalWritten = Self.saturatingAdd(totalWritten, entry.bytesWritten)
            totalFreed = Self.saturatingAdd(totalFreed, entry.bytesFreed)
            if entry.kind == .deletion {
                deletionCount += 1
            } else {
                writeCount += 1
            }

            let groupKey: String
            switch groupBy {
            case .process:
                groupKey = entry.processName.isEmpty ? "Unknown" : entry.processName
            case .folder:
                if !entry.destinationDirectory.isEmpty {
                    var normalized = ByteFormatting.abbreviateHomePath(entry.destinationDirectory)
                    if normalized.count > 1 && normalized.hasSuffix("/") {
                        normalized.removeLast()
                    }
                    groupKey = normalized
                } else {
                    groupKey = "Unknown"
                }
            case .volume:
                groupKey = entry.volumeName.isEmpty ? "Macintosh HD" : entry.volumeName
            }

            var acc = grouped[groupKey] ?? Acc()
            acc.count += 1
            acc.written = Self.saturatingAdd(acc.written, entry.bytesWritten)
            acc.freed = Self.saturatingAdd(acc.freed, entry.bytesFreed)
            if acc.sampleDest.isEmpty || entry.primaryBytes > acc.maxSingle {
                acc.maxSingle = max(acc.maxSingle, entry.primaryBytes)
                acc.sampleDest = entry.displayPath
            }
            grouped[groupKey] = acc
        }

        let groups = grouped
            .map { key, acc in
                ActivityAggregateGroup(
                    key: key,
                    eventCount: acc.count,
                    totalBytesWritten: acc.written,
                    totalBytesFreed: acc.freed,
                    maxSingleEventBytes: acc.maxSingle,
                    sampleDestination: acc.sampleDest
                )
            }
            .sorted { lhs, rhs in
                let lhsRank: UInt64
                let rhsRank: UInt64
                switch kind {
                case .write:
                    lhsRank = lhs.totalBytesWritten
                    rhsRank = rhs.totalBytesWritten
                case .deletion:
                    lhsRank = lhs.totalBytesFreed
                    rhsRank = rhs.totalBytesFreed
                case nil:
                    lhsRank = lhs.totalCombinedBytes
                    rhsRank = rhs.totalCombinedBytes
                }
                if lhsRank != rhsRank {
                    return lhsRank > rhsRank
                }
                return lhs.key < rhs.key
            }

        let label: String
        if let localDate {
            label = localDate
        } else if days <= 1 {
            label = Self.localDateString(for: referenceDate)
        } else {
            label = "last \(days) days"
        }

        return ActivitySummaryReport(
            rangeLabel: label,
            groupBy: groupBy,
            eventCount: source.count,
            writeCount: writeCount,
            deletionCount: deletionCount,
            totalBytesWritten: totalWritten,
            totalBytesFreed: totalFreed,
            totalGroupCount: groups.count,
            groups: Array(groups.prefix(max(1, limit)))
        )
    }

    public func search(
        query: String,
        localDate: String? = nil,
        days: Int = 7,
        kind: DiskActivityKind? = nil,
        minBytes: UInt64 = 0,
        alertsOnly: Bool = false,
        limit: Int = 30,
        referenceDate: Date = Date()
    ) -> [ActivityLogEntry] {
        searchWithTotal(
            query: query,
            localDate: localDate,
            days: days,
            kind: kind,
            minBytes: minBytes,
            alertsOnly: alertsOnly,
            limit: limit,
            referenceDate: referenceDate
        ).entries
    }

    public func searchWithTotal(
        query: String,
        localDate: String? = nil,
        days: Int = 7,
        kind: DiskActivityKind? = nil,
        minBytes: UInt64 = 0,
        alertsOnly: Bool = false,
        limit: Int = 30,
        referenceDate: Date = Date()
    ) -> ActivityLogQueryResult {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return ActivityLogQueryResult(entries: [], totalMatched: 0) }
        let matched = loadScope(localDate: localDate, days: days, referenceDate: referenceDate)
            .filter { entry in
                if let kind, entry.kind != kind { return false }
                if alertsOnly && !entry.alerted { return false }
                if entry.primaryBytes < minBytes { return false }
                return entry.processName.lowercased().contains(needle)
                    || entry.executablePath.lowercased().contains(needle)
                    || entry.destinationPath.lowercased().contains(needle)
                    || entry.destinationDirectory.lowercased().contains(needle)
                    || entry.displayPath.lowercased().contains(needle)
                    || entry.volumeName.lowercased().contains(needle)
                    || (entry.bundlePath?.lowercased().contains(needle) ?? false)
                    || (entry.lineageSummary?.lowercased().contains(needle) ?? false)
                    || (entry.sourcePath?.lowercased().contains(needle) ?? false)
                    || (entry.sourceURL?.lowercased().contains(needle) ?? false)
                    || String(entry.pid) == needle
            }
            .sorted { lhs, rhs in
                if lhs.primaryBytes != rhs.primaryBytes {
                    return lhs.primaryBytes > rhs.primaryBytes
                }
                return lhs.timestamp > rhs.timestamp
            }

        return ActivityLogQueryResult(
            entries: Array(matched.prefix(max(1, limit))),
            totalMatched: matched.count
        )
    }

    public func listLogFiles() -> [ActivityLogFileInfo] {
        lock.lock()
        defer { lock.unlock() }

        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return urls
            .filter { $0.pathExtension == "jsonl" && Self.isValidLocalDate($0.deletingPathExtension().lastPathComponent) }
            .compactMap { url -> ActivityLogFileInfo? in
                let date = url.deletingPathExtension().lastPathComponent
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64(max(0, $0)) } ?? 0
                let lines = countNonEmptyLines(at: url)
                return ActivityLogFileInfo(date: date, path: url.path, sizeBytes: size, eventCount: lines)
            }
            .sorted { $0.date > $1.date }
    }

    public func pruneOldLogs(referenceDate: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        pruneOldLogsLocked(referenceDate: referenceDate)
    }

    // MARK: - Private

    private static func saturatingAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? UInt64.max : sum
    }

    private static func openForAppend(path: String) -> Int32 {
        while true {
            let fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
            if fd < 0 && errno == EINTR { continue }
            return fd
        }
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            try container.encode(fmt.string(from: date))
        }
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            let str = try container.decode(String.self)
            let frac = ISO8601DateFormatter()
            frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = frac.date(from: str) { return d }
            let whole = ISO8601DateFormatter()
            whole.formatOptions = [.withInternetDateTime]
            if let d = whole.date(from: str) { return d }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date: \(str)")
        }
        return decoder
    }

    private func loadScope(localDate: String?, days: Int, referenceDate: Date) -> [ActivityLogEntry] {
        if let localDate, !localDate.isEmpty {
            return loadEntries(forLocalDate: localDate)
        }
        return loadEntries(lastDays: days, referenceDate: referenceDate)
    }

    private func parseJSONLFile(at url: URL) -> [ActivityLogEntry] {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return [] }
        let decoder = Self.makeDecoder()

        var entries: [ActivityLogEntry] = []
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let bytes = raw.bindMemory(to: UInt8.self)
            var lineStart = 0
            for idx in 0..<bytes.count {
                if bytes[idx] == 0x0A {
                    if idx > lineStart {
                        let ptr = UnsafeMutableRawPointer(mutating: base.advanced(by: lineStart))
                        let slice = Data(bytesNoCopy: ptr, count: idx - lineStart, deallocator: .none)
                        if let entry = try? decoder.decode(ActivityLogEntry.self, from: slice) {
                            entries.append(entry)
                        }
                    }
                    lineStart = idx + 1
                }
            }
            if lineStart < bytes.count {
                let ptr = UnsafeMutableRawPointer(mutating: base.advanced(by: lineStart))
                let slice = Data(bytesNoCopy: ptr, count: bytes.count - lineStart, deallocator: .none)
                if let entry = try? decoder.decode(ActivityLogEntry.self, from: slice) {
                    entries.append(entry)
                }
            }
        }
        return entries
    }

    private func countNonEmptyLines(at url: URL) -> Int {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return 0 }
        return data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var count = 0
            var hasContent = false
            for idx in 0..<bytes.count {
                let b = bytes[idx]
                if b == 0x0A {
                    if hasContent { count += 1 }
                    hasContent = false
                } else if b != 0x20 && b != 0x09 && b != 0x0D {
                    hasContent = true
                }
            }
            if hasContent { count += 1 }
            return count
        }
    }

    private func pruneOldLogsLocked(referenceDate: Date, excludingLocalDate: String? = nil) {
        let tz = TimeZone.current
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let todayStart = cal.startOfDay(for: referenceDate)
        guard let cutoffDate = cal.date(byAdding: .day, value: -(retentionDays - 1), to: todayStart) else {
            return
        }
        let cutoffString = Self.localDateString(for: cutoffDate, timeZone: tz)

        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for url in urls where url.pathExtension == "jsonl" {
            let name = url.deletingPathExtension().lastPathComponent
            // Only prune strict YYYY-MM-DD log files older than retentionDays (never touch arbitrary 10-char files).
            if name != excludingLocalDate && Self.isValidLocalDate(name) && name < cutoffString {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}
