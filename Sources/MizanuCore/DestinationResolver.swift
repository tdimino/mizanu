import Darwin
import Foundation

public struct ResolvedWriteContext: Sendable, Equatable {
    public let origin: ProcessOrigin
    public let destination: WriteDestination
    /// Paths confirmed directly from the process's open writable FDs (not speculative FSEvents).
    public let confirmedWritePaths: [String]
    /// Observed sizes for open writable FDs so subsequent ticks rank actively growing files highest.
    public let observedFileSizes: [String: UInt64]

    public init(
        origin: ProcessOrigin,
        destination: WriteDestination,
        confirmedWritePaths: [String] = [],
        observedFileSizes: [String: UInt64] = [:]
    ) {
        self.origin = origin
        self.destination = destination
        self.confirmedWritePaths = confirmedWritePaths
        self.observedFileSizes = observedFileSizes
    }
}

public protocol DestinationResolving: Sendable {
    func resolve(
        sample: ProcessWriteSample,
        observedWritePaths: Set<String>,
        observedFileSizes: [String: UInt64],
        previousOrigin: ProcessOrigin?,
        sessionStart: Date,
        now: Date
    ) -> ResolvedWriteContext

    func resolveDeletion(
        volumeMountPoint: String,
        since: Date,
        now: Date
    ) -> ResolvedWriteContext

    func recentRemovalPaths(
        volumeMountPoint: String,
        since: Date
    ) -> [String]
}

public extension DestinationResolving {
    func recentRemovalPaths(
        volumeMountPoint: String,
        since: Date
    ) -> [String] {
        []
    }

    func resolveDeletion(
        volumeMountPoint: String,
        since: Date,
        now: Date
    ) -> ResolvedWriteContext {
        let volName = volumeMountPoint == "/" ? "Macintosh HD" : (volumeMountPoint as NSString).lastPathComponent
        let origin = ProcessOrigin(
            key: ProcessKey(pid: -1, startTimeSec: UInt64(max(0, since.timeIntervalSince1970)), startAbsTime: 0),
            name: "Filesystem Cleanup",
            executablePath: ""
        )
        let dest = WriteDestination(
            primaryPath: volumeMountPoint,
            directoryPath: volumeMountPoint,
            displayPath: volName,
            volumeName: volName,
            fileCount: 0
        )
        return ResolvedWriteContext(origin: origin, destination: dest)
    }
}

public struct LiveDestinationResolver: DestinationResolving, Sendable {
    private let inspector: LibProcInspector
    private let volumeMonitor: VolumeSpaceMonitor
    private let fsEvents: FSEventsTracker?

    public init(
        inspector: LibProcInspector = LibProcInspector(),
        volumeMonitor: VolumeSpaceMonitor = VolumeSpaceMonitor(),
        fsEvents: FSEventsTracker? = nil
    ) {
        self.inspector = inspector
        self.volumeMonitor = volumeMonitor
        self.fsEvents = fsEvents
    }

