import AppKit
import MizanuCore
import SwiftUI

private final class NonActivatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class WriteAlertPanelController {
    private var panel: NonActivatingHUDPanel?
    private var hostingView: NSHostingView<WriteAlertStackView>?
    private let viewModel: MizanuViewModel
    private let panelWidth: CGFloat = 408 // 376 card + 16pt shadow padding each side

    private var hideGeneration: Int = 0
    private var isHiding: Bool = false
    private var lastMeasuredContentHeight: CGFloat = 200
    private var anchoredScreen: NSScreen?
    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?

    init(viewModel: MizanuViewModel) {
        self.viewModel = viewModel
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let panel = self.panel, panel.isVisible else { return }
                self.anchoredScreen = self.preferredScreen()
                self.resizeAndPositionIfNeeded(panel)
            }
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    func update(alerts: [WriteAlert]) {
        if alerts.isEmpty {
            hide()
            return
        }

        // Cancel any in-flight fade-out so newly arrived alerts are never ordered out.
        hideGeneration &+= 1
        let wasHiddenOrFading = (panel == nil) || !(panel?.isVisible ?? false) || isHiding
        isHiding = false

        if panel == nil {
            createPanel()
        }

        guard let panel else { return }
        if wasHiddenOrFading || anchoredScreen == nil {
            anchoredScreen = preferredScreen()
        }

        resizeAndPositionIfNeeded(panel)

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !panel.isVisible {
            panel.alphaValue = reduceMotion ? 1 : 0
            panel.orderFrontRegardless()
            if !reduceMotion {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.20
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = 1
                }
            }
        } else if panel.alphaValue < 1 {
            if reduceMotion {
                panel.alphaValue = 1
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.15
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = 1
                }
            }
        }
    }

    func hide() {
        guard let panel, panel.isVisible, !isHiding else { return }
        isHiding = true
        hideGeneration &+= 1
        let currentGen = hideGeneration

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            isHiding = false
            anchoredScreen = nil
            panel.orderOut(nil)
            return
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak panel] in
            Task { @MainActor in
                guard let self, self.hideGeneration == currentGen, self.viewModel.visibleHUDAlerts.isEmpty else {
                    return
                }
                self.isHiding = false
                self.anchoredScreen = nil
                panel?.orderOut(nil)
            }
        })
    }

    private func createPanel() {
        let p = NonActivatingHUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: 200),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        p.ignoresMouseEvents = false
        p.hidesOnDeactivate = false

        // Keep ONE persistent NSHostingView so SwiftUI preserves @Observable identity,
        // hover tracking areas, open Menus, and text selections across 1s updates.
        let root = WriteAlertStackView(viewModel: viewModel) { [weak self] measuredHeight in
            Task { @MainActor [weak self] in
                guard let self, let panel = self.panel else { return }
                self.lastMeasuredContentHeight = measuredHeight
                if panel.isVisible {
                    self.resizeAndPositionIfNeeded(panel)
                }
            }
        }
        let hosting = NSHostingView(rootView: root)
        hosting.autoresizingMask = [.width, .height]
        hosting.frame = p.contentView?.bounds ?? NSRect(x: 0, y: 0, width: panelWidth, height: 200)
        p.contentView = hosting

        self.hostingView = hosting
        self.panel = p
    }

    private func preferredScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        if let screenAtMouse = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            return screenAtMouse
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func resizeAndPositionIfNeeded(_ panel: NSPanel) {
        let screen = anchoredScreen ?? preferredScreen()
        guard let visibleFrame = screen?.visibleFrame else { return }

        hostingView?.layoutSubtreeIfNeeded()
        let maxHeight = max(240, visibleFrame.height - 28)
        let fittingHeight = max(lastMeasuredContentHeight, hostingView?.fittingSize.height ?? 0)
        let targetHeight = max(160, min(maxHeight, fittingHeight))

        let marginRight: CGFloat = 2 // shadow padding inside view provides visual inset
        let marginTop: CGFloat = 6
        let x = visibleFrame.maxX - panelWidth - marginRight
        let y = visibleFrame.maxY - targetHeight - marginTop
        let targetFrame = NSRect(x: x, y: y, width: panelWidth, height: targetHeight)

        if abs(panel.frame.origin.x - targetFrame.origin.x) > 0.5
            || abs(panel.frame.origin.y - targetFrame.origin.y) > 0.5
            || abs(panel.frame.size.height - targetFrame.size.height) > 0.5
        {
            panel.setFrame(targetFrame, display: true)
        }
    }
}

