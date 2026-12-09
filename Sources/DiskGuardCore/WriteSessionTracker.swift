import Foundation

public enum WriteAlertEvent: Sendable, Equatable {
    case started(WriteAlert)
    case updated(WriteAlert)
    case completed(WriteAlert)
    case dismissed(UUID)
}

public final class WriteSessionTracker {
    private struct CounterBaseline {
        var logicalWrites: UInt64
        var physicalWrites: UInt64
        var lastSeenAt: Date
    }

    private struct ActiveSession {
        let id: UUID
        let key: ProcessKey
        let startedAt: Date
        var lastWriteAt: Date
        var sessionLogicalBytes: UInt64
        var sessionPhysicalBytes: UInt64
        var cumulativeBytes: UInt64
        /// Net free bytes reclaimed on the target volume during this write session (compaction/strip).
        var cumulativeFreedBytes: UInt64
        var kind: DiskActivityKind
        var smoothedBytesPerSecond: Double
        var observedWritePaths: Set<String>
        var observedFileSizes: [String: UInt64]
        var lastSample: ProcessWriteSample
        var origin: ProcessOrigin?
        var destination: WriteDestination?
        var hasTriggeredAlert: Bool
        var isPaused: Bool
        var isDismissed: Bool
    }

    private struct DeletionSession {
        let id: UUID
        let mountPoint: String
        let syntheticKey: ProcessKey
        let startedAt: Date
        var lastFreedAt: Date
        var cumulativeFreedBytes: UInt64
        var smoothedBytesPerSecond: Double
        var origin: ProcessOrigin?
        var destination: WriteDestination?
        var hasTriggeredAlert: Bool
        var isDismissed: Bool
    }

    private let resolver: DestinationResolving
    private let isProcessAlive: @Sendable (Int32) -> Bool
    private let idleTimeoutSeconds: TimeInterval
    private let maxHistoryCount: Int
    private let maxObservedPathsPerSession = 64
    private let trackerStartEpochSec: UInt64

    private var hasCompletedBaseline = false
    private var baselines: [ProcessKey: CounterBaseline] = [:]
    private var volumeFreeBaselines: [String: (freeBytes: UInt64, seenAt: Date)] = [:]
    private var sessions: [ProcessKey: ActiveSession] = [:]
    private var deletionSessions: [String: DeletionSession] = [:]
    private var history: [WriteAlert] = []

    public private(set) var settings: DiskGuardSettings

    public init(
        settings: DiskGuardSettings = DiskGuardSettings(),
        resolver: DestinationResolving,
        isProcessAlive: @escaping @Sendable (Int32) -> Bool = { _ in false },
        idleTimeoutSeconds: TimeInterval = 8.0,
        maxHistoryCount: Int = 30,
        trackerStartDate: Date = Date()
    ) {
        self.settings = settings
        self.resolver = resolver
        self.isProcessAlive = isProcessAlive
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.maxHistoryCount = maxHistoryCount
        self.trackerStartEpochSec = UInt64(max(0, trackerStartDate.timeIntervalSince1970))
    }

    public var activeAlerts: [WriteAlert] {
        let writeAlerts = sessions.values
            .filter { $0.hasTriggeredAlert && !$0.isDismissed }
            .map { makeAlert(from: $0, state: $0.isPaused ? .paused : .active) }
        let delAlerts = deletionSessions.values
            .filter { $0.hasTriggeredAlert && !$0.isDismissed }
            .map { makeDeletionAlert(from: $0, state: .active) }
        return (writeAlerts + delAlerts).sorted { $0.startedAt > $1.startedAt }
    }

    public var pausedKeys: [ProcessKey] {
        sessions.values.filter(\.isPaused).map(\.key)
    }

    public var recentHistory: [WriteAlert] {
        history
    }