    public func resolve(
        sample: ProcessWriteSample,
        observedWritePaths: Set<String>,
        observedFileSizes: [String: UInt64],
        previousOrigin: ProcessOrigin?,
        sessionStart: Date,
        now: Date
    ) -> ResolvedWriteContext {
        let vnodes = inspector.openVnodes(for: sample.key.pid)

        // 1. Collect writable candidate files from open FDs and rank by growth delta first, then size.
        let rawWritableFDs = vnodes.filter {
            $0.isWritable && $0.isRegularFile && !Self.isNoiseDestinationPath($0.path)
        }

        var updatedSizes = observedFileSizes
        var growthByPath: [String: UInt64] = [:]
        for fd in rawWritableFDs {
            if let prev = observedFileSizes[fd.path] {
                growthByPath[fd.path] = fd.size > prev ? (fd.size - prev) : 0
            } else {
                // First time observing this writable FD during the active write session:
                // treat small/newly created files carefully, record initial size for next-tick delta.
                growthByPath[fd.path] = 0
                updatedSizes[fd.path] = fd.size
            }
        }

        let writableFDs = rawWritableFDs.sorted { lhs, rhs in
            let gL = growthByPath[lhs.path] ?? 0
            let gR = growthByPath[rhs.path] ?? 0
            if gL != gR { return gL > gR }
            return lhs.size > rhs.size
        }

        let confirmedPaths = writableFDs.map(\.path)
        var allCandidatePaths = observedWritePaths
        for path in confirmedPaths {
            allCandidatePaths.insert(path)
        }

        // 2. Speculative FSEvents fallback ONLY when we have zero open writable FDs AND zero previously confirmed FDs.
        // Uses max() (not min()) to keep the correlation window tight and prevent cross-process poisoning.
        var usedSpeculativeFSEvents = false
        if writableFDs.isEmpty && observedWritePaths.isEmpty, let fsEvents {
            let windowStart = max(sessionStart.addingTimeInterval(-1.0), now.addingTimeInterval(-3.0))
            let recent = fsEvents.recentWrites(since: windowStart)
                .filter { $0.growthBytes > 0 && !Self.isNoiseDestinationPath($0.path) }
            if let topEvent = recent.first {
                allCandidatePaths.insert(topEvent.path)
                usedSpeculativeFSEvents = true
            }
        }

        // 3. Build WriteDestination.
        let destination = Self.buildDestination(
            preferredPrimaryPath: writableFDs.first?.path,
            allPaths: Array(allCandidatePaths),
            volumeMonitor: volumeMonitor
        )

        // 4. Resolve origin metadata (reuse cached parentChain when already resolved for this session).
        let bundlePath = previousOrigin?.bundlePath ?? inspector.appBundlePath(fromExecutablePath: sample.executablePath)
        let bundleName = inspector.appBundleDisplayName(fromExecutablePath: sample.executablePath)
        let displayName = bundleName ?? sample.name
        let chain = previousOrigin?.parentChain ?? inspector.parentChain(startingFromParentPid: sample.parentPid)

        // Only inspect kMDItemWhereFroms on confirmed (non-speculative) destination files.
        let sourceURL: String?
        if let cachedURL = previousOrigin?.sourceURL {
            sourceURL = cachedURL
        } else if !usedSpeculativeFSEvents && !destination.primaryPath.isEmpty {
            sourceURL = inspector.whereFromURL(forPath: destination.primaryPath)
        } else {
            sourceURL = nil
        }

        let sourceFile = Self.pickSourceFile(
            from: vnodes,
            excludingExecutable: sample.executablePath,
            excludingDestinations: allCandidatePaths
        ) ?? previousOrigin?.sourcePath

        let origin = ProcessOrigin(
            key: sample.key,
            name: displayName,
            executablePath: sample.executablePath,
            bundlePath: bundlePath,
            parentChain: chain,
            sourcePath: sourceFile,
            sourceURL: sourceURL
        )

        return ResolvedWriteContext(
            origin: origin,
            destination: destination,
            confirmedWritePaths: confirmedPaths,
            observedFileSizes: updatedSizes
        )
    }

    public func recentRemovalPaths(
        volumeMountPoint: String,
        since: Date
    ) -> [String] {
        let removals = fsEvents?.recentDeletions(since: since.addingTimeInterval(-2.0)) ?? []
        return removals.map { ByteFormatting.normalizeDataVolumePath($0.path) }.filter { path in
            if volumeMountPoint == "/" {
                return !path.hasPrefix("/Volumes/")
            }
            return path == volumeMountPoint || path.hasPrefix(volumeMountPoint + "/")
        }
    }

