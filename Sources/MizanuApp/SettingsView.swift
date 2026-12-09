import AppKit
import MizanuCore
import SwiftUI

struct SettingsView: View {
    private enum SettingsTab: Hashable {
        case general
        case exclusions
    }

    @Bindable var viewModel: MizanuViewModel
    @State private var selectedTab: SettingsTab = .general
    @State private var launchState: LaunchAtLoginState = .disabled
    @State private var launchError: String?
    @State private var newMutedProcess: String = ""
    @State private var newIgnoredFolder: String = ""
    @State private var folderError: String?

    private let thresholdPresetsBytes: [UInt64] = [50_000_000, 100_000_000, 250_000_000, 500_000_000, 1_000_000_000]
    private let logFloorPresetsBytes: [UInt64] = [0, 5_000_000, 10_000_000, 25_000_000, 50_000_000, 100_000_000]

    private var thresholdOptions: [UInt64] {
        var opts = thresholdPresetsBytes
        let current = viewModel.settings.thresholdBytes
        if !opts.contains(current) {
            opts.append(current)
            opts.sort()
        }
        return opts
    }

    private var logFloorOptions: [UInt64] {
        let alertThreshold = viewModel.settings.thresholdBytes
        var opts = logFloorPresetsBytes.filter { $0 == 0 || $0 < alertThreshold }
        let current = viewModel.settings.logThresholdBytes
        if (current == 0 || current < alertThreshold) && !opts.contains(current) {
            opts.append(current)
            opts.sort()
        }
        return opts
    }

