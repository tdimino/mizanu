import AppKit
import DiskGuardCore
import Foundation
import Observation
import UserNotifications

/// Runs all Darwin/libproc/FSEvents polling and write-session tracking strictly off the main thread.
private final class BackgroundWriteEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.diskguard.engine", qos: .utility)
    private let inspector: LibProcInspector
    private let volumeMonitor: VolumeSpaceMonitor
    private let fsEventsTracker: FSEventsTracker
    private let tracker: WriteSessionTracker

    private var timer: DispatchSourceTimer?
    private var volumeTimer: DispatchSourceTimer?
    private var pausedKeys = Set<ProcessKey>()

    struct TickOutput: Sendable {
        let events: [WriteAlertEvent]
        let activeAlerts: [WriteAlert]
        let recentHistory: [WriteAlert]
    }

    init(
        initialSettings: DiskGuardSettings,
        inspector: LibProcInspector,
        volumeMonitor: VolumeSpaceMonitor
    ) {
        self.inspector = inspector
        self.volumeMonitor = volumeMonitor
        self.fsEventsTracker = FSEventsTracker()
        let resolver = LiveDestinationResolver(
            inspector: inspector,
            volumeMonitor: volumeMonitor,
            fsEvents: fsEventsTracker
        )
        self.tracker = WriteSessionTracker(
            settings: initialSettings,
            resolver: resolver,
            isProcessAlive: { [inspector] pid in inspector.isProcessAlive(pid: pid) },
            idleTimeoutSeconds: 8.0,
            maxHistoryCount: 30
        )
    }

    func start(
        onTick: @escaping @Sendable (TickOutput) -> Void,
        onVolumes: @escaping @Sendable ([VolumeInfo]) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.tracker.settings.monitoringEnabled {
                self.fsEventsTracker.start()
            }

            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now(), repeating: .seconds(1), leeway: .milliseconds(200))
            t.setEventHandler { [weak self] in
                guard let self else { return }
                self.runTick(onTick: onTick)
            }
            t.resume()
            self.timer = t

            let vt = DispatchSource.makeTimerSource(queue: self.queue)
            vt.schedule(deadline: .now(), repeating: .seconds(5), leeway: .seconds(1))
            vt.setEventHandler { [weak self] in
                guard let self else { return }
                onVolumes(self.volumeMonitor.snapshotVolumes())
            }
            vt.resume()
            self.volumeTimer = vt
        }
    }

    func refreshVolumes(completion: @escaping @Sendable ([VolumeInfo]) -> Void) {
        queue.async { [volumeMonitor] in
            completion(volumeMonitor.snapshotVolumes())
        }
    }

    func stopAndResumeAllPausedSync() {
        queue.sync {
            timer?.cancel()
            timer = nil
            volumeTimer?.cancel()
            volumeTimer = nil
            fsEventsTracker.stop()
            for key in pausedKeys {
                _ = inspector.resumeProcess(key: key)
            }
            pausedKeys.removeAll()
        }
    }

    func updateSettings(_ newSettings: DiskGuardSettings, completion: @escaping @Sendable (TickOutput) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            if newSettings.monitoringEnabled {
                self.fsEventsTracker.start()
            } else {
                self.fsEventsTracker.stop()
            }

            let prevPaused = Set(self.tracker.pausedKeys)
            let events = self.tracker.updateSettings(newSettings)
            let remainingPaused = Set(self.tracker.pausedKeys)

            // Resume any paused process whose session was dropped by mute/ignore/disable rules.
            for key in prevPaused.subtracting(remainingPaused) {
                _ = self.inspector.resumeProcess(key: key)
                self.pausedKeys.remove(key)
            }

            completion(TickOutput(
                events: events,
                activeAlerts: self.tracker.activeAlerts,
                recentHistory: self.tracker.recentHistory
            ))
        }
    }

    func togglePause(
        key: ProcessKey,
        currentlyPaused: Bool,
        completion: @escaping @Sendable (ProcessControlResult, TickOutput?) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            let now = Date()
            if currentlyPaused {
                let result = self.inspector.resumeProcess(key: key)
                if result == .success {
                    self.pausedKeys.remove(key)
                    let event = self.tracker.markProcessPaused(key, paused: false, at: now)
                    let output = TickOutput(
                        events: event.map { [$0] } ?? [],
                        activeAlerts: self.tracker.activeAlerts,
                        recentHistory: self.tracker.recentHistory
                    )
                    completion(result, output)
                } else {
                    completion(result, nil)
                }
            } else {
                let result = self.inspector.pauseProcess(key: key)
                if result == .success {
                    self.pausedKeys.insert(key)
                    let event = self.tracker.markProcessPaused(key, paused: true, at: now)
                    let output = TickOutput(
                        events: event.map { [$0] } ?? [],
                        activeAlerts: self.tracker.activeAlerts,
                        recentHistory: self.tracker.recentHistory
                    )
                    completion(result, output)
                } else {
                    completion(result, nil)
                }
            }
        }
    }

    func dismissAlert(id: UUID, completion: @escaping @Sendable (TickOutput) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            if let pausedKey = self.tracker.dismissActiveAlert(id: id) {
                _ = self.inspector.resumeProcess(key: pausedKey)
                self.pausedKeys.remove(pausedKey)
            }
            completion(TickOutput(
                events: [],
                activeAlerts: self.tracker.activeAlerts,
                recentHistory: self.tracker.recentHistory
            ))
        }
    }

    func clearHistory(completion: @escaping @Sendable () -> Void) {
        queue.async { [weak self] in
            self?.tracker.clearHistory()
            completion()
        }
    }

    private func runTick(onTick: @escaping @Sendable (TickOutput) -> Void) {
        let now = Date()
        var reconciledEvents: [WriteAlertEvent] = []

        // Reconcile externally resumed or exited paused processes so they don't stay stuck in .paused.
        for key in Array(pausedKeys) {
            if !inspector.isProcessPaused(key: key) {
                pausedKeys.remove(key)
                if let event = tracker.markProcessPaused(key, paused: false, at: now) {
                    reconciledEvents.append(event)
                }
            }
        }

        let samples = inspector.sampleAllProcesses()
        let freeByMount = volumeMonitor.quickFreeBytesByMountPoint()
        let ingestEvents = tracker.ingest(samples: samples, volumeFreeBytes: freeByMount, at: now)
        let allEvents = reconciledEvents + ingestEvents

        if !allEvents.isEmpty {
            onTick(TickOutput(
                events: allEvents,
                activeAlerts: tracker.activeAlerts,
                recentHistory: tracker.recentHistory
            ))
        }
    }
}