struct WriteAlertStackView: View {
    let viewModel: MizanuViewModel
    let onContentHeightChange: (CGFloat) -> Void

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 10) {
                ForEach(viewModel.visibleHUDAlerts) { alert in
                    WriteAlertCardView(alert: alert, viewModel: viewModel)
                        .onHover { hovering in
                            viewModel.setHovering(alertID: alert.id, isHovering: hovering)
                        }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 22)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { newHeight in
                if newHeight > 0 {
                    onContentHeightChange(newHeight)
                }
            }
        }
        .frame(width: 408)
    }
}

struct WriteAlertCardView: View {
    let alert: WriteAlert
    let viewModel: MizanuViewModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulseActive = false

    private var isSimulated: Bool {
        alert.origin.key.pid == 0
    }

    private var isDeletion: Bool {
        alert.kind == .deletion
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Top Status Row
            HStack(spacing: MizanuTokens.spaceSM) {
                statusBadge

                Spacer()

                VStack(alignment: .trailing, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(primaryByteLabel)
                            .font(.system(.callout, design: .rounded).weight(.semibold).monospacedDigit())
                            .foregroundStyle(isDeletion ? MizanuTokens.deletionAccent : Color.primary)
                            .contentTransition(reduceMotion ? .identity : .numericText())

                        if alert.state == .active && alert.bytesPerSecond > 0 {
                            Text("· \(ByteFormatting.formatRate(alert.bytesPerSecond))")
                                .font(.system(.caption, design: .rounded).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .contentTransition(reduceMotion ? .identity : .numericText())
                        }
                    }

                    if isDeletion && alert.bytesWritten > 0 {
                        Text("Rewrote \(ByteFormatting.formatBytes(alert.bytesWritten))")
                            .font(.system(size: 10, design: .rounded).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                Button {
                    viewModel.dismissHUDAlert(id: alert.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(TactileIconButtonStyle(size: 24, cornerRadius: 12))
                .help(alert.state == .paused ? "Resume process and dismiss" : "Dismiss")
                .accessibilityLabel(alert.state == .paused ? "Resume process and dismiss alert" : "Dismiss alert")
            }

            Divider()

            // Origin / Deleted By Section
            HStack(alignment: .top, spacing: 10) {
                Image(nsImage: viewModel.icon(for: alert.origin))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 30, height: 30)
                    .subtleIconOutline(cornerRadius: MizanuTokens.iconRadius)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(isDeletion ? "DELETED BY" : "ORIGIN")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(isDeletion ? Color.teal : Color.secondary)
                            .tracking(0.6)

                        if alert.origin.key.pid > 0 {
                            Text("PID \(alert.origin.key.pid)")
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        } else if isSimulated {
                            Text("PREVIEW")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    Text(alert.origin.name)
                        .font(.system(.subheadline, weight: .semibold))
                        .lineLimit(1)

                    if let lineage = alert.origin.lineageSummary {
                        Text("via \(lineage)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    if let source = alert.origin.sourceSummary {
                        HStack(spacing: 4) {
                            Image(systemName: alert.origin.sourceURL != nil ? "globe" : "doc.on.doc")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                            Text(source)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.top, 1)
                    }
                }
            }

            // Destination / Deleted From Section
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(isDeletion ? "DELETED FROM" : "DESTINATION")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(isDeletion ? Color.teal : Color.secondary)
                        .tracking(0.6)

                    Text(alert.destination.volumeName)
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill((isDeletion ? Color.teal : Color.accentColor).opacity(0.14)))
                        .foregroundStyle(isDeletion ? Color.teal : Color.accentColor)
                }

                Text(alert.destination.displayPath)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            .padding(MizanuTokens.spaceSM)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: MizanuTokens.hudInnerRadius, style: .continuous)
                    .fill(isDeletion ? MizanuTokens.deletionAccent.opacity(0.08) : Color.primary.opacity(0.05))
            )

            if let errorMsg = viewModel.actionError(for: alert.id) {
                Text(errorMsg)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }

            // Action Buttons (omit entire row when no actions apply, e.g. simulated preview)
            let canReveal = !alert.destination.primaryPath.isEmpty && !isSimulated
            let canPause = alert.origin.key.pid > 1 && alert.state != .completed
            let canMute = !isSimulated && alert.origin.key.pid != 0 && !alert.origin.name.isEmpty
            let ignoreDir = alert.destination.directoryPath.isEmpty ? alert.destination.primaryPath : alert.destination.directoryPath
            let canIgnoreFolder = !isSimulated && !ignoreDir.isEmpty && !LiveDestinationResolver.isTooBroadDirectory(ignoreDir)

            if canReveal || canPause || canMute || canIgnoreFolder {
                HStack(spacing: 6) {
                    if canReveal {
                        Button {
                            let targetPath = isDeletion && !alert.destination.directoryPath.isEmpty
                                ? alert.destination.directoryPath
                                : alert.destination.primaryPath
                            viewModel.revealInFinder(path: targetPath, preferOpenDirectory: isDeletion)
                        } label: {
                            Label(isDeletion ? "Open Folder" : "Reveal", systemImage: "folder")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if canPause {
                        Button {
                            viewModel.togglePauseProcess(for: alert)
                        } label: {
                            Label(
                                alert.state == .paused ? "Resume" : "Pause",
                                systemImage: alert.state == .paused ? "play.fill" : "pause.fill"
                            )
                            .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .tint(alert.state == .paused ? .green : .orange)
                        .controlSize(.small)
                    }

                    Spacer()

                    if canMute || canIgnoreFolder {
                        Menu {
                            if canMute {
                                Button("Mute \"\(alert.origin.name)\"") {
                                    viewModel.muteProcess(alert.origin)
                                }
                            }
                            if canIgnoreFolder {
                                Button("Ignore folder \(ByteFormatting.abbreviateHomePath(ignoreDir))") {
                                    viewModel.ignoreFolder(alert.destination)
                                }
                            }
                        } label: {
                            Image(systemName: "bell.slash")
                                .font(.caption)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("Mute this app or folder")
                    }
                }
            }
        }
        .padding(MizanuTokens.spaceMD)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: MizanuTokens.hudOuterRadius, style: .continuous)
                    .fill(.regularMaterial)
                if isDeletion {
                    RoundedRectangle(cornerRadius: MizanuTokens.hudOuterRadius, style: .continuous)
                        .fill(MizanuTokens.deletionAccent.opacity(0.06))
                }
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: MizanuTokens.hudOuterRadius, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.22), radius: 12, x: 0, y: 6)
        .onAppear {
            if !reduceMotion && alert.state == .active {
                withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                    pulseActive = true
                }
            }
        }
    }

