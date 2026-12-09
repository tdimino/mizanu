import MizanuCore
import SwiftUI

struct MenuBarPopoverView: View {
    let viewModel: MizanuViewModel
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    volumesSection
                    if let ejectError = viewModel.lastEjectError {
                        Text(ejectError)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    Divider()
                    writesSection
                }
                .padding(14)
            }
            .frame(maxHeight: 460)
            .fixedSize(horizontal: false, vertical: combinedWrites.isEmpty && viewModel.volumes.count <= 2)

            Divider()
            footer
        }
        .frame(width: 372)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "internaldrive.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(headerAccentColor)

            Text("Mizanu")
                .font(.system(.headline, weight: .semibold))

            statusPill

            Spacer()

            Menu {
                Button("Preview Large Write") {
                    viewModel.triggerSimulatedAlert()
                }
                Button("Preview Space Freed (Deletion)") {
                    viewModel.triggerSimulatedDeletionAlert()
                }
            } label: {
                Image(systemName: "bell.badge")
                    .font(.system(size: 12))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Preview ≥ \(ByteFormatting.formatBytes(viewModel.settings.thresholdBytes)) write or deletion popup")

            Button {
                onOpenSettings()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .help("Settings")
            .accessibilityLabel("Open Mizanu Settings")

            Button {
                onQuit()
            } label: {
                Image(systemName: "power")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .help("Quit Mizanu")
            .accessibilityLabel("Quit Mizanu")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var statusPill: some View {
        Button {
            viewModel.toggleMonitoring()
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(viewModel.settings.monitoringEnabled ? Color.green : Color.secondary)
                    .frame(width: 6, height: 6)
                Text(viewModel.settings.monitoringEnabled ? "Watching" : "Paused")
                    .font(.system(size: 10, weight: .medium))
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .help("Toggle disk activity monitoring")
    }

    private var headerAccentColor: Color {
        guard let vol = viewModel.primaryVolume else { return .accentColor }
        switch vol.lowSpaceLevel(
            warningPercent: viewModel.settings.lowSpaceWarningPercent,
            criticalPercent: viewModel.settings.lowSpaceCriticalPercent
        ) {
        case .critical: return .red
        case .warning: return .orange
        case .normal: return .accentColor
        }
    }

    private var volumesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("STORAGE")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .tracking(0.6)
                Spacer()
                Button("Refresh") {
                    viewModel.refreshVolumesAsync()
                }
                .buttonStyle(.plain)
                .font(.caption2)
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
        VStack(alignment: .leading, spacing: 8) {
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
                    .buttonStyle(.plain)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            }

            let combined = combinedWrites
            if combined.isEmpty {
                VStack(spacing: 4) {
                    Text("No writes or deletions over \(ByteFormatting.formatBytes(viewModel.settings.thresholdBytes)) yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("A popup will appear automatically—orange for large writes, teal for deletions & space freed.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(
                    RoundedRectangle(cornerRadius: 8)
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

            Text("Mode: \(viewModel.settings.popupMode.rawValue)")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

private struct VolumeRowView: View {
    let volume: VolumeInfo
    let viewModel: MizanuViewModel

    var body: some View {
        let level = volume.lowSpaceLevel(
            warningPercent: viewModel.settings.lowSpaceWarningPercent,
            criticalPercent: viewModel.settings.lowSpaceCriticalPercent
        )

        HStack(alignment: .center, spacing: 8) {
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
                }

                // Segmented Storage Bar: Used | Purgeable | Strictly Free
                GeometryReader { geo in
                    let totalW = geo.size.width
                    let usedW = max(0, min(totalW, totalW * volume.usedFraction))
                    let purgeW = max(0, min(totalW - usedW, totalW * volume.purgeableFraction))

                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.primary.opacity(0.10))

                        HStack(spacing: 0) {
                            Rectangle()
                                .fill(barColor(for: level))
                                .frame(width: usedW)
                            if purgeW > 1 {
                                Rectangle()
                                    .fill(Color.cyan.opacity(0.45))
                                    .frame(width: purgeW)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }
                .frame(height: 7)

                HStack(spacing: 8) {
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
                viewModel.revealInFinder(path: volume.mountPoint)
            }

            if !volume.isInternal && volume.mountPoint != "/" {
                Button {
                    viewModel.ejectVolume(volume)
                } label: {
                    Image(systemName: "eject.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.primary.opacity(0.06)))
                }
                .buttonStyle(.plain)
                .help("Eject \(volume.name)")
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private func barColor(for level: LowSpaceLevel) -> Color {
        switch level {
        case .critical: return .red
        case .warning: return .orange
        case .normal: return .accentColor
        }
    }
}

private struct WriteHistoryRowView: View {
    let alert: WriteAlert
    let viewModel: MizanuViewModel

    private var isDeletion: Bool {
        alert.kind == .deletion
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(nsImage: viewModel.icon(for: alert.origin))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 5))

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
                        .foregroundStyle(isDeletion ? Color.teal : Color.primary)
                    if alert.state == .active && alert.bytesPerSecond > 0 {
                        Text(ByteFormatting.formatRate(alert.bytesPerSecond))
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(isDeletion ? Color.teal : Color.orange)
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
                    .foregroundStyle(isDeletion ? Color.teal : Color.secondary)
                Text(alert.destination.displayPath)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                if alert.origin.key.pid > 1 && alert.state != .completed {
                    Button {
                        viewModel.togglePauseProcess(for: alert)
                    } label: {
                        Image(systemName: alert.state == .paused ? "play.fill" : "pause.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(alert.state == .paused ? .green : .orange)
                    }
                    .buttonStyle(.plain)
                    .help(alert.state == .paused ? "Resume process" : "Pause process")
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
                    }
                    .buttonStyle(.plain)
                    .help(isDeletion ? "Open parent folder in Finder" : "Reveal destination in Finder")
                }
            }

            if let errorMsg = viewModel.actionError(for: alert.id) {
                Text(errorMsg)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(rowBackgroundColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(isDeletion ? Color.teal.opacity(0.25) : Color.clear, lineWidth: 1)
        )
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
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.orange.opacity(0.20)))
            .foregroundStyle(.orange)
        } else if isDeletion {
            let label = alert.state == .active ? "DELETING" : "FREED"
            HStack(spacing: 2) {
                Image(systemName: alert.state == .active ? "trash.fill" : "sparkles")
                    .font(.system(size: 7, weight: .bold))
                Text(label)
                    .font(.system(size: 8, weight: .bold))
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.teal.opacity(0.20)))
            .foregroundStyle(.teal)
        } else if alert.state == .active {
            Text("WRITING")
                .font(.system(size: 8, weight: .bold))
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.orange.opacity(0.20)))
                .foregroundStyle(.orange)
        } else {
            Text("WRITTEN")
                .font(.system(size: 8, weight: .bold))
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.orange.opacity(0.12)))
                .foregroundStyle(.orange)
        }
    }

    private var rowBackgroundColor: Color {
        if alert.state == .paused {
            return Color.orange.opacity(0.10)
        }
        if isDeletion {
            return alert.state == .active ? Color.teal.opacity(0.12) : Color.teal.opacity(0.06)
        }
        return alert.state == .active ? Color.orange.opacity(0.08) : Color.primary.opacity(0.04)
    }
}
