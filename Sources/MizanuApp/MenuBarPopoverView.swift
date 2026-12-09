import MizanuCore
import SwiftUI

struct MenuBarPopoverView: View {
    let viewModel: MizanuViewModel
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: MizanuTokens.spaceMD) {
                    volumesSection
                    if let ejectError = viewModel.lastEjectError {
                        Label(ejectError, systemImage: "exclamationmark.triangle")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    Divider()
                    writesSection
                }
                .padding(MizanuTokens.spaceMD)
            }
            .frame(maxHeight: 460)
            .fixedSize(horizontal: false, vertical: combinedWrites.isEmpty && viewModel.volumes.count <= 2)

            Divider()
            footer
        }
        .frame(width: 376)
    }

    private var header: some View {
        HStack(spacing: MizanuTokens.spaceSM) {
            Image(systemName: "internaldrive.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(headerAccentColor)

            Text("Mizanu")
                .font(.system(.headline, weight: .semibold))

            statusPill

            Spacer()

            HStack(spacing: 2) {
                Menu {
                    Button("Preview Large Write") {
                        viewModel.triggerSimulatedAlert()
                    }
                    Button("Preview Space Freed (Deletion)") {
                        viewModel.triggerSimulatedDeletionAlert()
                    }
                } label: {
                    Image(systemName: "bell.badge")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 26, height: 26)
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Preview ≥ \(ByteFormatting.formatBytes(viewModel.settings.thresholdBytes)) write or deletion popup")
                .accessibilityLabel("Preview alert popup")

                Button {
                    onOpenSettings()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(TactileIconButtonStyle(size: 26, cornerRadius: 6))
                .help("Settings")
                .accessibilityLabel("Open Mizanu Settings")

                Button {
                    onQuit()
                } label: {
                    Image(systemName: "power")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(TactileIconButtonStyle(size: 26, cornerRadius: 6))
                .help("Quit Mizanu")
                .accessibilityLabel("Quit Mizanu")
            }
        }
        .padding(.horizontal, MizanuTokens.spaceMD)
        .padding(.vertical, MizanuTokens.spaceSM)
    }

    private var statusPill: some View {
        Button {
            viewModel.toggleMonitoring()
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(viewModel.settings.monitoringEnabled ? Color.green : Color.secondary)
                    .frame(width: 6, height: 6)
                Text(viewModel.settings.monitoringEnabled ? "Watching" : "Paused")
                    .font(.system(size: 10, weight: .medium))
            }
        }
        .buttonStyle(TactilePillButtonStyle(horizontalPadding: 8, verticalPadding: 3, baseOpacity: 0.08))
        .help("Toggle disk activity monitoring")
        .accessibilityLabel(viewModel.settings.monitoringEnabled ? "Monitoring active, click to pause" : "Monitoring paused, click to resume")
    }

    private var headerAccentColor: Color {
        guard let vol = viewModel.primaryVolume else { return .accentColor }
        switch vol.lowSpaceLevel(
            warningPercent: viewModel.settings.lowSpaceWarningPercent,
            criticalPercent: viewModel.settings.lowSpaceCriticalPercent
        ) {
        case .critical: return MizanuTokens.criticalAccent
        case .warning: return MizanuTokens.writeAccent
        case .normal: return .accentColor
        }
    }

    private var volumesSection: some View {
        VStack(alignment: .leading, spacing: MizanuTokens.spaceSM) {
            HStack {
                Text("STORAGE")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .tracking(0.6)
                Spacer()
                Button("Refresh") {
                    viewModel.refreshVolumesAsync()
                }
                .buttonStyle(TactilePillButtonStyle(horizontalPadding: 7, verticalPadding: 2, baseOpacity: 0.0))
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            }

            if viewModel.volumes.isEmpty {
                Text("No local volumes detected.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(viewModel.volumes) { volume in
                    VolumeRowView(volume: volume, viewModel: viewModel)
                }
            }
        }
    }

    private var writesSection: some View {
        VStack(alignment: .leading, spacing: MizanuTokens.spaceSM) {
            HStack {
                Text("DISK ACTIVITY (≥ \(ByteFormatting.formatBytes(viewModel.settings.thresholdBytes)))")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .tracking(0.6)

                Spacer()

                if !viewModel.recentHistory.isEmpty {
                    Button("Clear") {
                        viewModel.clearHistory()
                    }
                    .buttonStyle(TactilePillButtonStyle(horizontalPadding: 7, verticalPadding: 2, baseOpacity: 0.0))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .help("Clear popover list (daily JSONL logs are kept)")
                }
            }

            let combined = combinedWrites
            if combined.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.tertiary)
                    Text("No activity over \(ByteFormatting.formatBytes(viewModel.settings.thresholdBytes)) yet")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text("Popups appear automatically—orange for large writes, teal for deletions and space freed.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 260)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, MizanuTokens.spaceLG)
                .padding(.horizontal, MizanuTokens.spaceMD)
                .background(
                    RoundedRectangle(cornerRadius: MizanuTokens.cardRadius, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
            } else {
                ForEach(combined) { alert in
                    WriteHistoryRowView(alert: alert, viewModel: viewModel)
                }
            }
        }
    }

    private var combinedWrites: [WriteAlert] {
        var result: [WriteAlert] = []
        var seen = Set<UUID>()
        for active in viewModel.activeAlerts {
            result.append(active)
            seen.insert(active.id)
        }
        for item in viewModel.recentHistory where !seen.contains(item.id) {
            result.append(item)
            seen.insert(item.id)
        }
        return result
    }

    private var footer: some View {
        HStack {
            Menu {
                ForEach([50, 100, 250, 500, 1000], id: \.self) { mb in
                    Button {
                        viewModel.settings.thresholdBytes = UInt64(mb) * 1_000_000
                    } label: {
                        let bytes = UInt64(mb) * 1_000_000
                        if viewModel.settings.thresholdBytes == bytes {
                            Text("✓ \(ByteFormatting.formatBytes(bytes))")
                        } else {
                            Text(ByteFormatting.formatBytes(bytes))
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption2)
                    Text("Threshold: \(ByteFormatting.formatBytes(viewModel.settings.thresholdBytes))")
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Spacer()

            Text(viewModel.settings.popupMode.rawValue)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, MizanuTokens.spaceMD)
        .padding(.vertical, MizanuTokens.spaceSM)
    }
}

private struct VolumeRowView: View {
    let volume: VolumeInfo
    let viewModel: MizanuViewModel

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let level = volume.lowSpaceLevel(
            warningPercent: viewModel.settings.lowSpaceWarningPercent,
            criticalPercent: viewModel.settings.lowSpaceCriticalPercent
        )

        HStack(alignment: .center, spacing: MizanuTokens.spaceSM) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: volume.isInternal ? "internaldrive" : "externaldrive")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(barColor(for: level))

                    Text(volume.name)
                        .font(.system(.subheadline, weight: .semibold))
                        .lineLimit(1)

                    Spacer()

                    Text("\(ByteFormatting.formatBytes(volume.availableImportantBytes)) available")
                        .font(.system(.caption, design: .rounded).weight(.semibold).monospacedDigit())
                        .foregroundStyle(level == .normal ? Color.primary : barColor(for: level))
                        .contentTransition(reduceMotion ? .identity : .numericText())
                }

                // Segmented Storage Bar: Used | Purgeable | Strictly Free
                GeometryReader { geo in
                    let totalW = geo.size.width
                    let usedW = max(0, min(totalW, totalW * volume.usedFraction))
                    let purgeW = max(0, min(totalW - usedW, totalW * volume.purgeableFraction))

                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                            .fill(Color.primary.opacity(0.10))

                        HStack(spacing: 0) {
                            Rectangle()
                                .fill(barColor(for: level))
                                .frame(width: usedW)
                            if purgeW > 1 {
                                Rectangle()
                                    .fill(Color.teal.opacity(0.55))
                                    .frame(width: purgeW)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: usedW)
                    }
                }
                .frame(height: 7)

                HStack(spacing: 6) {
                    Text("Free: \(ByteFormatting.formatBytes(volume.freeNonPurgeableBytes))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)

                    if volume.purgeableBytes > 100_000_000 {
                        Text("· Purgeable: \(ByteFormatting.formatBytes(volume.purgeableBytes))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.teal)
                    }

                    Spacer()

                    Text("of \(ByteFormatting.formatBytes(volume.totalBytes))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                viewModel.revealInFinder(path: volume.mountPoint, preferOpenDirectory: true)
            }

            if !volume.isInternal && volume.mountPoint != "/" {
                Button {
                    viewModel.ejectVolume(volume)
                } label: {
                    Image(systemName: "eject.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(TactileIconButtonStyle(size: 26, cornerRadius: 13))
                .help("Eject \(volume.name)")
                .accessibilityLabel("Eject \(volume.name)")
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: MizanuTokens.cardRadius, style: .continuous)
                .fill(Color.primary.opacity(isHovered ? 0.075 : 0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: MizanuTokens.cardRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(isHovered ? 0.10 : 0.0), lineWidth: 0.5)
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
    }

    private func barColor(for level: LowSpaceLevel) -> Color {
        switch level {
        case .critical: return MizanuTokens.criticalAccent
        case .warning: return MizanuTokens.writeAccent
        case .normal: return .accentColor
        }
    }
}

private struct WriteHistoryRowView: View {
    let alert: WriteAlert
    let viewModel: MizanuViewModel

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isDeletion: Bool {
        alert.kind == .deletion
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: MizanuTokens.spaceSM) {
                Image(nsImage: viewModel.icon(for: alert.origin))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 24, height: 24)
                    .subtleIconOutline(cornerRadius: MizanuTokens.smallIconRadius)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(alert.origin.name)
                            .font(.system(.caption, weight: .semibold))
                            .lineLimit(1)

                        rowBadge
                    }

                    if let lineage = alert.origin.lineageSummary {
                        Text("via \(lineage)")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 1) {
                    Text(isDeletion ? "−\(ByteFormatting.formatBytes(alert.primaryBytes))" : "+\(ByteFormatting.formatBytes(alert.bytesWritten))")
                        .font(.system(.caption, design: .rounded).weight(.semibold).monospacedDigit())
                        .foregroundStyle(isDeletion ? MizanuTokens.deletionAccent : Color.primary)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                    if alert.state == .active && alert.bytesPerSecond > 0 {
                        Text(ByteFormatting.formatRate(alert.bytesPerSecond))
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(isDeletion ? MizanuTokens.deletionAccent : MizanuTokens.writeAccent)
                    } else if isDeletion && alert.bytesWritten > 0 {
                        Text("Rewrote \(ByteFormatting.formatBytes(alert.bytesWritten))")
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text(alert.lastUpdatedAt, style: .relative)
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            if let source = alert.origin.sourceSummary {
                HStack(spacing: 4) {
                    Text("From:")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(source)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            HStack(spacing: 4) {
                Text(isDeletion ? "Freed:" : "To:")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isDeletion ? MizanuTokens.deletionAccent : Color.secondary)
                Text(alert.destination.displayPath)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                HStack(spacing: 2) {
                    if alert.origin.key.pid > 1 && alert.state != .completed {
                        Button {
                            viewModel.togglePauseProcess(for: alert)
                        } label: {
                            Image(systemName: alert.state == .paused ? "play.fill" : "pause.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(alert.state == .paused ? .green : MizanuTokens.writeAccent)
                        }
                        .buttonStyle(TactileIconButtonStyle(size: 22, cornerRadius: 5, tint: alert.state == .paused ? .green : MizanuTokens.writeAccent))
                        .help(alert.state == .paused ? "Resume process" : "Pause process")
                        .accessibilityLabel(alert.state == .paused ? "Resume \(alert.origin.name)" : "Pause \(alert.origin.name)")
                    }

                    if !alert.destination.primaryPath.isEmpty {
                        Button {
                            let targetPath = isDeletion && !alert.destination.directoryPath.isEmpty
                                ? alert.destination.directoryPath
                                : alert.destination.primaryPath
                            viewModel.revealInFinder(path: targetPath, preferOpenDirectory: isDeletion)
                        } label: {
                            Image(systemName: "folder")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(TactileIconButtonStyle(size: 22, cornerRadius: 5))
                        .help(isDeletion ? "Open parent folder in Finder" : "Reveal destination in Finder")
                        .accessibilityLabel(isDeletion ? "Open parent folder in Finder" : "Reveal destination in Finder")
                    }
                }
            }

            if let errorMsg = viewModel.actionError(for: alert.id) {
                Text(errorMsg)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: MizanuTokens.cardRadius, style: .continuous)
                .fill(rowBackgroundColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: MizanuTokens.cardRadius, style: .continuous)
                .strokeBorder(rowBorderColor, lineWidth: isDeletion || isHovered ? 0.75 : 0)
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
    }

    @ViewBuilder
    private var rowBadge: some View {
        if alert.state == .paused {
            HStack(spacing: 2) {
                Image(systemName: "pause.fill")
                    .font(.system(size: 7, weight: .bold))
                Text("PAUSED")
                    .font(.system(size: 8, weight: .bold))
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(MizanuTokens.writeAccent.opacity(0.18)))
            .foregroundStyle(MizanuTokens.writeAccent)
        } else if isDeletion {
            let label = alert.state == .active ? "DELETING" : "FREED"
            HStack(spacing: 2) {
                Image(systemName: alert.state == .active ? "trash.fill" : "sparkles")
                    .font(.system(size: 7, weight: .bold))
                Text(label)
                    .font(.system(size: 8, weight: .bold))
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(MizanuTokens.deletionAccent.opacity(0.18)))
            .foregroundStyle(MizanuTokens.deletionAccent)
        } else if alert.state == .active {
            Text("WRITING")
                .font(.system(size: 8, weight: .bold))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(MizanuTokens.writeAccent.opacity(0.18)))
                .foregroundStyle(MizanuTokens.writeAccent)
        } else {
            Text("WRITTEN")
                .font(.system(size: 8, weight: .bold))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(MizanuTokens.writeAccent.opacity(0.12)))
                .foregroundStyle(MizanuTokens.writeAccent)
        }
    }

    private var rowBackgroundColor: Color {
        let boost = isHovered ? 0.035 : 0.0
        if alert.state == .paused {
            return MizanuTokens.writeAccent.opacity(0.10 + boost)
        }
        if isDeletion {
            return MizanuTokens.deletionAccent.opacity((alert.state == .active ? 0.12 : 0.06) + boost)
        }
        return alert.state == .active
            ? MizanuTokens.writeAccent.opacity(0.08 + boost)
            : Color.primary.opacity(0.04 + boost)
    }

    private var rowBorderColor: Color {
        if isDeletion {
            return MizanuTokens.deletionAccent.opacity(isHovered ? 0.42 : 0.25)
        }
        return Color.primary.opacity(isHovered ? 0.10 : 0.0)
    }
}
