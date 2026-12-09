import Foundation

public enum WriteAlertEvent: Sendable, Equatable {
    case started(WriteAlert)
    case updated(WriteAlert)
    case completed(WriteAlert)
    /// Quietly logged completed write/deletion (≥ logThresholdBytes below popup threshold, or dismissed triggered session).
    case logged(WriteAlert, alerted: Bool)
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
        var peakBytesPerSecond: Double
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
        /// Free bytes on this mount right before the deletion burst began (guards against +/- oscillation).
        let baselineFreeBytes: UInt64
        var lastFreedAt: Date
        var netFreedBytes: UInt64
        var peakNetFreedBytes: UInt64
        var smoothedBytesPerSecond: Double
        var peakBytesPerSecond: Double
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

    public private(set) var settings: MizanuSettings

    public init(
        settings: MizanuSettings = MizanuSettings(),
        resolver: DestinationResolving,
        isProcessAlive: @escaping @Sendable (Int32) -> Bool = { _ in false },
        idleTimeoutSeconds: TimeInterval = 8.0,
        maxHistoryCount: Int = 30,
        initialHistory: [WriteAlert] = [],
        trackerStartDate: Date = Date()
    ) {
        self.settings = settings
        self.resolver = resolver
        self.isProcessAlive = isProcessAlive
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.maxHistoryCount = maxHistoryCount
        var seen = Set<UUID>()
        self.history = initialHistory
            .filter { seen.insert($0.id).inserted }
            .prefix(maxHistoryCount)
            .map { $0 }
        self.trackerStartEpochSec = UInt64(max(0, trackerStartDate.timeIntervalSince1970))
    }