    public func updateSettings(_ newSettings: DiskGuardSettings) -> [WriteAlertEvent] {
        let wasEnabled = self.settings.monitoringEnabled
        self.settings = newSettings
        var events: [WriteAlertEvent] = []

        if wasEnabled && !newSettings.monitoringEnabled {
            for (key, session) in sessions {
                if session.hasTriggeredAlert && !session.isDismissed {
                    events.append(.dismissed(session.id))
                }
                sessions.removeValue(forKey: key)
            }
            for (mount, del) in deletionSessions {
                if del.hasTriggeredAlert && !del.isDismissed {
                    events.append(.dismissed(del.id))
                }
                deletionSessions.removeValue(forKey: mount)
            }
            return events
        }

        for (key, session) in sessions where session.hasTriggeredAlert {
            let destPath = session.destination?.primaryPath ?? ""
            let destDir = session.destination?.directoryPath ?? ""
            let originName = session.origin?.name ?? session.lastSample.name
            if newSettings.isMuted(processName: originName, executablePath: session.lastSample.executablePath)
                || newSettings.isMuted(processName: session.lastSample.name, executablePath: session.lastSample.executablePath)
                || newSettings.isIgnored(path: destPath)
                || newSettings.isIgnored(path: destDir)
            {
                if !session.isDismissed {
                    events.append(.dismissed(session.id))
                }
                sessions.removeValue(forKey: key)
            }
        }

        for (mount, del) in deletionSessions where del.hasTriggeredAlert {
            let destPath = del.destination?.primaryPath ?? ""
            let destDir = del.destination?.directoryPath ?? ""
            let originName = del.origin?.name ?? ""
            if newSettings.isMuted(processName: originName, executablePath: del.origin?.executablePath ?? "")
                || newSettings.isIgnored(path: destPath)
                || newSettings.isIgnored(path: destDir)
            {
                if !del.isDismissed {
                    events.append(.dismissed(del.id))
                }
                deletionSessions.removeValue(forKey: mount)
            }
        }
        return events
    }

    public func markProcessPaused(_ key: ProcessKey, paused: Bool, at now: Date = Date()) -> WriteAlertEvent? {
        guard var session = sessions[key], session.hasTriggeredAlert else { return nil }
        session.isPaused = paused
        if paused {
            session.smoothedBytesPerSecond = 0
        } else {
            session.lastWriteAt = now
        }
        sessions[key] = session
        guard !session.isDismissed else { return nil }
        return .updated(makeAlert(from: session, state: paused ? .paused : .active))
    }

    /// Marks an active alert as dismissed without deleting the session, so an ongoing 5 GB write
    /// or bulk deletion won't re-trigger duplicate alerts every 100 MB.
    public func dismissActiveAlert(id: UUID) -> ProcessKey? {
        if let key = sessions.first(where: { $0.value.id == id })?.key,
           var session = sessions[key]
        {
            let wasPausedKey = session.isPaused ? key : nil
            session.isDismissed = true
            session.isPaused = false
            if session.hasTriggeredAlert {
                recordHistory(makeAlert(from: session, state: .completed))
            }
            sessions[key] = session
            return wasPausedKey
        }

        if let mount = deletionSessions.first(where: { $0.value.id == id })?.key,
           var del = deletionSessions[mount]
        {
            del.isDismissed = true
            if del.hasTriggeredAlert {
                recordHistory(makeDeletionAlert(from: del, state: .completed))
            }
            deletionSessions[mount] = del
        }
        return nil
    }

    public func clearHistory() {
        history.removeAll()
    }

