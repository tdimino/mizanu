import AppKit
import Darwin
import MizanuCore
import SwiftUI

@main
@MainActor
final class MizanuAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private static let sharedDelegate = MizanuAppDelegate()

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var settingsWindow: NSWindow?
    private var hudController: WriteAlertPanelController?
    private var outsideClickMonitor: Any?
    private var localClickMonitor: Any?
    private var instanceLockFD: Int32 = -1
    private let viewModel = MizanuViewModel()

    static func main() {
        let cliArgs = Array(CommandLine.arguments.dropFirst())
        if ActivityLogCLI.shouldHandle(arguments: cliArgs) {
            Darwin.signal(SIGPIPE, SIG_IGN)
            let result = ActivityLogCLI.run(arguments: cliArgs)
            if !result.stdout.isEmpty {
                _ = writePOSIX(fd: STDOUT_FILENO, string: result.stdout)
            }
            if !result.stderr.isEmpty {
                _ = writePOSIX(fd: STDERR_FILENO, string: result.stderr)
            }
            Darwin.exit(result.exitCode)
        }

        let app = NSApplication.shared
        app.delegate = sharedDelegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    private static func writePOSIX(fd: Int32, string: String) -> Bool {
        let data = Data(string.utf8)
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                written += n
            }
            return true
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard acquireSingleInstanceLock() else {
            NSApplication.shared.terminate(nil)
            return
        }

        setupStatusItem()
        setupPopover()

        let hud = WriteAlertPanelController(viewModel: viewModel)
        self.hudController = hud

        viewModel.onStatusBarRefresh = { [weak self] in
            self?.refreshStatusItem()
        }
        viewModel.onHUDAlertsChanged = { [weak self] alerts in
            self?.hudController?.update(alerts: alerts)
        }

        viewModel.start()
        refreshStatusItem()

        if CommandLine.arguments.contains("--test-alert") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.viewModel.triggerSimulatedAlert()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeOutsideClickMonitor()
        viewModel.stop()
        if instanceLockFD >= 0 {
            flock(instanceLockFD, LOCK_UN)
            close(instanceLockFD)
            instanceLockFD = -1
        }
    }

    // MARK: - Single Instance Guard

    private func acquireSingleInstanceLock() -> Bool {
        if let bundleID = Bundle.main.bundleIdentifier {
            let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if !existing.isEmpty {
                return false
            }
        }

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let lockDir = (appSupport ?? URL(fileURLWithPath: NSTemporaryDirectory()))
            .appendingPathComponent("Mizanu", isDirectory: true)
        try? FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
        let lockPath = lockDir.appendingPathComponent("instance.lock").path

        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return true }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return false
        }
        self.instanceLockFD = fd
        return true
    }

    // MARK: - Status Item & Popover

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.imagePosition = .imageLeading
            button.action = #selector(togglePopover(_:))
            button.target = self
            // Trigger on mouseDown so clicking the status item cleanly closes an open popover
            // instead of closing on mouseDown and immediately reopening on mouseUp.
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        self.statusItem = item
    }

    private func setupPopover() {
        let pop = NSPopover()
        pop.behavior = .applicationDefined
        pop.animates = true
        pop.delegate = self

        let rootView = MenuBarPopoverView(
            viewModel: viewModel,
            onOpenSettings: { [weak self] in
                self?.closePopover()
                self?.openSettingsWindow()
            },
            onQuit: {
                NSApplication.shared.terminate(nil)
            }
        )
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = [.preferredContentSize]
        pop.contentViewController = hosting
        self.popover = pop
    }

    private func refreshStatusItem() {
        guard let button = statusItem?.button else { return }
        let primary = viewModel.primaryVolume
        let level = primary?.lowSpaceLevel(
            warningPercent: viewModel.settings.lowSpaceWarningPercent,
            criticalPercent: viewModel.settings.lowSpaceCriticalPercent
        ) ?? .normal
        let hasActiveWrite = viewModel.activeWriteCount > 0
        let hasActiveDeletion = viewModel.activeDeletionCount > 0

        // Priority: critical storage (red) > active write (orange) > active deletion (teal) > warning storage (orange).
        let tintColor: NSColor?
        let symbolName: String
        if level == .critical {
            symbolName = "exclamationmark.triangle.fill"
            tintColor = .systemRed
        } else if hasActiveWrite {
            symbolName = "internaldrive.fill"
            tintColor = .systemOrange
        } else if hasActiveDeletion {
            symbolName = "trash.fill"
            tintColor = .systemTeal
        } else if level == .warning {
            symbolName = "internaldrive"
            tintColor = .systemOrange
        } else {
            symbolName = "internaldrive"
            tintColor = nil
        }

        let baseConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        if let tintColor {
            let paletteConfig = baseConfig.applying(.init(paletteColors: [tintColor]))
            if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Mizanu")?
                .withSymbolConfiguration(paletteConfig)
            {
                image.isTemplate = false
                button.image = image
            }
        } else if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Mizanu")?
            .withSymbolConfiguration(baseConfig)
        {
            image.isTemplate = true
            button.image = image
        }

        let titleString: String
        switch viewModel.settings.menuBarStyle {
        case .iconOnly:
            titleString = ""
        case .iconAndSpace:
            if let primary {
                titleString = " " + ByteFormatting.formatMenuBarBytes(primary.availableImportantBytes)
            } else {
                titleString = ""
            }
        case .iconAndPercent:
            if let primary {
                titleString = String(format: " %.0f%%", primary.availablePercent)
            } else {
                titleString = ""
            }
        }

        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        var attrs: [NSAttributedString.Key: Any] = [.font: font]
        if let tintColor {
            attrs[.foregroundColor] = tintColor
        }
        button.attributedTitle = NSAttributedString(string: titleString, attributes: attrs)

        if let primary {
            button.toolTip = "Mizanu — \(primary.name): \(ByteFormatting.formatBytes(primary.availableImportantBytes)) available (\(ByteFormatting.formatBytes(primary.freeNonPurgeableBytes)) free)"
        }
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem?.button, let popover else { return }
        if popover.isShown {
            closePopover()
        } else {
            viewModel.refreshVolumesAsync()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            installOutsideClickMonitor()
        }
    }

    private func closePopover() {
        popover?.performClose(nil)
        removeOutsideClickMonitor()
    }

    func popoverDidClose(_ notification: Notification) {
        removeOutsideClickMonitor()
    }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.closePopover()
            }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let popover = self.popover, popover.isShown else { return event }
            let popWindow = popover.contentViewController?.view.window
            let statusWindow = self.statusItem?.button?.window
            if event.window != popWindow && event.window != statusWindow {
                self.closePopover()
            }
            return event
        }
    }

    private func removeOutsideClickMonitor() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
        if let local = localClickMonitor {
            NSEvent.removeMonitor(local)
            localClickMonitor = nil
        }
    }

    private func openSettingsWindow() {
        if let settingsWindow {
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            return
        }

        let controller = NSHostingController(rootView: SettingsView(viewModel: viewModel))
        let window = NSWindow(contentViewController: controller)
        window.title = "Mizanu Settings"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.toolbarStyle = .preference
        window.minSize = NSSize(width: 500, height: 560)
        window.setContentSize(NSSize(width: 520, height: 620))
        window.setFrameAutosaveName("MizanuSettingsWindow")
        window.center()
        window.isReleasedWhenClosed = false
        self.settingsWindow = window

        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}