    private var exclusionCount: Int {
        viewModel.settings.mutedProcessNames.count + viewModel.settings.ignoredPathPrefixes.count
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            generalTab
                .tabItem {
                    Label("General", systemImage: "slider.horizontal.3")
                }
                .tag(SettingsTab.general)

            exclusionsTab
                .tabItem {
                    Label(
                        exclusionCount > 0 ? "Exclusions (\(exclusionCount))" : "Exclusions",
                        systemImage: "bell.slash"
                    )
                }
                .tag(SettingsTab.exclusions)
        }
        .padding(.top, 4)
        .frame(minWidth: 500, idealWidth: 520, minHeight: 560, idealHeight: 620)
        .onAppear {
            refreshExternalStates()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshExternalStates()
        }
    }

    // MARK: - General Tab

    private var generalTab: some View {
        Form {
            Section {
                Picker("Alert threshold", selection: thresholdBytesBinding) {
                    ForEach(thresholdOptions, id: \.self) { bytes in
                        Text(ByteFormatting.formatBytes(bytes)).tag(bytes)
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
                    Label("macOS Notifications require running the packaged Mizanu.app bundle.", systemImage: "exclamationmark.triangle")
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

                LabeledContent("Auto-dismiss HUD") {
                    HStack(spacing: 8) {
                        Text(
                            viewModel.settings.autoDismissSeconds == 0
                                ? "Manual"
                                : "\(Int(viewModel.settings.autoDismissSeconds))s after finish"
                        )
                        .foregroundStyle(.secondary)
                        .monospacedDigit()

                        Stepper(
                            "",
                            value: $viewModel.settings.autoDismissSeconds,
                            in: 0...60,
                            step: 2
                        )
                        .labelsHidden()
                        .accessibilityLabel("Auto-dismiss HUD duration in seconds")
                    }
                }

                LabeledContent("Test popups") {
                    HStack(spacing: 8) {
                        Button("Large Write") {
                            viewModel.triggerSimulatedAlert()
                        }
                        Button("Space Freed") {
                            viewModel.triggerSimulatedDeletionAlert()
                        }
                    }
                }
            } header: {
                Text("Activity Alerts")
            } footer: {
                Text("Shows a popup whenever a process writes or frees at least the threshold amount.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Quiet log floor", selection: logFloorBytesBinding) {
                    ForEach(logFloorOptions, id: \.self) { bytes in
                        Text(bytes == 0 ? "Alerts Only" : ByteFormatting.formatBytes(bytes)).tag(bytes)
                    }
                }

                LabeledContent("Daily JSONL logs") {
                    HStack(spacing: 8) {
                        Text(viewModel.logDirectoryDisplayPath)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(viewModel.logDirectoryDisplayPath)

                        Button("Open Folder") {
                            viewModel.openLogsFolder()
                        }
                        .controlSize(.small)
                        .accessibilityLabel("Open daily activity logs folder in Finder")
                        .help("Reveal daily JSONL logs in Finder")
                    }
                }
            } header: {
                Text("Activity Log & CLI")
            } footer: {
                Text("Records daily bursts for \(viewModel.settings.logRetentionDays) days. Query from agents with `mizanu top` or `mizanu summary --json`.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Menu bar display", selection: $viewModel.settings.menuBarStyle) {
                    ForEach(MenuBarDisplayStyle.allCases) { style in
                        Text(style.rawValue).tag(style)
                    }
                }

                LabeledContent("Warning below") {
                    HStack(spacing: 8) {
                        Text("\(Int(viewModel.settings.lowSpaceWarningPercent))% available")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()

                        Stepper(
                            "",
                            value: warningPercentBinding,
                            in: 5...40,
                            step: 1
                        )
                        .labelsHidden()
                        .accessibilityLabel("Low space warning percentage")
                    }
                }

                LabeledContent("Critical below") {
                    HStack(spacing: 8) {
                        Text("\(Int(viewModel.settings.lowSpaceCriticalPercent))% available")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()

                        Stepper(
                            "",
                            value: criticalPercentBinding,
                            in: 1...39,
                            step: 1
                        )
                        .labelsHidden()
                        .accessibilityLabel("Critical space warning percentage")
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
            } header: {
                Text("Menu Bar & Storage Warnings")
            } footer: {
                HStack {
                    Text("Mizanu 1.0 · 𐘻𐘍𐘯 MI-ZA-NU")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .padding(.top, 4)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Exclusions Tab

    private var exclusionsTab: some View {
        Form {
            Section {
                HStack(spacing: 8) {
                    TextField(
                        "",
                        text: $newMutedProcess,
                        prompt: Text("Process name (e.g. Xcode, Docker)")
                    )
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        addMutedProcess()
                    }
                    .accessibilityLabel("Process name to mute")

                    Button("Add") {
                        addMutedProcess()
                    }
                    .disabled(newMutedProcess.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(TactileIconButtonStyle(size: 24, cornerRadius: 5, tint: .red))
                            .accessibilityLabel("Remove muted process \(name)")
                        }
                    }
                }
            } header: {
                Text("Muted Apps & Processes")
            } footer: {
                Text("Alerts from muted processes are suppressed while still updating free space.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack(spacing: 8) {
                    TextField(
                        "",
                        text: $newIgnoredFolder,
                        prompt: Text("~/Library/Developer/Xcode/DerivedData")
                    )
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        addIgnoredFolder()
                    }
                    .onChange(of: newIgnoredFolder) { _, _ in
                        if folderError != nil {
                            folderError = nil
                        }
                    }
                    .accessibilityLabel("Folder path prefix to ignore")

                    Button("Browse…") {
                        browseForIgnoredFolder()
                    }

                    Button("Add") {
                        addIgnoredFolder()
                    }
                    .disabled(newIgnoredFolder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let folderError {
                    Label(folderError, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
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
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(TactileIconButtonStyle(size: 24, cornerRadius: 5, tint: .red))
                            .accessibilityLabel("Remove ignored folder \(folder)")
                        }
                    }
                }
            } header: {
                Text("Ignored Destination Folders")
            } footer: {
                Text("Writes and deletions inside these folders will not trigger alerts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Actions & Bindings

    private func addMutedProcess() {
        let trimmed = newMutedProcess.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !viewModel.settings.mutedProcessNames.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            viewModel.settings.mutedProcessNames.append(trimmed)
        }
        newMutedProcess = ""
    }

    private func addIgnoredFolder() {
        let trimmed = newIgnoredFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard !LiveDestinationResolver.isTooBroadDirectory(expanded) else {
            folderError = "Choose a specific subfolder—broad roots like / or ~ cannot be ignored."
            return
        }
        folderError = nil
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

    private func browseForIgnoredFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Ignore Folder"
        panel.message = "Choose a subfolder whose disk activity Mizanu should ignore."
        if panel.runModal() == .OK, let url = panel.url {
            newIgnoredFolder = ByteFormatting.abbreviateHomePath(url.path)
            addIgnoredFolder()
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

    private var thresholdBytesBinding: Binding<UInt64> {
        Binding(
            get: { viewModel.settings.thresholdBytes },
            set: { newBytes in
                viewModel.settings.thresholdBytes = newBytes
                // Keep quiet log floor strictly below alert threshold so quiet logging never becomes a silent no-op.
                if viewModel.settings.logThresholdBytes >= newBytes {
                    let fallback = logFloorPresetsBytes.last(where: { $0 > 0 && $0 < newBytes }) ?? 0
                    viewModel.settings.logThresholdBytes = fallback
                }
            }
        )
    }

    private var logFloorBytesBinding: Binding<UInt64> {
        Binding(
            get: {
                let current = viewModel.settings.logThresholdBytes
                return current >= viewModel.settings.thresholdBytes ? 0 : current
            },
            set: { newBytes in
                viewModel.settings.logThresholdBytes = newBytes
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