    public func resolveDeletion(
        volumeMountPoint: String,
        since: Date,
        now: Date
    ) -> ResolvedWriteContext {
        let volName = volumeMonitor.volumeName(forPath: volumeMountPoint)
        let matchingPaths = recentRemovalPaths(volumeMountPoint: volumeMountPoint, since: since)

        let destination: WriteDestination
        if matchingPaths.isEmpty {
            destination = WriteDestination(
                primaryPath: volumeMountPoint,
                directoryPath: volumeMountPoint,
                displayPath: "\(volName) (freed blocks)",
                volumeName: volName,
                fileCount: 0
            )
        } else {
            // Sort deterministically and drop ancestor directory entries that are strict prefixes
            // of child paths so `rm -rf ~/old-project` + `~/old-project/a.bin` resolves to `~/old-project`.
            let uniqueSorted = Array(Set(matchingPaths)).sorted()
            let leafPaths = Self.filterOutStrictAncestors(uniqueSorted)
            let effectivePaths = leafPaths.isEmpty ? uniqueSorted : leafPaths

            if effectivePaths.count == 1 {
                let p = effectivePaths[0]
                let dir = (p as NSString).deletingLastPathComponent
                destination = WriteDestination(
                    primaryPath: dir,
                    directoryPath: dir,
                    displayPath: ByteFormatting.abbreviateHomePath(p),
                    volumeName: volName,
                    fileCount: uniqueSorted.count
                )
            } else if let commonDir = Self.commonParentDirectory(of: effectivePaths), !Self.isTooBroadDirectory(commonDir) {
                destination = WriteDestination(
                    primaryPath: commonDir,
                    directoryPath: commonDir,
                    displayPath: "\(ByteFormatting.abbreviateHomePath(commonDir)) (\(effectivePaths.count) items)",
                    volumeName: volName,
                    fileCount: effectivePaths.count,
                    additionalPaths: Array(effectivePaths.prefix(10))
                )
            } else {
                // Pick the most frequent non-broad parent directory deterministically.
                var dirCounts: [String: Int] = [:]
                for p in effectivePaths {
                    let d = (p as NSString).deletingLastPathComponent
                    dirCounts[d, default: 0] += 1
                }
                let bestDir = dirCounts
                    .sorted { lhs, rhs in
                        let lhsBroad = Self.isTooBroadDirectory(lhs.key)
                        let rhsBroad = Self.isTooBroadDirectory(rhs.key)
                        if lhsBroad != rhsBroad { return !lhsBroad }
                        if lhs.value != rhs.value { return lhs.value > rhs.value }
                        return lhs.key < rhs.key
                    }
                    .first?.key ?? (effectivePaths[0] as NSString).deletingLastPathComponent
                destination = WriteDestination(
                    primaryPath: bestDir,
                    directoryPath: bestDir,
                    displayPath: "\(ByteFormatting.abbreviateHomePath(bestDir)) (\(effectivePaths.count) items)",
                    volumeName: volName,
                    fileCount: effectivePaths.count,
                    additionalPaths: Array(effectivePaths.prefix(10))
                )
            }
        }

        let isTrash = matchingPaths.contains(where: { Self.isTrashPath($0) })
        let originName = isTrash ? "Finder / Trash" : "Filesystem Cleanup"
        let origin = ProcessOrigin(
            key: ProcessKey(pid: -1, startTimeSec: UInt64(max(0, since.timeIntervalSince1970)), startAbsTime: 0),
            name: originName,
            executablePath: isTrash ? "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder" : "",
            bundlePath: isTrash ? "/System/Library/CoreServices/Finder.app" : nil
        )

        return ResolvedWriteContext(origin: origin, destination: destination)
    }

    public static func isTrashPath(_ path: String) -> Bool {
        path.contains("/.Trash/")
            || path.hasSuffix("/.Trash")
            || path.contains("/.Trashes/")
            || path.hasSuffix("/.Trashes")
    }

    private static func filterOutStrictAncestors(_ sortedPaths: [String]) -> [String] {
        guard sortedPaths.count > 1 else { return sortedPaths }
        var result: [String] = []
        result.reserveCapacity(sortedPaths.count)
        for i in 0..<sortedPaths.count {
            let candidate = sortedPaths[i]
            let prefix = candidate.hasSuffix("/") ? candidate : candidate + "/"
            // Because paths are lexicographically sorted, any descendant immediately follows.
            if i + 1 < sortedPaths.count && sortedPaths[i + 1].hasPrefix(prefix) {
                continue
            }
            result.append(candidate)
        }
        return result
    }

