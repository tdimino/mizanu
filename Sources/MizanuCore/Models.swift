import Foundation

public enum LowSpaceLevel: String, Sendable, Codable, Equatable {
    case normal
    case warning
    case critical
}

public struct VolumeInfo: Identifiable, Sendable, Equatable {
    public var id: String { mountPoint }
    public let name: String
    public let mountPoint: String
    public let totalBytes: UInt64
    /// Available capacity reported for important usage (Finder's "Available", includes APFS purgeable space).
    public let availableImportantBytes: UInt64
    /// Strictly free non-purgeable blocks reported by statfs.
    public let freeNonPurgeableBytes: UInt64
    public let isInternal: Bool
    public let isRemovable: Bool

    public init(
        name: String,
        mountPoint: String,
        totalBytes: UInt64,
        availableImportantBytes: UInt64,
        freeNonPurgeableBytes: UInt64,
        isInternal: Bool,
        isRemovable: Bool
    ) {
        self.name = name
        self.mountPoint = mountPoint
        self.totalBytes = totalBytes
        self.availableImportantBytes = availableImportantBytes
        self.freeNonPurgeableBytes = freeNonPurgeableBytes
        self.isInternal = isInternal
        self.isRemovable = isRemovable
    }

    public var purgeableBytes: UInt64 {
        availableImportantBytes > freeNonPurgeableBytes
            ? availableImportantBytes - freeNonPurgeableBytes
            : 0
    }

    public var usedBytes: UInt64 {
        totalBytes > availableImportantBytes ? totalBytes - availableImportantBytes : 0
    }

    public var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return Double(usedBytes) / Double(totalBytes)
    }

    public var strictlyFreeFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return Double(freeNonPurgeableBytes) / Double(totalBytes)
    }

    public var purgeableFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return Double(purgeableBytes) / Double(totalBytes)
    }

    public var availablePercent: Double {
        guard totalBytes > 0 else { return 0 }
        return (Double(availableImportantBytes) / Double(totalBytes)) * 100.0
    }

    public func lowSpaceLevel(warningPercent: Double, criticalPercent: Double) -> LowSpaceLevel {
        let pct = availablePercent
        if pct <= criticalPercent {
            return .critical
        } else if pct <= warningPercent {
            return .warning
        }
        return .normal
    }
}

/// Unique process identity that guards against sub-second PID reuse by pairing PID with monotonic start abstime.
public struct ProcessKey: Hashable, Sendable, Codable {
    public let pid: Int32
    public let startTimeSec: UInt64
    public let startAbsTime: UInt64

    public init(pid: Int32, startTimeSec: UInt64, startAbsTime: UInt64 = 0) {
        self.pid = pid
        self.startTimeSec = startTimeSec
        self.startAbsTime = startAbsTime
    }
}

public struct ProcessOrigin: Sendable, Equatable, Codable {
    public let key: ProcessKey
    public let name: String
    public let executablePath: String
    public let bundlePath: String?
    /// Ancestor process names from outermost app/shell down to immediate parent (e.g. ["Ghostty", "zsh"]).
    public let parentChain: [String]
    /// Best-effort source file path when copying/transcoding/extracting (detected via open FREAD FDs).
    public var sourcePath: String?
    /// Best-effort download URL from `com.apple.metadata:kMDItemWhereFroms` xattr on destination.
    public var sourceURL: String?

    public init(
        key: ProcessKey,
        name: String,
        executablePath: String,
        bundlePath: String? = nil,
        parentChain: [String] = [],
        sourcePath: String? = nil,
        sourceURL: String? = nil
    ) {
        self.key = key
        self.name = name
        self.executablePath = executablePath
        self.bundlePath = bundlePath
        self.parentChain = parentChain
        self.sourcePath = sourcePath
        self.sourceURL = sourceURL
    }

    public var lineageSummary: String? {
        guard !parentChain.isEmpty else { return nil }
        return parentChain.joined(separator: " → ")
    }

    public var sourceSummary: String? {
        if let url = sourceURL, !url.isEmpty {
            return url
        }
        if let src = sourcePath, !src.isEmpty {
            return ByteFormatting.abbreviateHomePath(src)
        }
        return nil
    }
}

public struct WriteDestination: Sendable, Equatable, Codable {
    public let primaryPath: String
    public let directoryPath: String
    public let displayPath: String
    public let volumeName: String
    public let fileCount: Int
    public let additionalPaths: [String]

    public init(
        primaryPath: String,
        directoryPath: String,
        displayPath: String,
        volumeName: String,
        fileCount: Int = 1,
        additionalPaths: [String] = []
    ) {
        self.primaryPath = primaryPath
        self.directoryPath = directoryPath
        self.displayPath = displayPath
        self.volumeName = volumeName
        self.fileCount = fileCount
        self.additionalPaths = additionalPaths
    }