    /// Processes a single polling tick of process write counters and optional per-volume free bytes.
    public func ingest(
        samples: [ProcessWriteSample],
        volumeFreeBytes: [String: UInt64] = [:],
        at now: Date
    ) -> [WriteAlertEvent] {
        guard settings.monitoringEnabled else {
            for sample in samples {
                baselines[sample.key] = CounterBaseline(
                    logicalWrites: sample.logicalWrites,
                    physicalWrites: sample.physicalWrites,
                    lastSeenAt: now
                )
            }
            for (mount, free) in volumeFreeBytes {
                volumeFreeBaselines[mount] = (free, now)
            }
            hasCompletedBaseline = true
            return []
        }

        if !hasCompletedBaseline {
            for sample in samples {
                baselines[sample.key] = CounterBaseline(
                    logicalWrites: sample.logicalWrites,
                    physicalWrites: sample.physicalWrites,
                    lastSeenAt: now
                )
            }
            for (mount, free) in volumeFreeBytes {
                volumeFreeBaselines[mount] = (free, now)
            }
            hasCompletedBaseline = true
            return []
        }

        var events: [WriteAlertEvent] = []
        let activeKeysThisTick = Set(samples.map(\.key))
        let nowEpochSec = UInt64(max(0, now.timeIntervalSince1970))
        let earlyLockOnBytes = min(
            settings.thresholdBytes,
            min(UInt64(10_000_000), max(UInt64(1_000_000), settings.thresholdBytes / 10))
        )

        // Compute per-mount freed space delta on this tick.
        var freedDeltaByMount: [String: (delta: UInt64, elapsed: TimeInterval)] = [:]
        for (mount, currentFree) in volumeFreeBytes {
            if let prev = volumeFreeBaselines[mount] {
                let delta = currentFree > prev.freeBytes ? (currentFree - prev.freeBytes) : 0
                let elapsed = max(0.2, now.timeIntervalSince(prev.seenAt))
                if delta > 0 {
                    freedDeltaByMount[mount] = (delta, elapsed)
                }
            }
            volumeFreeBaselines[mount] = (currentFree, now)
        }

        var claimedMountsForCompaction = Set<String>()

        for sample in samples {
            let dLogical: UInt64
            let dPhysical: UInt64
            let elapsedSeconds: TimeInterval

            if let previous = baselines[sample.key] {
                dLogical = sample.logicalWrites >= previous.logicalWrites
                    ? sample.logicalWrites - previous.logicalWrites
                    : 0
                dPhysical = sample.physicalWrites >= previous.physicalWrites
                    ? sample.physicalWrites - previous.physicalWrites
                    : 0
                elapsedSeconds = max(0.2, now.timeIntervalSince(previous.lastSeenAt))
            } else {
                let isFreshlySpawned = sample.key.startTimeSec >= trackerStartEpochSec
                    && nowEpochSec <= sample.key.startTimeSec + 5
                if isFreshlySpawned {
                    dLogical = sample.logicalWrites
                    dPhysical = sample.physicalWrites
                } else {
                    dLogical = 0
                    dPhysical = 0
                }
                elapsedSeconds = 1.0
            }

            baselines[sample.key] = CounterBaseline(
                logicalWrites: sample.logicalWrites,
                physicalWrites: sample.physicalWrites,
                lastSeenAt: now
            )

            if settings.isMuted(processName: sample.name, executablePath: sample.executablePath) {
                continue
            }

            if var existing = sessions[sample.key] {
                existing.sessionLogicalBytes &+= dLogical
                existing.sessionPhysicalBytes &+= dPhysical
                let newCumulative = max(existing.sessionLogicalBytes, existing.sessionPhysicalBytes)
                let effectiveDelta = newCumulative >= existing.cumulativeBytes
                    ? newCumulative - existing.cumulativeBytes
                    : 0
                existing.cumulativeBytes = newCumulative
                existing.lastSample = sample

                // Check if net free space increased on the destination's mount during this rewrite/compaction.
                let mount = mountPoint(for: existing.destination?.primaryPath)
                let mountFreed = freedDeltaByMount[mount]?.delta ?? 0
                if mountFreed > 0 && (effectiveDelta > 0 || existing.cumulativeBytes >= earlyLockOnBytes) {
                    existing.cumulativeFreedBytes &+= mountFreed
                    if existing.cumulativeFreedBytes >= minCompactionReclaimThreshold {
                        existing.kind = .deletion
                        claimedMountsForCompaction.insert(mount)
                    }
                }

                if effectiveDelta > 0 {
                    existing.lastWriteAt = now
                    let instantRate = Double(effectiveDelta) / elapsedSeconds
                    existing.smoothedBytesPerSecond = existing.smoothedBytesPerSecond == 0
                        ? instantRate
                        : (existing.smoothedBytesPerSecond * 0.4 + instantRate * 0.6)
                } else {
                    existing.smoothedBytesPerSecond *= 0.35
                    if existing.smoothedBytesPerSecond < 1_000 {
                        existing.smoothedBytesPerSecond = 0
                    }
                }

                if existing.isDismissed {
                    sessions[sample.key] = existing
                    continue
                }

                let shouldResolve = (existing.cumulativeBytes >= earlyLockOnBytes && effectiveDelta > 0)
                    || (existing.cumulativeBytes >= settings.thresholdBytes && !existing.hasTriggeredAlert)
                if shouldResolve {
                    if !applyResolution(to: &existing, sample: sample, now: now) {
                        if existing.hasTriggeredAlert {
                            events.append(.dismissed(existing.id))
                        }
                        sessions.removeValue(forKey: sample.key)
                        continue
                    }
                }

                let crossedThreshold = existing.cumulativeBytes >= settings.thresholdBytes
                    || existing.cumulativeFreedBytes >= settings.thresholdBytes
                if crossedThreshold {
                    let wasTriggered = existing.hasTriggeredAlert
                    existing.hasTriggeredAlert = true
                    sessions[sample.key] = existing
                    let willExpireThisTick = !existing.isPaused
                        && now.timeIntervalSince(existing.lastWriteAt) >= idleTimeoutSeconds
                    if !willExpireThisTick && (!wasTriggered || effectiveDelta > 0 || mountFreed > 0 || existing.smoothedBytesPerSecond > 0) {
                        let alert = makeAlert(from: existing, state: existing.isPaused ? .paused : .active)
                        events.append(wasTriggered ? .updated(alert) : .started(alert))
                    }
                } else {
                    sessions[sample.key] = existing
                }
                continue
            }

            let initialEffective = max(dLogical, dPhysical)
            let minStartDelta: UInt64 = 64_000
            if initialEffective < minStartDelta {
                continue
            }

            let instantRate = Double(initialEffective) / elapsedSeconds
            var session = ActiveSession(
                id: UUID(),
                key: sample.key,
                startedAt: now,
                lastWriteAt: now,
                sessionLogicalBytes: dLogical,
                sessionPhysicalBytes: dPhysical,
                cumulativeBytes: initialEffective,
                cumulativeFreedBytes: 0,
                kind: .write,
                smoothedBytesPerSecond: instantRate,
                observedWritePaths: [],
                observedFileSizes: [:],
                lastSample: sample,
                origin: nil,
                destination: nil,
                hasTriggeredAlert: false,
                isPaused: false,
                isDismissed: false
            )

            if session.cumulativeBytes >= earlyLockOnBytes || session.cumulativeBytes >= settings.thresholdBytes {
                if !applyResolution(to: &session, sample: sample, now: now) {
                    continue
                }
            }

            let mount = mountPoint(for: session.destination?.primaryPath)
            if let mountFreed = freedDeltaByMount[mount]?.delta, mountFreed >= minCompactionReclaimThreshold {
                session.cumulativeFreedBytes = mountFreed
                session.kind = .deletion
                claimedMountsForCompaction.insert(mount)
            }

            if session.cumulativeBytes >= settings.thresholdBytes || session.cumulativeFreedBytes >= settings.thresholdBytes {
                session.hasTriggeredAlert = true
                sessions[sample.key] = session
                let alert = makeAlert(from: session, state: .active)
                events.append(.started(alert))
            } else {
                sessions[sample.key] = session
            }
        }

        // Process pure bulk deletions (unclaimed volume free-space jumps >= threshold).
        let minDeletionStartDelta: UInt64 = 2_000_000 // 2 MB floor avoids tiny APFS metadata noise
        for (mount, info) in freedDeltaByMount {
            guard !claimedMountsForCompaction.contains(mount) else { continue }
            guard info.delta >= minDeletionStartDelta else { continue }

            let rate = Double(info.delta) / info.elapsed
            var del: DeletionSession
            if var existing = deletionSessions[mount] {
                existing.cumulativeFreedBytes &+= info.delta
                existing.lastFreedAt = now
                existing.smoothedBytesPerSecond = existing.smoothedBytesPerSecond == 0
                    ? rate
                    : (existing.smoothedBytesPerSecond * 0.4 + rate * 0.6)
                del = existing
            } else {
                del = DeletionSession(
                    id: UUID(),
                    mountPoint: mount,
                    syntheticKey: ProcessKey(pid: -1, startTimeSec: nowEpochSec, startAbsTime: 0),
                    startedAt: now,
                    lastFreedAt: now,
                    cumulativeFreedBytes: info.delta,
                    smoothedBytesPerSecond: rate,
                    origin: nil,
                    destination: nil,
                    hasTriggeredAlert: false,
                    isDismissed: false
                )
            }

            if del.isDismissed {
                deletionSessions[mount] = del
                continue
            }

            if del.cumulativeFreedBytes >= settings.thresholdBytes {
                let resolved = resolver.resolveDeletion(
                    volumeMountPoint: mount,
                    since: del.startedAt,
                    now: now
                )
                del.origin = resolved.origin
                del.destination = resolved.destination

                if settings.isMuted(processName: resolved.origin.name, executablePath: resolved.origin.executablePath)
                    || settings.isIgnored(path: resolved.destination.primaryPath)
                    || settings.isIgnored(path: resolved.destination.directoryPath)
                {
                    if del.hasTriggeredAlert {
                        events.append(.dismissed(del.id))
                    }
                    deletionSessions.removeValue(forKey: mount)
                    continue
                }

                let wasTriggered = del.hasTriggeredAlert
                del.hasTriggeredAlert = true
                deletionSessions[mount] = del
                let alert = makeDeletionAlert(from: del, state: .active)
                events.append(wasTriggered ? .updated(alert) : .started(alert))
            } else {
                deletionSessions[mount] = del
            }
        }

        // Expire idle or exited write sessions.
        let keysToCheck = Array(sessions.keys)
        for key in keysToCheck {
            guard var session = sessions[key] else { continue }
            let processExited = !activeKeysThisTick.contains(key)
            let isIdle = !session.isPaused && now.timeIntervalSince(session.lastWriteAt) >= idleTimeoutSeconds

            if processExited || isIdle {
                sessions.removeValue(forKey: key)
                if session.hasTriggeredAlert && !session.isDismissed {
                    session.smoothedBytesPerSecond = 0
                    let completed = makeAlert(from: session, state: .completed)
                    recordHistory(completed)
                    events.append(.completed(completed))
                }
            }
        }

        // Expire idle deletion sessions.
        let deletionIdleTimeout = min(idleTimeoutSeconds, 5.0)
        for mount in Array(deletionSessions.keys) {
            guard var del = deletionSessions[mount] else { continue }
            let isIdle = now.timeIntervalSince(del.lastFreedAt) >= deletionIdleTimeout
            if isIdle {
                deletionSessions.removeValue(forKey: mount)
                if del.hasTriggeredAlert && !del.isDismissed {
                    del.smoothedBytesPerSecond = 0
                    let completed = makeDeletionAlert(from: del, state: .completed)
                    recordHistory(completed)
                    events.append(.completed(completed))
                }
            }
        }

        if baselines.count > 1_024 {
            let staleCutoff = now.addingTimeInterval(-60)
            baselines = baselines.filter { key, value in
                activeKeysThisTick.contains(key)
                    || value.lastSeenAt >= staleCutoff
                    || isProcessAlive(key.pid)
            }
        }

        return events
    }