    public static func buildDestination(
        preferredPrimaryPath: String?,
        allPaths: [String],
        volumeMonitor: VolumeSpaceMonitor
    ) -> WriteDestination {
        let filtered = Array(Set(allPaths.filter { !$0.isEmpty && !isNoiseDestinationPath($0) }))
        guard !filtered.isEmpty else {
            return .unknown
        }

        // Rank paths by cached on-disk file size (O(N) stat calls instead of O(N log N)).
        let primary: String
        if let preferredPrimaryPath, !preferredPrimaryPath.isEmpty {
            primary = preferredPrimaryPath
        } else {
            var bestPath = filtered[0]
            var bestSize = fileSize(at: bestPath)
            for path in filtered.dropFirst() {
                let sz = fileSize(at: path)
                if sz > bestSize {
                    bestSize = sz
                    bestPath = path
                }
            }
            primary = bestPath
        }

        let volumeName = volumeMonitor.volumeName(forPath: primary)

        if filtered.count == 1 {
            let dir = (primary as NSString).deletingLastPathComponent
            return WriteDestination(
                primaryPath: primary,
                directoryPath: dir,
                displayPath: ByteFormatting.abbreviateHomePath(primary),
                volumeName: volumeName,
                fileCount: 1,
                additionalPaths: []
            )
        }

        // When 3+ files were written, collapse to their deepest common directory ONLY if that directory
        // is specific enough (never collapse to "/", "/Users", "~", "/Volumes", or "/private/var").
        if filtered.count >= 3,
           let commonDir = commonParentDirectory(of: filtered),
           !isTooBroadDirectory(commonDir)
        {
            let extras = filtered.filter { $0 != primary }.sorted()
            return WriteDestination(
                primaryPath: primary,
                directoryPath: commonDir,
                displayPath: "\(ByteFormatting.abbreviateHomePath(commonDir)) (\(filtered.count) files)",
                volumeName: volumeName,
                fileCount: filtered.count,
                additionalPaths: Array(extras.prefix(10))
            )
        }

        let dir = (primary as NSString).deletingLastPathComponent
        let extras = filtered.filter { $0 != primary }.sorted()
        let suffix = extras.isEmpty ? "" : " (+\(extras.count) more)"
        return WriteDestination(
            primaryPath: primary,
            directoryPath: dir,
            displayPath: ByteFormatting.abbreviateHomePath(primary) + suffix,
            volumeName: volumeName,
            fileCount: filtered.count,
            additionalPaths: Array(extras.prefix(10))
        )
    }

    public static func commonParentDirectory(of paths: [String]) -> String? {
        guard !paths.isEmpty else { return nil }
        var common = ((paths[0] as NSString).deletingLastPathComponent as NSString).pathComponents
        for path in paths.dropFirst() {
            let comps = ((path as NSString).deletingLastPathComponent as NSString).pathComponents
            let limit = min(common.count, comps.count)
            var matched = 0
            while matched < limit && common[matched] == comps[matched] {
                matched += 1
            }
            common = Array(common.prefix(matched))
            if common.isEmpty { return nil }
        }
        return NSString.path(withComponents: common)
    }

    public static func isTooBroadDirectory(_ dir: String) -> Bool {
        let std = (dir as NSString).standardizingPath
        let home = (FileManager.default.homeDirectoryForCurrentUser.path as NSString).standardizingPath
        let broad: Set<String> = [
            "/", "/Users", home, "/Volumes", "/private", "/private/var", "/var", "/tmp", "/private/tmp"
        ]
        return broad.contains(std)
    }

    private static func pickSourceFile(
        from vnodes: [OpenVnodeInfo],
        excludingExecutable execPath: String,
        excludingDestinations destinations: Set<String>
    ) -> String? {
        let minSourceSize: UInt64 = 1_000_000 // 1 MB
        return vnodes
            .filter { fd in
                fd.isReadOnly
                    && fd.isRegularFile
                    && fd.size >= minSourceSize
                    && fd.path != execPath
                    && !destinations.contains(fd.path)
                    && !isSystemOrBinaryPath(fd.path)
            }
            .max(by: { $0.size < $1.size })?
            .path
    }

    private static func isNoiseDestinationPath(_ path: String) -> Bool {
        if path.hasPrefix("/dev/")
            || path.hasPrefix("/private/var/run/")
            || path.hasPrefix("/System/Library/")
            || path.hasPrefix("/usr/lib/")
        {
            return true
        }
        let name = (path as NSString).lastPathComponent
        if name == ".DS_Store" || name.hasSuffix(".lock") {
            return true
        }
        return false
    }

    private static func isSystemOrBinaryPath(_ path: String) -> Bool {
        if path.hasPrefix("/System/")
            || path.hasPrefix("/usr/")
            || path.hasPrefix("/Library/Apple/")
            || path.hasPrefix("/Library/Fonts/")
            || path.hasPrefix("/private/var/db/")
            || path.contains(".framework/")
            || path.contains("/Contents/MacOS/")
            || path.contains("/Contents/Resources/")
        {
            return true
        }
        let ext = (path as NSString).pathExtension.lowercased()
        let ignoredExts: Set<String> = [
            "dylib", "so", "o", "a", "car", "nib", "ttf", "otf", "ttc", "icns", "strings", "loctable", "plist"
        ]
        return ignoredExts.contains(ext)
    }

    private static func fileSize(at path: String) -> UInt64 {
        var st = Darwin.stat()
        guard lstat(path, &st) == 0 else { return 0 }
        return UInt64(max(0, st.st_size))
    }
}
