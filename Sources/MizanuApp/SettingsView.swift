import AppKit
import MizanuCore
import SwiftUI

struct SettingsView: View {
    @Bindable var viewModel: MizanuViewModel
    @State private var launchState: LaunchAtLoginState = .disabled
    @State private var launchError: String?
    @State private var newMutedProcess: String = ""
    @State private var newIgnoredFolder: String = ""

    private let thresholdPresetsMB: [UInt64] = [50, 100, 250, 500, 1000]

    var body: some View {
        Form {
            Section("Activity Alert Threshold") {
                Picker("Trigger popup when at least this much is written or freed", selection: thresholdMBBinding) {
                    ForEach(thresholdPresetsMB, id: \.self) { mb in
                        Text(ByteFormatting.formatBytes(mb * 1_000_000)).tag(mb)
                    }
                }

                Picker("Popup presentation", selection: $viewModel.settings.popupMode) {
                    ForEach(PopupPresentationMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }

                if !viewModel.canUseUserNotifications
                    && (viewModel.settings.popupMode == .macOSNotification || viewModel.settings.popupMode == .both)
                {
                    Text("macOS Notifications require running the packaged Mizanu.app bundle.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                if viewModel.notificationsDenied
                    && (viewModel.settings.popupMode == .macOSNotification || viewModel.settings.popupMode == .both)
                {
                    HStack {
                        Text("Notifications are disabled for Mizanu in System Settings.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Open Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                    }
                }

                HStack {
                    Text("Auto-dismiss HUD after activity finishes")
                    Spacer()
                    Stepper(
                        value: $viewModel.settings.autoDismissSeconds,
                        in: 0...60,
                        step: 2
                    ) {
                        Text(
                            viewModel.settings.autoDismissSeconds == 0
                                ? "Manual"
                                : "\(Int(viewModel.settings.autoDismissSeconds))s"
                        )
                        .monospacedDigit()
                    }
                }

                HStack(spacing: 8) {
                    Button("Preview Large Write") {
                        viewModel.triggerSimulatedAlert()
                    }
                    Button("Preview Space Freed") {
                        viewModel.triggerSimulatedDeletionAlert()
                    }
                    Spacer()
                }
            }

            Section("Menu Bar & Storage Warnings") {
                Picker("Menu bar display", selection: $viewModel.settings.menuBarStyle) {
                    ForEach(MenuBarDisplayStyle.allCases) { style in
                        Text(style.rawValue).tag(style)
                    }
                }

                HStack {
                    Text("Warning below")
                    Spacer()
                    Stepper(
                        value: warningPercentBinding,
                        in: 5...40,
                        step: 1
                    ) {
                        Text("\(Int(viewModel.settings.lowSpaceWarningPercent))% available")
                            .monospacedDigit()
                    }
                }

                HStack {
                    Text("Critical below")
                    Spacer()
                    Stepper(
                        value: criticalPercentBinding,
                        in: 1...39,
                        step: 1
                    ) {
                        Text("\(Int(viewModel.settings.lowSpaceCriticalPercent))% available")
                            .monospacedDigit()
                    }
                }

                Toggle("Launch Mizanu at Login", isOn: launchAtLoginBinding)

                if launchState == .requiresApproval {
                    HStack {
                        Text("Approval required in System Settings → Login Items.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Open Login Items") {
                            viewModel.openLoginItemsSettings()
                        }
                        .controlSize(.small)
                    }
                }

                if let launchError {
                    Text(launchError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("Muted Apps & Processes") {
                HStack {
                    TextField("Process name (e.g. Xcode, Docker)", text: $newMutedProcess)
                        .textFieldStyle(.roundedBorder)
                    Button("Add") {
                        let trimmed = newMutedProcess.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        if !viewModel.settings.mutedProcessNames.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                            viewModel.settings.mutedProcessNames.append(trimmed)
                        }
                        newMutedProcess = ""
                    }
                }

                if viewModel.settings.mutedProcessNames.isEmpty {
                    Text("No muted processes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(viewModel.settings.mutedProcessNames, id: \.self) { name in
                        HStack {
                            Text(name)
                            Spacer()
                            Button(role: .destructive) {
                                viewModel.settings.mutedProcessNames.removeAll { $0 == name }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }

            Section("Ignored Destination Folders") {
                HStack {
                    TextField("Path prefix (e.g. ~/Library/Developer/Xcode/DerivedData)", text: $newIgnoredFolder)
                        .textFieldStyle(.roundedBorder)
                    Button("Add") {
                        let trimmed = newIgnoredFolder.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        let expanded = (trimmed as NSString).expandingTildeInPath
                        guard !LiveDestinationResolver.isTooBroadDirectory(expanded) else {
                            newIgnoredFolder = ""
                            return
                        }
                        let normalizedNew = ByteFormatting.normalizeDataVolumePath(expanded).lowercased()
                        let exists = viewModel.settings.ignoredPathPrefixes.contains { existing in
                            let ex = (existing.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
                            return ByteFormatting.normalizeDataVolumePath(ex).lowercased() == normalizedNew
                        }
                        if !exists {
                            viewModel.settings.ignoredPathPrefixes.append(ByteFormatting.abbreviateHomePath(expanded))
                        }
                        newIgnoredFolder = ""
                    }
                }

                if viewModel.settings.ignoredPathPrefixes.isEmpty {
                    Text("No ignored folders.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(viewModel.settings.ignoredPathPrefixes, id: \.self) { folder in
                        HStack {
                            Text(folder)
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button(role: .destructive) {
                                viewModel.settings.ignoredPathPrefixes.removeAll { $0 == folder }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 560)
        .onAppear {
            refreshExternalStates()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshExternalStates()
        }
    }

    private func refreshExternalStates() {
        launchState = viewModel.launchAtLoginState
        viewModel.refreshNotificationAuthorizationStatus()
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { launchState == .enabled || launchState == .requiresApproval },
            set: { newValue in
                let err = viewModel.setLaunchAtLogin(newValue)
                launchError = err
                launchState = viewModel.launchAtLoginState
            }
        )
    }

    private var thresholdMBBinding: Binding<UInt64> {
        Binding(
            get: {
                let currentMB = viewModel.settings.thresholdBytes / 1_000_000
                return thresholdPresetsMB.contains(currentMB) ? currentMB : 100
            },
            set: { newMB in
                viewModel.settings.thresholdBytes = newMB * 1_000_000
            }
        )
    }

    private var warningPercentBinding: Binding<Double> {
        Binding(
            get: { viewModel.settings.lowSpaceWarningPercent },
            set: { newVal in
                viewModel.settings.lowSpaceWarningPercent = newVal
                if viewModel.settings.lowSpaceCriticalPercent >= newVal {
                    viewModel.settings.lowSpaceCriticalPercent = max(1, newVal - 1)
                }
            }
        )
    }

    private var criticalPercentBinding: Binding<Double> {
        Binding(
            get: { viewModel.settings.lowSpaceCriticalPercent },
            set: { newVal in
                let clamped = min(newVal, max(1, viewModel.settings.lowSpaceWarningPercent - 1))
                viewModel.settings.lowSpaceCriticalPercent = clamped
            }
        )
    }
}
