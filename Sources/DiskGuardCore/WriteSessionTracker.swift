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

    private let resolver: DestinationResolving
    private let isProcessAlive: @Sendable (Int32) -> Bool
    private let idleTimeoutSeconds: TimeInterval
    private let maxHistoryCount: Int
    private let maxObservedPathsPerSession = 64
    private let trackerStartEpochSec: UInt64

    private var hasCompletedBaseline = false
    private var baselines: [ProcessKey: CounterBaseline] = [:]
    private var sessions: [ProcessKey: ActiveSession] = [:]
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
        sessions.values
            .filter { $0.hasTriggeredAlert && !$0.isDismissed }
            .map { makeAlert(from: $0, state: $0.isPaused ? .paused : .active) }
            .sorted { $0.startedAt > $1.startedAt }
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

        // If monitoring was disabled, cleanly dismiss active sessions so stale bytes don't linger.
        if wasEnabled && !newSettings.monitoringEnabled {
            for (key, session) in sessions {
                if session.hasTriggeredAlert && !session.isDismissed {
                    events.append(.dismissed(session.id))
                }
                sessions.removeValue(forKey: key)
            }
            return events
        }

        // Dismiss any active alerts that now match muted process or ignored path rules.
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
        return events
    }

    public func markProcessPaused(_ key: ProcessKey, paused: Bool, at now: Date = Date()) -> WriteAlertEvent? {
        guard var session = sessions[key], session.hasTriggeredAlert else { return nil }
        session.isPaused = paused
        if paused {
            session.smoothedBytesPerSecond = 0
        } else {
            // Refresh lastWriteAt on resume so a process paused longer than idleTimeoutSeconds
            // doesn't immediately expire on the next polling tick.
            session.lastWriteAt = now
        }
        sessions[key] = session
        guard !session.isDismissed else { return nil }
        return .updated(makeAlert(from: session, state: paused ? .paused : .active))
    }

    /// Marks an active alert as dismissed without deleting the session, so an ongoing 5 GB write
    /// won't re-trigger duplicate alerts every 100 MB.
    public func dismissActiveAlert(id: UUID) -> ProcessKey? {
        guard let key = sessions.first(where: { $0.value.id == id })?.key,
              var session = sessions[key] else {
            return nil
        }
        let wasPausedKey = session.isPaused ? key : nil
        session.isDismissed = true
        session.isPaused = false
        if session.hasTriggeredAlert {
            recordHistory(makeAlert(from: session, state: .completed))
        }
        sessions[key] = session
        return wasPausedKey
    }

    public func clearHistory() {
        history.removeAll()
    }

    /// Processes a single polling tick of process write counters and returns alert lifecycle events.
    public func ingest(samples: [ProcessWriteSample], at now: Date) -> [WriteAlertEvent] {
        guard settings.monitoringEnabled else {
            for sample in samples {
                baselines[sample.key] = CounterBaseline(
                    logicalWrites: sample.logicalWrites,
                    physicalWrites: sample.physicalWrites,
                    lastSeenAt: now
                )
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
                // Only count initial lifetime counter from 0 for genuinely newly spawned processes
                // (started after DiskGuard launched AND within 5s of now). This catches fast <1s bursts
                // without risking lifetime-counter false positives on hours-old processes.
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

            // Skip muted processes early before doing any session or FD resolution work.
            if settings.isMuted(processName: sample.name, executablePath: sample.executablePath) {
                continue
            }

            // If a session already exists for this process, ALWAYS update it (even on small/zero-delta ticks)
            // so slow writes (<256 KB/s) accumulate and throughput decays smoothly when writes pause.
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
                    let instantRate = Double(effectiveDelta) / elapsedSeconds
                    existing.smoothedBytesPerSecond = existing.smoothedBytesPerSecond == 0
                        ? instantRate
                        : (existing.smoothedBytesPerSecond * 0.4 + instantRate * 0.6)
                } else {
                    // Decay rate smoothly during brief pauses so HUD doesn't stay frozen at 80 MB/s.
                    existing.smoothedBytesPerSecond *= 0.35
                    if existing.smoothedBytesPerSecond < 1_000 {
                        existing.smoothedBytesPerSecond = 0
                    }
                }

                // If dismissed, just keep tracking idle/exit without resolving FDs or emitting alerts.
                if existing.isDismissed {
                    sessions[sample.key] = existing
                    continue
                }

                // Resolve destination/origin once early lock-on or threshold is reached (and bytes grew).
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

                if existing.cumulativeBytes >= settings.thresholdBytes {
                    let wasTriggered = existing.hasTriggeredAlert
                    existing.hasTriggeredAlert = true
                    sessions[sample.key] = existing
                    let willExpireThisTick = !existing.isPaused
                        && now.timeIntervalSince(existing.lastWriteAt) >= idleTimeoutSeconds
                    if !willExpireThisTick && (!wasTriggered || effectiveDelta > 0 || existing.smoothedBytesPerSecond > 0) {
                        let alert = makeAlert(from: existing, state: existing.isPaused ? .paused : .active)
                        events.append(wasTriggered ? .updated(alert) : .started(alert))
                    }
                } else {
                    sessions[sample.key] = existing
                }
                continue
            }

            // No existing session yet: require at least 64 KB to start tracking a session
            // (captures slow sustained downloads like 200 KB/s while ignoring tiny metadata writes).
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

            if session.cumulativeBytes >= settings.thresholdBytes {
                session.hasTriggeredAlert = true
                sessions[sample.key] = session
                let alert = makeAlert(from: session, state: .active)
                events.append(.started(alert))
            } else {
                sessions[sample.key] = session
            }
        }

        // Expire idle or exited sessions.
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

        // Prune dead PIDs from baseline cache to keep memory bounded without ever pruning live processes.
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

    /// Returns `false` if the resolved process or destination matches mute/ignore rules and should be dropped.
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

        // Only latch FD-confirmed paths into observedWritePaths (capped at maxObservedPathsPerSession)
        // so speculative FSEvents never permanently poison the session.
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
            origin: origin,
            destination: destination,
            bytesWritten: session.cumulativeBytes,
            bytesPerSecond: state == .completed ? 0 : session.smoothedBytesPerSecond,
            startedAt: session.startedAt,
            lastUpdatedAt: session.lastWriteAt,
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