    private var minCompactionReclaimThreshold: UInt64 {
        min(UInt64(50_000_000), max(UInt64(5_000_000), settings.thresholdBytes / 2))
    }

    private func mountPoint(for path: String?) -> String {
        guard let path, path.hasPrefix("/Volumes/") else { return "/" }
        let comps = (path as NSString).pathComponents
        if comps.count >= 3 {
            return NSString.path(withComponents: Array(comps[0...2]))
        }
        return "/"
    }

    private func applyResolution(to session: inout ActiveSession, sample: ProcessWriteSample, now: Date) -> Bool {
        let resolved = resolver.resolve(
            sample: sample,
            observedWritePaths: session.observedWritePaths,
            observedFileSizes: session.observedFileSizes,
            previousOrigin: session.origin,
            sessionStart: session.startedAt,
            now: now
        )

        session.observedFileSizes = resolved.observedFileSizes

        for path in resolved.confirmedWritePaths {
            if session.observedWritePaths.count < maxObservedPathsPerSession {
                session.observedWritePaths.insert(path)
            }
        }

        if !resolved.destination.primaryPath.isEmpty {
            session.destination = resolved.destination
        } else if session.destination == nil {
            session.destination = resolved.destination
        }

        var mergedOrigin = resolved.origin
        if mergedOrigin.sourcePath == nil {
            mergedOrigin.sourcePath = session.origin?.sourcePath
        }
        if mergedOrigin.sourceURL == nil {
            mergedOrigin.sourceURL = session.origin?.sourceURL
        }
        session.origin = mergedOrigin

        let resolvedDestPath = session.destination?.primaryPath ?? ""
        let resolvedDestDir = session.destination?.directoryPath ?? ""
        if settings.isMuted(processName: mergedOrigin.name, executablePath: mergedOrigin.executablePath)
            || settings.isMuted(processName: sample.name, executablePath: sample.executablePath)
            || settings.isIgnored(path: resolvedDestPath)
            || settings.isIgnored(path: resolvedDestDir)
        {
            return false
        }
        return true
    }

