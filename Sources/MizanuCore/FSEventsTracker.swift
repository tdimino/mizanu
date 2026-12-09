import CoreServices
import Darwin
import Foundation

public struct RecentFileEvent: Sendable, Equatable {
    public let path: String
    public let size: UInt64
    public let growthBytes: UInt64
    public let timestamp: Date

    public init(path: String, size: UInt64, growthBytes: UInt64, timestamp: Date) {
        self.path = path
        self.size = size
        self.growthBytes = growthBytes
        self.timestamp = timestamp
    }
}

public struct RecentRemovalEvent: Sendable, Equatable {
    public let path: String
    public let timestamp: Date

    public init(path: String, timestamp: Date) {
        self.path = path
        self.timestamp = timestamp
    }
}

/// Passive, bounded FSEvents ring buffer for correlating rapid writes whose FDs close between 1s samples.
public final class FSEventsTracker: @unchecked Sendable {
    private final class WeakBox {
        weak var tracker: FSEventsTracker?
        init(_ tracker: FSEventsTracker) {
            self.tracker = tracker
        }
    }

    private struct SizeRecord {
        var size: UInt64
        var seenAt: Date
    }

    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "com.mizanu.fsevents", qos: .utility)

    private var recentEvents: [RecentFileEvent] = []
    private var recentRemovals: [RecentRemovalEvent] = []
    private var knownSizes: [String: SizeRecord] = [:]
    private let maxBufferedEvents = 600
    private let maxBufferedRemovals = 400
    private let maxKnownSizes = 4_000
    private let retentionSeconds: TimeInterval = 35

    public init() {}

    deinit {
        stop()
    }

    public func start(paths: [String]? = nil) {
        lock.lock()
        guard stream == nil else {
            lock.unlock()
            return
        }

        let watchPaths = paths ?? Self.defaultWatchPaths()
        guard !watchPaths.isEmpty else {
            lock.unlock()
            return
        }

        let cfPaths = watchPaths as CFArray
        let box = WeakBox(self)
        let retainedBoxPtr = Unmanaged.passRetained(box).toOpaque()

        var context = FSEventStreamContext(
            version: 0,
            info: retainedBoxPtr,
            retain: { ptr in
                guard let ptr else { return nil }
                _ = Unmanaged<WeakBox>.fromOpaque(ptr).retain()
                return ptr
            },
            release: { ptr in
                guard let ptr else { return }
                Unmanaged<WeakBox>.fromOpaque(ptr).release()
            },
            copyDescription: nil
        )

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagUseCFTypes
        )

        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
            guard let info else { return }
            let box = Unmanaged<WeakBox>.fromOpaque(info).takeUnretainedValue()
            guard let tracker = box.tracker else { return }
            let pathsArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            guard let swiftPaths = pathsArray as? [String] else { return }
            let count = min(numEvents, swiftPaths.count)

            var candidates: [(path: String, isCreated: Bool)] = []
            candidates.reserveCapacity(count)
            var removedPaths: [String] = []

            // Exclude ItemInodeMetaMod to avoid Spotlight/xattr/chmod false writes on untouched huge files.
            let interestingMask = UInt32(
                kFSEventStreamEventFlagItemCreated
                    | kFSEventStreamEventFlagItemModified
                    | kFSEventStreamEventFlagItemRenamed
            )
            let createdBit = UInt32(kFSEventStreamEventFlagItemCreated)
            let dirBit = UInt32(kFSEventStreamEventFlagItemIsDir)
            let removedBit = UInt32(kFSEventStreamEventFlagItemRemoved)

            for i in 0..<count {
                let flag = eventFlags[i]
                let path = swiftPaths[i]
                let hasRemoved = (flag & removedBit) != 0
                let hasInteresting = (flag & interestingMask) != 0

                if hasRemoved {
                    if hasInteresting {
                        // Coalesced ItemRemoved | ItemCreated (atomic save / replace):
                        // if the file still exists on disk, treat as modified/created instead of removed.
                        var st = Darwin.stat()
                        if lstat(path, &st) == 0 {
                            if (flag & dirBit) == 0 {
                                candidates.append((path, (flag & createdBit) != 0))
                            }
                            continue
                        }
                    }
                    removedPaths.append(path)
                    continue
                }
                if (flag & dirBit) != 0 {
                    continue
                }
                if hasInteresting {
                    candidates.append((path, (flag & createdBit) != 0))
                }
            }

            if !candidates.isEmpty {
                tracker.recordModifiedPaths(candidates)
            }
            if !removedPaths.isEmpty {
                tracker.recordRemovedPaths(removedPaths)
            }
        }

        let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            cfPaths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.5,
            flags
        )
        // Balance our initial passRetained; FSEventStreamCreate retained via context.retain if created.
        Unmanaged<WeakBox>.fromOpaque(retainedBoxPtr).release()

        guard let created else {
            lock.unlock()
            return
        }

        FSEventStreamSetDispatchQueue(created, queue)
        if FSEventStreamStart(created) {
            self.stream = created
        } else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
        }
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        let activeStream = stream
        stream = nil
        lock.unlock()

        if let activeStream {
            FSEventStreamStop(activeStream)
            FSEventStreamInvalidate(activeStream)
            FSEventStreamRelease(activeStream)
        }
    }

    /// Returns recent file write events with positive byte growth within the specified window.
    public func recentWrites(since cutoff: Date) -> [RecentFileEvent] {
        lock.lock()
        defer { lock.unlock() }
        return recentEvents
            .filter { $0.timestamp >= cutoff && $0.growthBytes > 0 }
            .sorted { lhs, rhs in
                if lhs.growthBytes != rhs.growthBytes {
                    return lhs.growthBytes > rhs.growthBytes
                }
                return lhs.size > rhs.size
            }
    }

    /// Directly evaluates a path update (exposed internally/publicly for deterministic unit testing).
    @discardableResult
    public func recordObservedFileSize(path: String, size: UInt64, isCreated: Bool = false, at now: Date = Date()) -> RecentFileEvent? {
        guard !Self.shouldIgnorePath(path), size >= 65_536 else { return nil }
        lock.lock()
        defer { lock.unlock() }

        let previous = knownSizes[path]?.size
        knownSizes[path] = SizeRecord(size: size, seenAt: now)

        let growth: UInt64
        if let previous {
            growth = size > previous ? (size - previous) : 0
        } else {
            // Only treat unseen files as full-size growth; subsequent same-size events report 0 growth.
            growth = isCreated ? size : size
        }

        guard growth > 0 else { return nil }
        let event = RecentFileEvent(path: path, size: size, growthBytes: growth, timestamp: now)
        recentEvents.append(event)
        pruneLocked(now: now)
        return event
    }

    /// Returns recent file/directory removals within the specified window.
    public func recentDeletions(since cutoff: Date) -> [RecentRemovalEvent] {
        lock.lock()
        defer { lock.unlock() }
        return recentRemovals.filter { $0.timestamp >= cutoff }
    }

    /// Injects a synthetic removal event directly (useful for deterministic unit tests).
    public func injectRemovalForTesting(_ event: RecentRemovalEvent) {
        lock.lock()
        recentRemovals.append(event)
        lock.unlock()
    }

    private func recordRemovedPaths(_ paths: [String]) {
        let now = Date()
        let valid = paths.filter { !Self.shouldIgnorePath($0) }
        guard !valid.isEmpty else { return }

        lock.lock()
        for path in valid {
            knownSizes.removeValue(forKey: path)
            recentRemovals.append(RecentRemovalEvent(path: path, timestamp: now))
        }
        let expiry = now.addingTimeInterval(-retentionSeconds)
        if recentRemovals.count > maxBufferedRemovals {
            recentRemovals.removeAll { $0.timestamp < expiry }
            if recentRemovals.count > maxBufferedRemovals {
                recentRemovals.removeFirst(recentRemovals.count - maxBufferedRemovals)
            }
        }
        lock.unlock()
    }

    /// Injects a synthetic event directly (useful for deterministic unit tests).
    public func injectForTesting(_ event: RecentFileEvent) {
        lock.lock()
        recentEvents.append(event)
        lock.unlock()
    }

    private func recordModifiedPaths(_ candidates: [(path: String, isCreated: Bool)]) {
        let now = Date()
        var statResults: [(path: String, size: UInt64, isCreated: Bool)] = []
        statResults.reserveCapacity(candidates.count)

        for item in candidates {
            guard !Self.shouldIgnorePath(item.path) else { continue }
            var st = Darwin.stat()
            // Use lstat so symlinks are never followed (prevents blocking on symlinked network mounts).
            guard lstat(item.path, &st) == 0 else { continue }
            guard (st.st_mode & S_IFMT) == S_IFREG else { continue }
            let size = UInt64(max(0, st.st_size))
            guard size >= 65_536 else { continue }
            statResults.append((item.path, size, item.isCreated))
        }

        guard !statResults.isEmpty else { return }

        // Single lock acquisition for the entire batch.
        lock.lock()
        for item in statResults {
            let previous = knownSizes[item.path]?.size
            knownSizes[item.path] = SizeRecord(size: item.size, seenAt: now)

            let growth: UInt64
            if let previous {
                growth = item.size > previous ? (item.size - previous) : 0
            } else {
                growth = item.size
            }

            if growth > 0 {
                recentEvents.append(RecentFileEvent(
                    path: item.path,
                    size: item.size,
                    growthBytes: growth,
                    timestamp: now
                ))
            }
        }
        pruneLocked(now: now)
        lock.unlock()
    }

    private func pruneLocked(now: Date) {
        let expiry = now.addingTimeInterval(-retentionSeconds)
        if recentEvents.count > maxBufferedEvents {
            recentEvents.removeAll { $0.timestamp < expiry }
            if recentEvents.count > maxBufferedEvents {
                recentEvents.removeFirst(recentEvents.count - maxBufferedEvents)
            }
        }
        if knownSizes.count > maxKnownSizes {
            // Evict oldest half instead of wiping all entries (avoids resetting previousSize to 0).
            let sortedKeys = knownSizes.sorted { $0.value.seenAt < $1.value.seenAt }
            let removeCount = knownSizes.count - (maxKnownSizes / 2)
            for idx in 0..<min(removeCount, sortedKeys.count) {
                knownSizes.removeValue(forKey: sortedKeys[idx].key)
            }
        }
    }

    /// Restarts the FSEvents stream to pick up newly mounted external volumes.
    public func refreshWatchPaths() {
        lock.lock()
        let wasRunning = (stream != nil)
        lock.unlock()
        guard wasRunning else { return }
        stop()
        start()
    }

    public static func defaultWatchPaths() -> [String] {
        var paths: [String] = []
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if FileManager.default.fileExists(atPath: home) {
            paths.append(home)
        }
        let tempDir = (NSTemporaryDirectory() as NSString).standardizingPath
        for extra in ["/Volumes", "/private/tmp", "/Applications", "/Users/Shared", tempDir] {
            if !extra.isEmpty,
               !paths.contains(extra),
               FileManager.default.fileExists(atPath: extra)
            {
                paths.append(extra)
            }
        }
        // Explicitly watch each mounted external volume under /Volumes so newly mounted drives deliver events.
        if let volumeEntries = try? FileManager.default.contentsOfDirectory(atPath: "/Volumes") {
            for entry in volumeEntries {
                let full = "/Volumes/\(entry)"
                var st = Darwin.stat()
                // Skip symlinks (e.g. "/Volumes/Macintosh HD" -> "/").
                guard lstat(full, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
                if !paths.contains(full) {
                    paths.append(full)
                }
            }
        }
        return paths
    }

    private static func shouldIgnorePath(_ path: String) -> Bool {
        if path.hasPrefix("/dev/") || path.hasPrefix("/System/Volumes/VM") {
            return true
        }
        let name = (path as NSString).lastPathComponent
        if name == ".DS_Store" || name.hasPrefix(".fseventsd") || path.contains("/.Spotlight-V100/") {
            return true
        }
        return false
    }
}