    public static let unknown = WriteDestination(
        primaryPath: "",
        directoryPath: "",
        displayPath: "Resolving path…",
        volumeName: "Macintosh HD",
        fileCount: 0,
        additionalPaths: []
    )
}

public enum DiskActivityKind: String, Sendable, Codable, Equatable {
    case write
    case deletion
}

public struct WriteAlert: Identifiable, Sendable, Equatable, Codable {
    public enum State: String, Sendable, Codable, Equatable {
        case active
        case paused
        case completed
    }

    public let id: UUID
    public let sessionKey: ProcessKey
    public var kind: DiskActivityKind
    public var origin: ProcessOrigin
    public var destination: WriteDestination
    public var bytesWritten: UInt64
    /// Net disk space reclaimed (populated for `.deletion` and space-reclaiming compactions).
    public var bytesFreed: UInt64
    public var bytesPerSecond: Double
    public var peakBytesPerSecond: Double
    public let startedAt: Date
    public var lastUpdatedAt: Date
    public var state: State

    public init(
        id: UUID = UUID(),
        sessionKey: ProcessKey,
        kind: DiskActivityKind = .write,
        origin: ProcessOrigin,
        destination: WriteDestination,
        bytesWritten: UInt64,
        bytesFreed: UInt64 = 0,
        bytesPerSecond: Double,
        peakBytesPerSecond: Double? = nil,
        startedAt: Date,
        lastUpdatedAt: Date,
        state: State
    ) {
        self.id = id
        self.sessionKey = sessionKey
        self.kind = kind
        self.origin = origin
        self.destination = destination
        self.bytesWritten = bytesWritten
        self.bytesFreed = bytesFreed
        self.bytesPerSecond = bytesPerSecond
        self.peakBytesPerSecond = peakBytesPerSecond ?? bytesPerSecond
        self.startedAt = startedAt
        self.lastUpdatedAt = lastUpdatedAt
        self.state = state
    }

    /// Primary byte magnitude displayed for this alert (freed bytes for deletions, written bytes for writes).
    public var primaryBytes: UInt64 {
        kind == .deletion ? bytesFreed : bytesWritten
    }
}

public enum MenuBarDisplayStyle: String, CaseIterable, Sendable, Codable, Identifiable {
    case iconAndSpace = "Icon + Available Space"
    case iconAndPercent = "Icon + Free %"
    case iconOnly = "Icon Only"

    public var id: String { rawValue }
}

public enum PopupPresentationMode: String, CaseIterable, Sendable, Codable, Identifiable {
    case floatingHUD = "Floating HUD"
    case macOSNotification = "macOS Notification"
    case both = "Floating HUD + Notification"

    public var id: String { rawValue }
}

public struct MizanuSettings: Sendable, Equatable, Codable {
    /// Default 100 MB (SI decimal, matching macOS Finder) for live popups.
    public static let defaultThresholdBytes: UInt64 = 100_000_000
    /// Default 10 MB quiet logging floor for daily JSONL audit logs.
    public static let defaultLogThresholdBytes: UInt64 = 10_000_000
    /// Default number of daily JSONL log files retained on disk.
    public static let defaultLogRetentionDays: Int = 30

    public var thresholdBytes: UInt64
    public var logThresholdBytes: UInt64
    public var logRetentionDays: Int
    public var lowSpaceWarningPercent: Double
    public var lowSpaceCriticalPercent: Double
    public var menuBarStyle: MenuBarDisplayStyle
    public var popupMode: PopupPresentationMode
    public var autoDismissSeconds: Double
    public var mutedProcessNames: [String]
    public var ignoredPathPrefixes: [String]
    public var monitoringEnabled: Bool
    /// Timestamp when the user cleared the popover history list (daily JSONL logs remain intact).
    public var historyClearedAt: Date?