    private func makeAlert(from session: ActiveSession, state: WriteAlert.State) -> WriteAlert {
        let origin = session.origin ?? ProcessOrigin(
            key: session.key,
            name: session.lastSample.name,
            executablePath: session.lastSample.executablePath
        )
        let destination = session.destination ?? .unknown
        return WriteAlert(
            id: session.id,
            sessionKey: session.key,
            kind: session.kind,
            origin: origin,
            destination: destination,
            bytesWritten: session.cumulativeBytes,
            bytesFreed: session.cumulativeFreedBytes,
            bytesPerSecond: state == .completed ? 0 : session.smoothedBytesPerSecond,
            startedAt: session.startedAt,
            lastUpdatedAt: session.lastWriteAt,
            state: state
        )
    }

    private func makeDeletionAlert(from del: DeletionSession, state: WriteAlert.State) -> WriteAlert {
        let origin = del.origin ?? ProcessOrigin(
            key: del.syntheticKey,
            name: "Filesystem Cleanup",
            executablePath: ""
        )
        let destination = del.destination ?? WriteDestination(
            primaryPath: del.mountPoint,
            directoryPath: del.mountPoint,
            displayPath: del.mountPoint,
            volumeName: "Macintosh HD",
            fileCount: 0
        )
        return WriteAlert(
            id: del.id,
            sessionKey: del.syntheticKey,
            kind: .deletion,
            origin: origin,
            destination: destination,
            bytesWritten: 0,
            bytesFreed: del.cumulativeFreedBytes,
            bytesPerSecond: state == .completed ? 0 : del.smoothedBytesPerSecond,
            startedAt: del.startedAt,
            lastUpdatedAt: del.lastFreedAt,
            state: state
        )
    }

    private func recordHistory(_ alert: WriteAlert) {
        history.removeAll { $0.id == alert.id }
        history.insert(alert, at: 0)
        if history.count > maxHistoryCount {
            history.removeLast(history.count - maxHistoryCount)
        }
    }
}