@MainActor
@Observable
final class DiskGuardViewModel: NSObject {
    private(set) var volumes: [VolumeInfo] = []
    private(set) var activeAlerts: [WriteAlert] = []
    private(set) var visibleHUDAlerts: [WriteAlert] = []
    private(set) var recentHistory: [WriteAlert] = []
    private(set) var notificationsDenied: Bool = false
    private(set) var lastEjectError: String?

    private var alertActionErrors: [UUID: String] = [:]
    private var simulatedActiveAlerts: [WriteAlert] = []

    var settings: DiskGuardSettings {
        didSet {
            preferencesStore.save(settings)
            applySettingsToEngine()
            onStatusBarRefresh?()
        }
    }

    var onStatusBarRefresh: (() -> Void)?
    var onHUDAlertsChanged: (([WriteAlert]) -> Void)?

    private let preferencesStore = PreferencesStore()
    private let volumeMonitor = VolumeSpaceMonitor()
    private let inspector = LibProcInspector()
    private let engine: BackgroundWriteEngine

    private var dismissTasks: [UUID: Task<Void, Never>] = [:]
    private var hoveredAlertIDs: Set<UUID> = []
    private var iconCache: [String: NSImage] = [:]
    private var mountObservers: [NSObjectProtocol] = []

    override init() {
        let loaded = preferencesStore.load()
        self.settings = loaded
        self.engine = BackgroundWriteEngine(
            initialSettings: loaded,
            inspector: inspector,
            volumeMonitor: volumeMonitor
        )
        super.init()
    }