    public init(
        thresholdBytes: UInt64 = MizanuSettings.defaultThresholdBytes,
        logThresholdBytes: UInt64 = MizanuSettings.defaultLogThresholdBytes,
        logRetentionDays: Int = MizanuSettings.defaultLogRetentionDays,
        lowSpaceWarningPercent: Double = 15.0,
        lowSpaceCriticalPercent: Double = 10.0,
        menuBarStyle: MenuBarDisplayStyle = .iconAndSpace,
        popupMode: PopupPresentationMode = .floatingHUD,
        autoDismissSeconds: Double = 12.0,
        mutedProcessNames: [String] = [],
        ignoredPathPrefixes: [String] = [],
        monitoringEnabled: Bool = true,
        historyClearedAt: Date? = nil
    ) {
        self.thresholdBytes = thresholdBytes
        self.logThresholdBytes = logThresholdBytes
        self.logRetentionDays = max(1, logRetentionDays)
        self.lowSpaceWarningPercent = lowSpaceWarningPercent
        self.lowSpaceCriticalPercent = lowSpaceCriticalPercent
        self.menuBarStyle = menuBarStyle
        self.popupMode = popupMode
        self.autoDismissSeconds = autoDismissSeconds
        self.mutedProcessNames = mutedProcessNames
        self.ignoredPathPrefixes = ignoredPathPrefixes
        self.monitoringEnabled = monitoringEnabled
        self.historyClearedAt = historyClearedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        thresholdBytes = (try? c.decodeIfPresent(UInt64.self, forKey: .thresholdBytes)) ?? Self.defaultThresholdBytes
        logThresholdBytes = (try? c.decodeIfPresent(UInt64.self, forKey: .logThresholdBytes)) ?? Self.defaultLogThresholdBytes
        logRetentionDays = max(1, (try? c.decodeIfPresent(Int.self, forKey: .logRetentionDays)) ?? Self.defaultLogRetentionDays)
        lowSpaceWarningPercent = (try? c.decodeIfPresent(Double.self, forKey: .lowSpaceWarningPercent)) ?? 15.0
        lowSpaceCriticalPercent = (try? c.decodeIfPresent(Double.self, forKey: .lowSpaceCriticalPercent)) ?? 10.0
        menuBarStyle = (try? c.decodeIfPresent(MenuBarDisplayStyle.self, forKey: .menuBarStyle)) ?? .iconAndSpace
        popupMode = (try? c.decodeIfPresent(PopupPresentationMode.self, forKey: .popupMode)) ?? .floatingHUD
        autoDismissSeconds = (try? c.decodeIfPresent(Double.self, forKey: .autoDismissSeconds)) ?? 12.0
        mutedProcessNames = (try? c.decodeIfPresent([String].self, forKey: .mutedProcessNames)) ?? []
        ignoredPathPrefixes = (try? c.decodeIfPresent([String].self, forKey: .ignoredPathPrefixes)) ?? []
        monitoringEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .monitoringEnabled)) ?? true
        historyClearedAt = try? c.decodeIfPresent(Date.self, forKey: .historyClearedAt)
    }

    public func isMuted(processName: String, executablePath: String) -> Bool {
        let lowerName = processName.lowercased()
        let lowerExec = executablePath.lowercased()
        return mutedProcessNames.contains { entry in
            let needle = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !needle.isEmpty else { return false }
            return lowerName == needle || lowerExec == needle
        }
    }

    public func isIgnored(path: String) -> Bool {
        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else { return false }
        let standardizedPath = ByteFormatting.normalizeDataVolumePath(trimmedPath).lowercased()
        return ignoredPathPrefixes.contains { prefix in
            let trimmedPrefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPrefix.isEmpty else { return false }
            let expanded = (trimmedPrefix as NSString).expandingTildeInPath
            let standardizedPrefix = ByteFormatting.normalizeDataVolumePath(expanded).lowercased()
            guard !standardizedPrefix.isEmpty else { return false }
            if standardizedPrefix == "/" {
                return standardizedPath.hasPrefix("/")
            }
            return standardizedPath == standardizedPrefix
                || standardizedPath.hasPrefix(standardizedPrefix + "/")
        }
    }
}

public enum ByteFormatting {
    /// Formats byte counts using macOS Finder's decimal file units (100_000_000 -> "100 MB").
    public static func formatBytes(_ bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
        formatter.isAdaptive = true
        return formatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
    }

    /// Compact format for the macOS menu bar (e.g. "142 GB", "850 MB").
    public static func formatMenuBarBytes(_ bytes: UInt64) -> String {
        let tb = 1_000_000_000_000.0
        let gb = 1_000_000_000.0
        let mb = 1_000_000.0
        let val = Double(bytes)
        if val >= tb {
            return String(format: "%.1f TB", val / tb)
        } else if val >= 100 * gb {
            return String(format: "%.0f GB", val / gb)
        } else if val >= gb {
            return String(format: "%.1f GB", val / gb)
        } else {
            return String(format: "%.0f MB", val / mb)
        }
    }

    public static func formatRate(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond >= 1_000 else { return "0 KB/s" }
        let bytes = UInt64(max(0, bytesPerSecond))
        return "\(formatBytes(bytes))/s"
    }

    public static func normalizeDataVolumePath(_ path: String) -> String {
        let std = (path as NSString).standardizingPath
        let dataPrefix = "/System/Volumes/Data"
        if std == dataPrefix {
            return "/"
        }
        if std.hasPrefix(dataPrefix + "/") {
            return String(std.dropFirst(dataPrefix.count))
        }
        return std
    }

    public static func abbreviateHomePath(_ path: String) -> String {
        let normalized = normalizeDataVolumePath(path)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if normalized == home {
            return "~"
        }
        if normalized.hasPrefix(home + "/") {
            return "~" + String(normalized.dropFirst(home.count))
        }
        return normalized
    }
}