    /// Merges asynchronously hydrated history from disk behind any newer in-memory alerts without duplicating IDs.
    public func hydrateHistory(_ hydrated: [WriteAlert]) {
        var seen = Set(history.map(\.id))
        for alert in hydrated {
            guard seen.insert(alert.id).inserted else { continue }
            history.append(alert)
        }
        if history.count > maxHistoryCount {
            history.removeLast(history.count - maxHistoryCount)
        }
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

    public func updateSettings(_ newSettings: MizanuSettings, at now: Date = Date()) -> [WriteAlertEvent] {
        let wasEnabled = self.settings.monitoringEnabled
        self.settings = newSettings
        var events: [WriteAlertEvent] = []

        if wasEnabled && !newSettings.monitoringEnabled {
            for (key, var session) in sessions {
                if session.hasTriggeredAlert && !session.isDismissed {
                    events.append(.dismissed(session.id))
                }
                finalizeWriteSessionForShutdown(&session, at: now, events: &events)
                sessions.removeValue(forKey: key)
            }
            for (mount, var del) in deletionSessions {
                if del.hasTriggeredAlert && !del.isDismissed {
                    events.append(.dismissed(del.id))
                }
                finalizeDeletionSessionForShutdown(&del, at: now, events: &events)
                deletionSessions.removeValue(forKey: mount)
            }
            return events
        }

        // Prune muted/ignored sessions regardless of hasTriggeredAlert so quiet sessions cannot leak into JSONL logs.
        for (key, session) in sessions {
            if isWriteSessionExcluded(session, under: newSettings) {
                if session.hasTriggeredAlert && !session.isDismissed {
                    events.append(.dismissed(session.id))
                }
                sessions.removeValue(forKey: key)
            }
        }

        for (mount, del) in deletionSessions {
            if isDeletionSessionExcluded(del, under: newSettings) {
                if del.hasTriggeredAlert && !del.isDismissed {
                    events.append(.dismissed(del.id))
                }
                deletionSessions.removeValue(forKey: mount)
            }
        }
        return events
    }

    /// Flushes all active and dismissed sessions meeting alert or quiet log thresholds before app shutdown.
    public func flushAllSessionsForShutdown(at now: Date = Date()) -> [WriteAlertEvent] {
        var events: [WriteAlertEvent] = []
        for (key, var session) in sessions {
            finalizeWriteSessionForShutdown(&session, at: now, events: &events)
            sessions.removeValue(forKey: key)
        }
        for (mount, var del) in deletionSessions {
            finalizeDeletionSessionForShutdown(&del, at: now, events: &events)
            deletionSessions.removeValue(forKey: mount)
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
    public func dismissActiveAlert(id: UUID, at now: Date = Date()) -> ProcessKey? {
        if let key = sessions.first(where: { $0.value.id == id })?.key,
           var session = sessions[key]
        {
            let wasPausedKey = session.isPaused ? key : nil
            if session.isPaused {
                // Refresh lastWriteAt so resuming a long-paused process doesn't immediately expire, re-trigger, and double-log.
                session.lastWriteAt = now
            }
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
        let compactionMinWriterBytes = min(
            settings.thresholdBytes,
            min(UInt64(10_000_000), max(UInt64(1_000_000), settings.thresholdBytes / 10))
        )
        let logFloor = settings.logThresholdBytes > 0 ? settings.logThresholdBytes : UInt64.max
        let earlyLockOnBytes = min(compactionMinWriterBytes, logFloor)

        // Phase 0: Update volume free baselines, prune unmounted volumes, and guard against sleep/wake gaps (>15s).
        var freedDeltaByMount: [String: (delta: UInt64, prevFree: UInt64, currentFree: UInt64, elapsed: TimeInterval)] = [:]
        if !volumeFreeBytes.isEmpty {
            let mountedNow = Set(volumeFreeBytes.keys)
            for oldMount in Array(volumeFreeBaselines.keys) where !mountedNow.contains(oldMount) {
                volumeFreeBaselines.removeValue(forKey: oldMount)
                if var del = deletionSessions.removeValue(forKey: oldMount) {
                    finalizeDeletionSession(&del, at: now, includeQuiet: true, events: &events)
                }
            }

            for (mount, currentFree) in volumeFreeBytes {
                if let prev = volumeFreeBaselines[mount] {
                    let elapsed = now.timeIntervalSince(prev.seenAt)
                    // After sleep/wake or missed ticks (>15s gap), re-baseline silently to avoid stale jumps.
                    if elapsed <= 15.0 {
                        let safeElapsed = max(0.2, elapsed)
                        let delta = currentFree > prev.freeBytes ? (currentFree - prev.freeBytes) : 0
                        if delta > 0 {
                            freedDeltaByMount[mount] = (delta, prev.freeBytes, currentFree, safeElapsed)
                        }
                    }
                }
                volumeFreeBaselines[mount] = (currentFree, now)
            }
        }

        // Phase 1: Update & resolve all write sessions first (WITHOUT claiming mount deletions yet).
        var writeDeltaThisTick: [ProcessKey: UInt64] = [:]
        var touchedWriteKeys: [ProcessKey] = []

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
                    elapsedSeconds = max(1.0, now.timeIntervalSince1970 - Double(sample.key.startTimeSec))
                } else {
                    dLogical = 0
                    dPhysical = 0
                    elapsedSeconds = 1.0
                }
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

                if effectiveDelta > 0 {
                    existing.lastWriteAt = now
                    writeDeltaThisTick[sample.key] = effectiveDelta
                    let instantRate = Double(effectiveDelta) / elapsedSeconds
                    existing.smoothedBytesPerSecond = existing.smoothedBytesPerSecond == 0
                        ? instantRate
                        : (existing.smoothedBytesPerSecond * 0.4 + instantRate * 0.6)
                    existing.peakBytesPerSecond = max(existing.peakBytesPerSecond, instantRate)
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

                // Dynamically re-evaluate kind so a huge write cannot stay permanently stuck as .deletion
                // if writes far outgrow earlier reclaimed space.
                existing.kind = Self.classifyKind(
                    cumulativeWritten: existing.cumulativeBytes,
                    cumulativeFreed: existing.cumulativeFreedBytes,
                    reclaimThreshold: minCompactionReclaimThreshold
                )

                sessions[sample.key] = existing
                touchedWriteKeys.append(sample.key)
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
                peakBytesPerSecond: instantRate,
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

            writeDeltaThisTick[sample.key] = initialEffective
            sessions[sample.key] = session
            touchedWriteKeys.append(sample.key)
        }

        // Phase 2: Select AT MOST ONE compaction candidate per mount (never broadcast to multiple writers,
        // never let unresolved <10MB writers or dismissed/paused/idle sessions hijack unrelated deletions).
        var claimedMountsForCompaction = Set<String>()
        var compactionUpdatedKeys = Set<ProcessKey>()
        let availableMounts = Array(volumeFreeBytes.keys)

        for (mount, info) in freedDeltaByMount where info.delta >= minCompactionReclaimThreshold {
            let removals = resolver.recentRemovalPaths(
                volumeMountPoint: mount,
                since: now.addingTimeInterval(-3.0)
            )
            let hasTrashRemoval = removals.contains(where: { LiveDestinationResolver.isTrashPath($0) })

            let candidates = sessions.values.filter { session in
                guard !session.isDismissed, !session.isPaused else { return false }
                guard (writeDeltaThisTick[session.key] ?? 0) > 0 else { return false }
                guard session.cumulativeBytes >= compactionMinWriterBytes else { return false }
                guard let destPath = session.destination?.primaryPath, !destPath.isEmpty else { return false }
                guard Self.mountPoint(for: destPath, availableMounts: availableMounts) == mount else { return false }
                if hasTrashRemoval {
                    let name = (session.origin?.name ?? session.lastSample.name).lowercased()
                    if !name.contains("finder") { return false }
                }
                return true
            }

            guard !candidates.isEmpty else { continue }

            let chosen: ActiveSession?
            if !removals.isEmpty {
                // Require directory overlap between the writer's destination and actual FSEvents removals
                // so a concurrent Chrome download never absorbs an unrelated `rm -rf` on `/`.
                let overlapping = candidates.filter { session in
                    guard let dir = session.destination?.directoryPath,
                          !dir.isEmpty,
                          !LiveDestinationResolver.isTooBroadDirectory(dir) else {
                        return false
                    }
                    let prefix = dir.hasSuffix("/") ? dir : dir + "/"
                    return removals.contains { r in
                        r == dir || r.hasPrefix(prefix) || (r as NSString).deletingLastPathComponent == dir
                    }
                }
                chosen = overlapping.max(by: { (writeDeltaThisTick[$0.key] ?? 0) < (writeDeltaThisTick[$1.key] ?? 0) })
            } else if candidates.count == 1 {
                // In-place compaction (e.g., SQLite VACUUM) produces no FSEvents removals; allow only when unique.
                chosen = candidates[0]
            } else {
                chosen = nil
            }

            if let match = chosen, var updated = sessions[match.key] {
                updated.cumulativeFreedBytes &+= info.delta
                updated.lastWriteAt = now
                let reclaimRate = Double(info.delta) / info.elapsed
                updated.peakBytesPerSecond = max(updated.peakBytesPerSecond, reclaimRate)
                updated.kind = Self.classifyKind(
                    cumulativeWritten: updated.cumulativeBytes,
                    cumulativeFreed: updated.cumulativeFreedBytes,
                    reclaimThreshold: minCompactionReclaimThreshold
                )
                sessions[match.key] = updated
                if updated.kind == .deletion {
                    claimedMountsForCompaction.insert(mount)
                    compactionUpdatedKeys.insert(match.key)
                }
            }
        }

        // Phase 3: Emit .started / .updated for active write & compaction sessions.
        for key in touchedWriteKeys {
            guard var session = sessions[key], !session.isDismissed else { continue }
            let effectiveDelta = writeDeltaThisTick[key] ?? 0
            let gainedCompaction = compactionUpdatedKeys.contains(key)
            let crossedThreshold = session.cumulativeBytes >= settings.thresholdBytes
                || session.cumulativeFreedBytes >= settings.thresholdBytes

            if crossedThreshold {
                let wasTriggered = session.hasTriggeredAlert
                session.hasTriggeredAlert = true
                sessions[key] = session

                let willExpireThisTick = !session.isPaused
                    && now.timeIntervalSince(session.lastWriteAt) >= idleTimeoutSeconds
                if !willExpireThisTick && (!wasTriggered || effectiveDelta > 0 || gainedCompaction || session.smoothedBytesPerSecond > 0) {
                    let alert = makeAlert(from: session, state: session.isPaused ? .paused : .active)
                    events.append(wasTriggered ? .updated(alert) : .started(alert))
                }
            }
        }

        // Phase 4: Process pure bulk deletions using NET free bytes above baselineFreeBytes
        // (prevents temp-file +/- oscillation from ratcheting up to 100 MB with 0 net bytes freed).
        let minDeletionStartDelta: UInt64 = 2_000_000
        for (mount, currentFree) in volumeFreeBytes {
            guard !claimedMountsForCompaction.contains(mount) else { continue }
            let freedInfo = freedDeltaByMount[mount]

            if var existing = deletionSessions[mount] {
                if currentFree <= existing.baselineFreeBytes {
                    // Net free space dropped back to or below baseline (oscillation/reallocation).
                    deletionSessions.removeValue(forKey: mount)
                    finalizeDeletionSession(&existing, at: now, includeQuiet: false, events: &events)
                    continue
                }

                let netFreed = currentFree - existing.baselineFreeBytes
                let grew = netFreed > existing.netFreedBytes
                existing.netFreedBytes = netFreed
                existing.peakNetFreedBytes = max(existing.peakNetFreedBytes, netFreed)

                if let info = freedInfo, info.delta > 0 && grew {
                    existing.lastFreedAt = now
                    let rate = Double(info.delta) / info.elapsed
                    existing.smoothedBytesPerSecond = existing.smoothedBytesPerSecond == 0
                        ? rate
                        : (existing.smoothedBytesPerSecond * 0.4 + rate * 0.6)
                    existing.peakBytesPerSecond = max(existing.peakBytesPerSecond, rate)
                } else {
                    // Decay rate smoothly during idle window before completion.
                    existing.smoothedBytesPerSecond *= 0.35
                    if existing.smoothedBytesPerSecond < 1_000 {
                        existing.smoothedBytesPerSecond = 0
                    }
                }

                if existing.isDismissed {
                    deletionSessions[mount] = existing
                    continue
                }

                // Resolve quiet deletions early once they cross logThresholdBytes so FSEvents paths are still fresh.
                if existing.netFreedBytes >= settings.thresholdBytes {
                    let resolved = resolver.resolveDeletion(
                        volumeMountPoint: mount,
                        since: existing.startedAt,
                        now: now
                    )
                    // Preserve previously resolved folder/origin if trailing APFS reclamation ticks have empty FSEvents.
                    if resolved.destination.fileCount > 0 || existing.destination == nil {
                        existing.origin = resolved.origin
                        existing.destination = resolved.destination
                    }

                    let checkOrigin = existing.origin ?? resolved.origin
                    let checkDest = existing.destination ?? resolved.destination
                    if settings.isMuted(processName: checkOrigin.name, executablePath: checkOrigin.executablePath)
                        || settings.isIgnored(path: checkDest.primaryPath)
                        || settings.isIgnored(path: checkDest.directoryPath)
                    {
                        if existing.hasTriggeredAlert {
                            events.append(.dismissed(existing.id))
                        }
                        deletionSessions.removeValue(forKey: mount)
                        continue
                    }

                    let wasTriggered = existing.hasTriggeredAlert
                    existing.hasTriggeredAlert = true
                    deletionSessions[mount] = existing
                    let willExpireIdle = now.timeIntervalSince(existing.lastFreedAt) >= min(idleTimeoutSeconds, 5.0)
                    if !willExpireIdle && (!wasTriggered || grew || existing.smoothedBytesPerSecond > 0) {
                        let alert = makeDeletionAlert(from: existing, state: .active)
                        events.append(wasTriggered ? .updated(alert) : .started(alert))
                    }
                } else {
                    if settings.logThresholdBytes > 0 && existing.netFreedBytes >= settings.logThresholdBytes && existing.destination == nil {
                        let resolved = resolver.resolveDeletion(
                            volumeMountPoint: mount,
                            since: existing.startedAt,
                            now: now
                        )
                        existing.origin = resolved.origin
                        existing.destination = resolved.destination
                    }
                    deletionSessions[mount] = existing
                }
                continue
            }

            // No existing deletion session for this mount: start one only on a meaningful free-space jump.
            guard let info = freedInfo, info.delta >= minDeletionStartDelta else { continue }
            let rate = Double(info.delta) / info.elapsed
            var del = DeletionSession(
                id: UUID(),
                mountPoint: mount,
                syntheticKey: ProcessKey(pid: -1, startTimeSec: nowEpochSec, startAbsTime: 0),
                startedAt: now,
                baselineFreeBytes: info.prevFree,
                lastFreedAt: now,
                netFreedBytes: info.delta,
                peakNetFreedBytes: info.delta,
                smoothedBytesPerSecond: rate,
                peakBytesPerSecond: rate,
                origin: nil,
                destination: nil,
                hasTriggeredAlert: false,
                isDismissed: false
            )

            if del.netFreedBytes >= settings.thresholdBytes {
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
                    continue
                }

                del.hasTriggeredAlert = true
                deletionSessions[mount] = del
                let alert = makeDeletionAlert(from: del, state: .active)
                events.append(.started(alert))
            } else {
                if settings.logThresholdBytes > 0 && del.netFreedBytes >= settings.logThresholdBytes {
                    let resolved = resolver.resolveDeletion(
                        volumeMountPoint: mount,
                        since: del.startedAt,
                        now: now
                    )
                    del.origin = resolved.origin
                    del.destination = resolved.destination
                }
                deletionSessions[mount] = del
            }
        }

        // Phase 5: Expire idle or exited write sessions.
        for key in Array(sessions.keys) {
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
                } else if session.hasTriggeredAlert && session.isDismissed {
                    session.smoothedBytesPerSecond = 0
                    let completed = makeAlert(from: session, state: .completed)
                    recordHistory(completed)
                    events.append(.logged(completed, alerted: true))
                } else if !session.hasTriggeredAlert && !session.isDismissed && settings.logThresholdBytes > 0 {
                    let magnitude = max(session.cumulativeBytes, session.cumulativeFreedBytes)
                    if magnitude >= settings.logThresholdBytes {
                        if session.destination == nil || session.destination?.primaryPath.isEmpty == true {
                            if !applyResolution(to: &session, sample: session.lastSample, now: now) {
                                continue
                            }
                        }
                        guard !isWriteSessionExcluded(session, under: settings) else { continue }
                        session.smoothedBytesPerSecond = 0
                        events.append(.logged(makeAlert(from: session, state: .completed), alerted: false))
                    }
                }
            }
        }

        // Phase 6: Expire idle deletion sessions.
        let deletionIdleTimeout = min(idleTimeoutSeconds, 5.0)
        for mount in Array(deletionSessions.keys) {
            guard var del = deletionSessions[mount] else { continue }
            if now.timeIntervalSince(del.lastFreedAt) >= deletionIdleTimeout {
                deletionSessions.removeValue(forKey: mount)
                finalizeDeletionSession(&del, at: now, includeQuiet: true, events: &events)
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

    private static func classifyKind(
        cumulativeWritten: UInt64,
        cumulativeFreed: UInt64,
        reclaimThreshold: UInt64
    ) -> DiskActivityKind {
        guard cumulativeFreed >= reclaimThreshold else { return .write }
        // Require reclaimed space to remain meaningful relative to bytes written so a 5 GB download
        // doesn't stay stuck as .deletion if it happened to reclaim 50 MB early on.
        return cumulativeFreed >= (cumulativeWritten / 2) ? .deletion : .write
    }

    private static func mountPoint(for path: String?, availableMounts: [String]) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let normalized = ByteFormatting.normalizeDataVolumePath(path)

        // Longest-prefix match against active mount points (handles external volumes cleanly).
        let sortedMounts = availableMounts.sorted { $0.count > $1.count }
        for mount in sortedMounts {
            if mount == "/" { continue }
            if normalized == mount || normalized.hasPrefix(mount + "/") {
                return mount
            }
        }
        return availableMounts.contains("/") ? "/" : nil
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

    private func isWriteSessionExcluded(_ session: ActiveSession, under checkSettings: MizanuSettings) -> Bool {
        let destPath = session.destination?.primaryPath ?? ""
        let destDir = session.destination?.directoryPath ?? ""
        let originName = session.origin?.name ?? session.lastSample.name
        let originExec = session.origin?.executablePath ?? session.lastSample.executablePath
        return checkSettings.isMuted(processName: originName, executablePath: originExec)
            || checkSettings.isMuted(processName: session.lastSample.name, executablePath: session.lastSample.executablePath)
            || checkSettings.isIgnored(path: destPath)
            || checkSettings.isIgnored(path: destDir)
    }

    private func isDeletionSessionExcluded(_ del: DeletionSession, under checkSettings: MizanuSettings) -> Bool {
        let destPath = del.destination?.primaryPath ?? ""
        let destDir = del.destination?.directoryPath ?? ""
        let originName = del.origin?.name ?? ""
        let originExec = del.origin?.executablePath ?? ""
        return checkSettings.isMuted(processName: originName, executablePath: originExec)
            || checkSettings.isIgnored(path: destPath)
            || checkSettings.isIgnored(path: destDir)
    }

    private func finalizeDeletionSession(
        _ del: inout DeletionSession,
        at now: Date,
        includeQuiet: Bool,
        events: inout [WriteAlertEvent]
    ) {
        if del.hasTriggeredAlert && !del.isDismissed {
            del.smoothedBytesPerSecond = 0
            let completed = makeDeletionAlert(from: del, state: .completed)
            recordHistory(completed)
            events.append(.completed(completed))
        } else if del.hasTriggeredAlert && del.isDismissed {
            del.smoothedBytesPerSecond = 0
            let completed = makeDeletionAlert(from: del, state: .completed)
            recordHistory(completed)
            events.append(.logged(completed, alerted: true))
        } else if includeQuiet && !del.hasTriggeredAlert && !del.isDismissed && settings.logThresholdBytes > 0
            && del.netFreedBytes >= settings.logThresholdBytes
        {
            if del.destination == nil {
                let resolved = resolver.resolveDeletion(
                    volumeMountPoint: del.mountPoint,
                    since: del.startedAt,
                    now: now
                )
                del.origin = resolved.origin
                del.destination = resolved.destination
            }
            guard !isDeletionSessionExcluded(del, under: settings) else { return }
            del.smoothedBytesPerSecond = 0
            events.append(.logged(makeDeletionAlert(from: del, state: .completed), alerted: false))
        }
    }

    private func finalizeWriteSessionForShutdown(
        _ session: inout ActiveSession,
        at now: Date,
        events: inout [WriteAlertEvent]
    ) {
        if session.hasTriggeredAlert {
            session.smoothedBytesPerSecond = 0
            let completed = makeAlert(from: session, state: .completed)
            recordHistory(completed)
            events.append(.logged(completed, alerted: true))
        } else if !session.isDismissed && settings.logThresholdBytes > 0 {
            let magnitude = max(session.cumulativeBytes, session.cumulativeFreedBytes)
            if magnitude >= settings.logThresholdBytes {
                if session.destination == nil || session.destination?.primaryPath.isEmpty == true {
                    if !applyResolution(to: &session, sample: session.lastSample, now: now) {
                        return
                    }
                }
                guard !isWriteSessionExcluded(session, under: settings) else { return }
                session.smoothedBytesPerSecond = 0
                events.append(.logged(makeAlert(from: session, state: .completed), alerted: false))
            }
        }
    }

    private func finalizeDeletionSessionForShutdown(
        _ del: inout DeletionSession,
        at now: Date,
        events: inout [WriteAlertEvent]
    ) {
        if del.hasTriggeredAlert {
            del.smoothedBytesPerSecond = 0
            let completed = makeDeletionAlert(from: del, state: .completed)
            recordHistory(completed)
            events.append(.logged(completed, alerted: true))
        } else if !del.isDismissed && settings.logThresholdBytes > 0 && del.netFreedBytes >= settings.logThresholdBytes {
            if del.destination == nil {
                let resolved = resolver.resolveDeletion(
                    volumeMountPoint: del.mountPoint,
                    since: del.startedAt,
                    now: now
                )
                del.origin = resolved.origin
                del.destination = resolved.destination
            }
            guard !isDeletionSessionExcluded(del, under: settings) else { return }
            del.smoothedBytesPerSecond = 0
            events.append(.logged(makeDeletionAlert(from: del, state: .completed), alerted: false))
        }
    }

    private func makeAlert(from session: ActiveSession, state: WriteAlert.State) -> WriteAlert {
        let origin = session.origin ?? ProcessOrigin(
            key: session.key,
            name: session.lastSample.name,
            executablePath: session.lastSample.executablePath
        )
        var destination = session.destination ?? .unknown
        if state == .completed && (destination.displayPath == "Resolving path…" || destination.displayPath.isEmpty) {
            destination = WriteDestination(
                primaryPath: destination.primaryPath,
                directoryPath: destination.directoryPath,
                displayPath: "Unknown path",
                volumeName: destination.volumeName,
                fileCount: destination.fileCount
            )
        }
        return WriteAlert(
            id: session.id,
            sessionKey: session.key,
            kind: session.kind,
            origin: origin,
            destination: destination,
            bytesWritten: session.cumulativeBytes,
            bytesFreed: session.cumulativeFreedBytes,
            bytesPerSecond: state == .completed ? 0 : session.smoothedBytesPerSecond,
            peakBytesPerSecond: session.peakBytesPerSecond,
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
        let reportedFreed = (state == .completed && del.hasTriggeredAlert)
            ? max(del.netFreedBytes, del.peakNetFreedBytes)
            : del.netFreedBytes
        return WriteAlert(
            id: del.id,
            sessionKey: del.syntheticKey,
            kind: .deletion,
            origin: origin,
            destination: destination,
            bytesWritten: 0,
            bytesFreed: reportedFreed,
            bytesPerSecond: state == .completed ? 0 : del.smoothedBytesPerSecond,
            peakBytesPerSecond: del.peakBytesPerSecond,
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