    private var primaryByteLabel: String {
        if isDeletion {
            return "−\(ByteFormatting.formatBytes(alert.primaryBytes))"
        }
        return "+\(ByteFormatting.formatBytes(alert.bytesWritten))"
    }

    private var statusBadge: some View {
        HStack(spacing: 5) {
            if alert.state == .paused {
                Image(systemName: "pause.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(statusColor)
            } else if isDeletion {
                Image(systemName: alert.state == .completed ? "sparkles" : "trash.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(statusColor)
                    .opacity(alert.state == .active && pulseActive && !reduceMotion ? 0.55 : 1.0)
            } else {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                    .opacity(alert.state == .active && pulseActive && !reduceMotion ? 0.45 : 1.0)
            }
            Text(statusTitle)
                .font(.system(size: 10, weight: .bold))
                .tracking(0.5)
                .foregroundStyle(statusColor)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(statusColor.opacity(0.15)))
    }

    private var statusTitle: String {
        if alert.state == .paused {
            return "PAUSED"
        }
        if isDeletion {
            return alert.state == .active ? "DELETING" : "SPACE FREED"
        }
        return alert.state == .active ? "LARGE WRITE" : "WRITE COMPLETE"
    }

    private var statusColor: Color {
        if alert.state == .paused {
            return .orange
        }
        if isDeletion {
            return .teal
        }
        return .orange
    }

    private var borderColor: Color {
        if alert.state == .paused {
            return .orange.opacity(0.50)
        }
        if isDeletion {
            return .teal.opacity(alert.state == .active ? 0.55 : 0.42)
        }
        return alert.state == .active ? .orange.opacity(0.45) : Color.primary.opacity(0.12)
    }
}