    var primaryVolume: VolumeInfo? {
        volumes.first(where: { $0.mountPoint == "/" }) ?? volumes.first
    }

    var activeWriteCount: Int {
        activeAlerts.filter { $0.kind == .write }.count
    }

    var activeDeletionCount: Int {
        activeAlerts.filter { $0.kind == .deletion }.count
    }

    var launchAtLoginState: LaunchAtLoginState {
        preferencesStore.launchAtLoginState
    }

    func setLaunchAtLogin(_ enabled: Bool) -> String? {
        do {
            try preferencesStore.setLaunchAtLogin(enabled)
            return nil
        } catch {
            return "Install DiskGuard.app in /Applications to enable Launch at Login (\(error.localizedDescription))."
        }
    }

    func openLoginItemsSettings() {
        preferencesStore.openLoginItemsSettings()
    }

    func actionError(for alertID: UUID) -> String? {
        alertActionErrors[alertID]
    }

    func start() {
        configureNotificationDelegate()
        setupMountObservers()

        if settings.popupMode == .macOSNotification || settings.popupMode == .both {
            requestNotificationPermissionIfNeeded()
        }
        refreshNotificationAuthorizationStatus()

        engine.start(
            onTick: { [weak self] output in
                Task { @MainActor [weak self] in
                    self?.applyEngineOutput(output)
                }
            },
            onVolumes: { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.volumes = snapshot
                    self.onStatusBarRefresh?()
                }
            }
        )
    }

    func stop() {
        for task in dismissTasks.values {
            task.cancel()
        }
        dismissTasks.removeAll()
        hoveredAlertIDs.removeAll()

        // Synchronously resume any SIGSTOPped processes before exit so nothing is left frozen.
        engine.stopAndResumeAllPausedSync()

        let wsCenter = NSWorkspace.shared.notificationCenter
        for observer in mountObservers {
            wsCenter.removeObserver(observer)
        }
        mountObservers.removeAll()
    }

    func refreshVolumesAsync() {
        engine.refreshVolumes { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.volumes = snapshot
                self.onStatusBarRefresh?()
            }
        }
    }

    func toggleMonitoring() {
        settings.monitoringEnabled.toggle()
    }

    func revealInFinder(path: String) {
        guard !path.isEmpty else { return }
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            let parent = url.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: parent.path) {
                NSWorkspace.shared.open(parent)
            }
        }
    }

    func ejectVolume(_ volume: VolumeInfo) {
        guard !volume.isInternal, volume.mountPoint != "/" else { return }
        lastEjectError = nil
        let mountPoint = volume.mountPoint
        let name = volume.name
        Task.detached(priority: .utility) { [weak self] in
            let url = URL(fileURLWithPath: mountPoint)
            do {
                try NSWorkspace.shared.unmountAndEjectDevice(at: url)
                try? await Task.sleep(for: .milliseconds(500))
                await self?.refreshVolumesAsync()
            } catch {
                let message = "Could not eject \(name): \(error.localizedDescription)"
                await MainActor.run { [weak self] in
                    self?.lastEjectError = message
                }
            }
        }
    }

    func togglePauseProcess(for alert: WriteAlert) {
        guard alert.sessionKey.pid > 1 else { return }
        alertActionErrors.removeValue(forKey: alert.id)
        let currentlyPaused = (alert.state == .paused)

        engine.togglePause(key: alert.sessionKey, currentlyPaused: currentlyPaused) { [weak self] result, output in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let output {
                    self.applyEngineOutput(output)
                }
                switch result {
                case .success:
                    self.alertActionErrors.removeValue(forKey: alert.id)
                case .protectedProcess(let procName):
                    self.alertActionErrors[alert.id] = "Cannot pause protected system process (\(procName))."
                case .permissionDenied:
                    self.alertActionErrors[alert.id] = "Permission denied pausing PID \(alert.sessionKey.pid)."
                case .processMismatchOrExited:
                    self.alertActionErrors[alert.id] = "Process already exited."
                case .failed(let code):
                    self.alertActionErrors[alert.id] = "Failed to signal process (errno \(code))."
                }
            }
        }
    }

    func muteProcess(_ origin: ProcessOrigin) {
        guard origin.key.pid > 0 else { return }
        let name = origin.name
        guard !name.isEmpty else { return }
        if !settings.mutedProcessNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            settings.mutedProcessNames.append(name)
        }
        let idsToRemove = visibleHUDAlerts
            .filter { $0.origin.name.caseInsensitiveCompare(name) == .orderedSame }
            .map(\.id)
        for id in idsToRemove {
            removeHUDAlert(id: id)
        }
        onHUDAlertsChanged?(visibleHUDAlerts)
    }

    func ignoreFolder(_ destination: WriteDestination) {
        let folder = destination.directoryPath.isEmpty ? destination.primaryPath : destination.directoryPath
        guard !folder.isEmpty else { return }
        let display = ByteFormatting.abbreviateHomePath(folder)
        if !settings.ignoredPathPrefixes.contains(display) {
            settings.ignoredPathPrefixes.append(display)
        }
        let idsToRemove = visibleHUDAlerts
            .filter { settings.isIgnored(path: $0.destination.primaryPath) || settings.isIgnored(path: $0.destination.directoryPath) }
            .map(\.id)
        for id in idsToRemove {
            removeHUDAlert(id: id)
        }
        onHUDAlertsChanged?(visibleHUDAlerts)
    }

    func dismissHUDAlert(id: UUID) {
        removeHUDAlert(id: id)
        simulatedActiveAlerts.removeAll { $0.id == id }
        alertActionErrors.removeValue(forKey: id)
        onHUDAlertsChanged?(visibleHUDAlerts)

        engine.dismissAlert(id: id) { [weak self] output in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeAlerts = output.activeAlerts + self.simulatedActiveAlerts
                self.recentHistory = output.recentHistory
                self.onStatusBarRefresh?()
            }
        }
    }

    func setHovering(alertID: UUID, isHovering: Bool) {
        if isHovering {
            hoveredAlertIDs.insert(alertID)
            cancelAutoDismiss(for: alertID)
        } else {
            hoveredAlertIDs.remove(alertID)
            if let alert = visibleHUDAlerts.first(where: { $0.id == alertID }), alert.state == .completed {
                scheduleAutoDismiss(for: alertID)
            }
        }
    }

    func clearHistory() {
        engine.clearHistory { [weak self] in
            Task { @MainActor [weak self] in
                self?.recentHistory = []
            }
        }
    }

    /// Fires a simulated large-write preview respecting the user's chosen PopupPresentationMode.
    func triggerSimulatedAlert() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let sampleDest = "\(home)/Downloads/llama-3.3-70b-q4_k_m.gguf"
        let simID = UUID()
        let key = ProcessKey(pid: 0, startTimeSec: UInt64(Date().timeIntervalSince1970), startAbsTime: 0)
        let origin = ProcessOrigin(
            key: key,
            name: "curl (Preview)",
            executablePath: "/usr/bin/curl",
            parentChain: ["Ghostty", "zsh"],
            sourceURL: "https://huggingface.co/models/llama-3.3-70b-q4_k_m.gguf"
        )
        let dest = WriteDestination(
            primaryPath: sampleDest,
            directoryPath: "\(home)/Downloads",
            displayPath: "~/Downloads/llama-3.3-70b-q4_k_m.gguf",
            volumeName: primaryVolume?.name ?? "Macintosh HD",
            fileCount: 1
        )
        let baseBytes = max(settings.thresholdBytes + 24_800_000, 124_800_000)
        var alert = WriteAlert(
            id: simID,
            sessionKey: key,
            origin: origin,
            destination: dest,
            bytesWritten: baseBytes,
            bytesPerSecond: 68_400_000,
            startedAt: Date(),
            lastUpdatedAt: Date(),
            state: .active
        )

        let showHUD = (settings.popupMode == .floatingHUD || settings.popupMode == .both)
        let showNotif = (settings.popupMode == .macOSNotification || settings.popupMode == .both)

        if showHUD {
            upsertHUDAlert(alert)
            onHUDAlertsChanged?(visibleHUDAlerts)
        }
        if showNotif {
            postNativeNotification(for: alert)
        }

        guard showHUD else { return }

        // Animate a 3-second simulated write progression then settle to completed.
        Task { @MainActor [weak self] in
            for step in 1...3 {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.visibleHUDAlerts.contains(where: { $0.id == simID }) else { return }
                alert.bytesWritten += 64_200_000
                alert.lastUpdatedAt = Date()
                if step == 3 {
                    alert.state = .completed
                    alert.bytesPerSecond = 0
                    self.upsertHUDAlert(alert)
                    self.onHUDAlertsChanged?(self.visibleHUDAlerts)
                    self.scheduleAutoDismiss(for: simID)
                } else {
                    self.upsertHUDAlert(alert)
                    self.onHUDAlertsChanged?(self.visibleHUDAlerts)
                }
            }
        }
    }

    /// Fires a simulated large-deletion / space-freed preview respecting PopupPresentationMode.
    func triggerSimulatedDeletionAlert() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let sampleDir = "\(home)/.codex/packages/app-server-daemon/releases"
        let simID = UUID()
        let key = ProcessKey(pid: 0, startTimeSec: UInt64(Date().timeIntervalSince1970), startAbsTime: 0)
        let origin = ProcessOrigin(
            key: key,
            name: "Finder / Trash (Preview)",
            executablePath: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder",
            bundlePath: "/System/Library/CoreServices/Finder.app"
        )
        let dest = WriteDestination(
            primaryPath: sampleDir,
            directoryPath: sampleDir,
            displayPath: "~/.codex/packages/app-server-daemon/releases (18 items)",
            volumeName: primaryVolume?.name ?? "Macintosh HD",
            fileCount: 18
        )
        let baseFreed = max(settings.thresholdBytes + 112_000_000, 212_000_000)
        var alert = WriteAlert(
            id: simID,
            sessionKey: key,
            kind: .deletion,
            origin: origin,
            destination: dest,
            bytesWritten: 0,
            bytesFreed: baseFreed,
            bytesPerSecond: 185_000_000,
            startedAt: Date(),
            lastUpdatedAt: Date(),
            state: .active
        )

        let showHUD = (settings.popupMode == .floatingHUD || settings.popupMode == .both)
        let showNotif = (settings.popupMode == .macOSNotification || settings.popupMode == .both)

        if showHUD {
            upsertHUDAlert(alert)
            onHUDAlertsChanged?(visibleHUDAlerts)
        }
        if showNotif {
            postNativeNotification(for: alert)
        }

        guard showHUD else { return }

        Task { @MainActor [weak self] in
            for step in 1...2 {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.visibleHUDAlerts.contains(where: { $0.id == simID }) else { return }
                alert.bytesFreed += 199_000_000
                alert.lastUpdatedAt = Date()
                if step == 2 {
                    alert.state = .completed
                    alert.bytesPerSecond = 0
                    self.upsertHUDAlert(alert)
                    self.onHUDAlertsChanged?(self.visibleHUDAlerts)
                    self.scheduleAutoDismiss(for: simID)
                } else {
                    self.upsertHUDAlert(alert)
                    self.onHUDAlertsChanged?(self.visibleHUDAlerts)
                }
            }
        }
    }

    func icon(for origin: ProcessOrigin) -> NSImage {
        if origin.key.pid < 0 && origin.bundlePath == nil {
            let cfg = NSImage.SymbolConfiguration(pointSize: 22, weight: .medium)
                .applying(.init(paletteColors: [.systemTeal]))
            return NSImage(systemSymbolName: "trash.circle.fill", accessibilityDescription: origin.name)?
                .withSymbolConfiguration(cfg) ?? NSImage()
        }
        let cacheKey = origin.bundlePath ?? origin.executablePath
        if !cacheKey.isEmpty, let cached = iconCache[cacheKey] {
            return cached
        }

        let resolved: NSImage
        if let bundlePath = origin.bundlePath, FileManager.default.fileExists(atPath: bundlePath) {
            resolved = NSWorkspace.shared.icon(forFile: bundlePath)
        } else if origin.key.pid > 0,
                  let running = NSRunningApplication(processIdentifier: origin.key.pid),
                  let icon = running.icon
        {
            resolved = icon
        } else if !origin.executablePath.isEmpty, FileManager.default.fileExists(atPath: origin.executablePath) {
            resolved = NSWorkspace.shared.icon(forFile: origin.executablePath)
        } else {
            resolved = NSImage(systemSymbolName: "terminal.fill", accessibilityDescription: origin.name) ?? NSImage()
        }

        if !cacheKey.isEmpty {
            if iconCache.count > 128 {
                iconCache.removeAll(keepingCapacity: true)
            }
            iconCache[cacheKey] = resolved
        }
        return resolved
    }

    func refreshNotificationAuthorizationStatus() {
        guard canUseUserNotifications else { return }
        Task { [weak self] in
            let notifSettings = await UNUserNotificationCenter.current().notificationSettings()
            self?.notificationsDenied = (notifSettings.authorizationStatus == .denied)
        }
    }

    // MARK: - Private

    private func applySettingsToEngine() {
        let currentSettings = settings
        if currentSettings.popupMode == .macOSNotification || currentSettings.popupMode == .both {
            requestNotificationPermissionIfNeeded()
        }
        engine.updateSettings(currentSettings) { [weak self] output in
            Task { @MainActor [weak self] in
                self?.applyEngineOutput(output)
            }
        }
    }

    private func applyEngineOutput(_ output: BackgroundWriteEngine.TickOutput) {
        var hudChanged = false
        var shouldRefreshVolumes = false

        for event in output.events {
            switch event {
            case .started(let alert):
                if settings.popupMode == .floatingHUD || settings.popupMode == .both {
                    upsertHUDAlert(alert)
                    hudChanged = true
                }
                if settings.popupMode == .macOSNotification || settings.popupMode == .both {
                    postNativeNotification(for: alert)
                }
                shouldRefreshVolumes = true
            case .updated(let alert):
                if settings.popupMode == .floatingHUD || settings.popupMode == .both {
                    upsertHUDAlert(alert)
                    hudChanged = true
                }
            case .completed(let alert):
                if visibleHUDAlerts.contains(where: { $0.id == alert.id }) {
                    upsertHUDAlert(alert)
                    scheduleAutoDismiss(for: alert.id)
                    hudChanged = true
                }
                alertActionErrors.removeValue(forKey: alert.id)
                shouldRefreshVolumes = true
            case .dismissed(let id):
                if visibleHUDAlerts.contains(where: { $0.id == id }) {
                    removeHUDAlert(id: id)
                    hudChanged = true
                }
                alertActionErrors.removeValue(forKey: id)
            }
        }

        activeAlerts = output.activeAlerts + simulatedActiveAlerts
        recentHistory = output.recentHistory

        if hudChanged {
            onHUDAlertsChanged?(visibleHUDAlerts)
        }
        if shouldRefreshVolumes {
            refreshVolumesAsync()
        }
        onStatusBarRefresh?()
    }

    private func upsertHUDAlert(_ alert: WriteAlert) {
        if let idx = visibleHUDAlerts.firstIndex(where: { $0.id == alert.id }) {
            visibleHUDAlerts[idx] = alert
        } else {
            visibleHUDAlerts.insert(alert, at: 0)
            if visibleHUDAlerts.count > 3 {
                let removed = visibleHUDAlerts.removeLast()
                cancelAutoDismiss(for: removed.id)
                hoveredAlertIDs.remove(removed.id)
                alertActionErrors.removeValue(forKey: removed.id)
            }
        }
    }

    private func removeHUDAlert(id: UUID) {
        cancelAutoDismiss(for: id)
        hoveredAlertIDs.remove(id)
        visibleHUDAlerts.removeAll { $0.id == id }
    }

    private func scheduleAutoDismiss(for id: UUID) {
        guard settings.autoDismissSeconds > 0 else { return }
        guard !hoveredAlertIDs.contains(id) else { return }
        cancelAutoDismiss(for: id)

        let delay = settings.autoDismissSeconds
        dismissTasks[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.hoveredAlertIDs.contains(id) else { return }
            self.removeHUDAlert(id: id)
            self.onHUDAlertsChanged?(self.visibleHUDAlerts)
        }
    }

    private func cancelAutoDismiss(for id: UUID) {
        dismissTasks[id]?.cancel()
        dismissTasks.removeValue(forKey: id)
    }

    private func setupMountObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification
        ]
        for name in names {
            let obs = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshVolumesAsync()
                }
            }
            mountObservers.append(obs)
        }
    }

    private var canUseUserNotifications: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundlePath.hasSuffix(".app")
    }

    private func configureNotificationDelegate() {
        guard canUseUserNotifications else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    private func requestNotificationPermissionIfNeeded() {
        guard canUseUserNotifications else { return }
        Task { [weak self] in
            let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
            self?.notificationsDenied = !granted
        }
    }

    private func postNativeNotification(for alert: WriteAlert) {
        guard canUseUserNotifications else { return }
        let content = UNMutableNotificationContent()
        if alert.kind == .deletion {
            content.title = "Space Freed: \(ByteFormatting.formatBytes(alert.primaryBytes))"
            content.subtitle = "Deleted by \(alert.origin.name)"
            var body = "Deleted from: \(alert.destination.displayPath) (\(alert.destination.volumeName))"
            if alert.bytesWritten > 0 {
                body += "\nRewrote \(ByteFormatting.formatBytes(alert.bytesWritten)) during compaction"
            }
            content.body = body
        } else {
            content.title = "Large Write: \(ByteFormatting.formatBytes(alert.bytesWritten))"
            var subtitleParts = [alert.origin.name]
            if let lineage = alert.origin.lineageSummary {
                subtitleParts.append("via \(lineage)")
            }
            content.subtitle = subtitleParts.joined(separator: " ")
            var body = "Destination: \(alert.destination.displayPath) (\(alert.destination.volumeName))"
            if let src = alert.origin.sourceSummary {
                body = "Origin: \(src)\n" + body
            }
            content.body = body
        }
        content.sound = .default
        if !alert.destination.primaryPath.isEmpty {
            content.userInfo = ["destinationPath": alert.destination.primaryPath]
        }

        let req = UNNotificationRequest(identifier: alert.id.uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}

extension DiskGuardViewModel: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let destPath = response.notification.request.content.userInfo["destinationPath"] as? String
        if let destPath, !destPath.isEmpty {
            Task { @MainActor [weak self] in
                self?.revealInFinder(path: destPath)
            }
        }
        completionHandler()
    }
}
