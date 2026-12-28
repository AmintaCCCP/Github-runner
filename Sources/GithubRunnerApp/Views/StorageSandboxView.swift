import AppKit
import SwiftUI
import GithubRunnerCore

struct StorageSandboxView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showSeatbeltPreview = false

    private let breakdownColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                storageOverviewCard

                if let cleanup = appState.lastCleanupResult {
                    InlineBanner(
                        message: "Reclaimed \(StorageManager.formatBytes(cleanup.reclaimedBytes)) across \(cleanup.removedSandboxIDs.count) sandbox(es). Active jobs untouched (\(cleanup.skippedActiveSandboxIDs.count)).",
                        systemImage: "sparkles",
                        tint: .green
                    )
                }

                sandboxesListSection

                finderAutomationCard

                seatbeltProfileSection
            }
            .padding(24)
        }
        .background(AppSurface.windowBackground)
        .transaction { $0.animation = nil }
        .navigationTitle("Storage & Sandbox")
        .toolbar {
            ToolbarItem {
                Button {
                    appState.refreshStorage()
                    appState.refreshFinderAutomationStatus()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
            ToolbarItem {
                Button {
                    appState.runSafeCleanup(clearLogs: false)
                } label: {
                    Label("Clean Up Reclaimable Space", systemImage: "trash")
                }
                .buttonStyle(.borderedProminent)
                .disabled(appState.storageBreakdown.reclaimableSandboxesBytes == 0)
            }
        }
        .onAppear {
            appState.refreshStorage()
            appState.refreshFinderAutomationStatus()
        }
    }

    private var storageOverviewCard: some View {
        let breakdown = appState.storageBreakdown
        let total = max(breakdown.totalBytes, 1)

        return SurfaceCard(padding: 18) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Local Runner Disk Usage")
                            .font(.headline)
                        Text("Cached binaries, isolated per-run sandboxes, and activity logs.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(appState.storageBasePath)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Text(StorageManager.formatBytes(breakdown.totalBytes))
                        .font(.title2.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                }

                GeometryReader { geo in
                    let width = max(geo.size.width, 1)
                    let segments: [(Int64, Color)] = [
                        (breakdown.runnerBinariesBytes, .blue),
                        (breakdown.activeSandboxesBytes, .green),
                        (breakdown.reclaimableSandboxesBytes, .orange),
                        (breakdown.logsBytes, .purple)
                    ]

                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color(nsColor: .quaternaryLabelColor).opacity(0.35))

                        if breakdown.totalBytes > 0 {
                            HStack(spacing: 2) {
                                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                                    if segment.0 > 0 {
                                        let segWidth = max(width * (Double(segment.0) / Double(total)), 6)
                                        Rectangle()
                                            .fill(segment.1)
                                            .frame(width: segWidth)
                                    }
                                }
                            }
                            .clipShape(Capsule())
                        }
                    }
                }
                .frame(height: 12)

                LazyVGrid(columns: breakdownColumns, spacing: 10) {
                    categoryBreakdownTile(
                        title: "actions/runner Binaries",
                        subtitle: "Cached release archive",
                        bytes: breakdown.runnerBinariesBytes,
                        tint: .blue
                    )
                    categoryBreakdownTile(
                        title: "Active Sandboxes",
                        subtitle: "Protected while running",
                        bytes: breakdown.activeSandboxesBytes,
                        tint: .green
                    )
                    categoryBreakdownTile(
                        title: "Reclaimable Sandboxes",
                        subtitle: "Safe to delete anytime",
                        bytes: breakdown.reclaimableSandboxesBytes,
                        tint: .orange
                    )
                    categoryBreakdownTile(
                        title: "Activity Logs",
                        subtitle: "Diagnostic output",
                        bytes: breakdown.logsBytes,
                        tint: .purple
                    )
                }

                if breakdown.reclaimableSandboxesBytes > 0 {
                    Divider()
                    HStack {
                        Text("\(StorageManager.formatBytes(breakdown.reclaimableSandboxesBytes)) can be safely reclaimed without interrupting running jobs.")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            appState.runSafeCleanup(clearLogs: false)
                        } label: {
                            Label("Reclaim Now", systemImage: "sparkles")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private func categoryBreakdownTile(title: String, subtitle: String, bytes: Int64, tint: Color) -> some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(tint)
                .frame(width: 4, height: 30)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Text(StorageManager.formatBytes(bytes))
                .font(.callout.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(minWidth: 72, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(AppSurface.windowBackground.opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(AppSurface.border.opacity(0.45), lineWidth: 0.75)
        )
    }

    private var sandboxesListSection: some View {
        let sandboxes = appState.storageBreakdown.sandboxes

        return VStack(alignment: .leading, spacing: 10) {
            SectionHeader(
                "Per-Run Ephemeral Sandboxes",
                subtitle: "Work directories, temporary files, SwiftPM/Clang caches, and DerivedData."
            ) {
                if !sandboxes.isEmpty {
                    StatusPill(
                        title: "\(sandboxes.count) on disk",
                        tint: .secondary
                    )
                }
            }

            SurfaceCard(padding: sandboxes.isEmpty ? 20 : 0) {
                if sandboxes.isEmpty {
                    ContentUnavailableView(
                        "No Sandboxes on Disk",
                        systemImage: "checkmark.seal",
                        description: Text("All ephemeral run directories have been cleaned up.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 140)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(sandboxes.enumerated()), id: \.element.id) { index, sandbox in
                            if index > 0 {
                                Divider()
                                    .padding(.leading, 48)
                            }
                            HStack(spacing: 12) {
                                IconBadge(
                                    systemImage: sandbox.isActive ? "lock.fill" : "folder.fill",
                                    tint: sandbox.isActive ? .green : .orange,
                                    size: 28,
                                    iconSize: 12
                                )

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(sandbox.runID)
                                        .font(.callout.monospaced().weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text(sandbox.url.path)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }

                                Spacer(minLength: 8)

                                StatusPill(
                                    title: sandbox.isActive ? "Protected" : "Reclaimable",
                                    showDot: sandbox.isActive,
                                    tint: sandbox.isActive ? .green : .orange
                                )

                                Text(StorageManager.formatBytes(sandbox.sizeBytes))
                                    .font(.callout.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .frame(minWidth: 76, alignment: .trailing)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                        }
                    }
                }
            }
        }
    }

    private var finderAutomationCard: some View {
        let status = appState.finderAutomationStatus
        let tint: Color = {
            switch status {
            case .granted: return .green
            case .notRequested: return .orange
            case .denied: return .red
            case .unknown, .unavailable: return .secondary
            }
        }()

        return SurfaceCard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "applescript")
                        .foregroundStyle(tint)
                    Text("Finder Automation (DMG Packaging)")
                        .font(.headline)
                    Spacer()
                    StatusPill(
                        title: status.label,
                        showDot: status.isGranted,
                        tint: tint
                    )
                }

                Text(status.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !status.isGranted {
                    HStack(spacing: 10) {
                        Button {
                            appState.requestFinderAutomationPermission()
                        } label: {
                            if appState.isRequestingFinderAutomation {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Text("Request Permission")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(appState.isRequestingFinderAutomation)

                        Button("Open Privacy & Security → Automation") {
                            appState.openAutomationPrivacySettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private var seatbeltProfileSection: some View {
        SurfaceCard(padding: 14) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .foregroundStyle(appState.settings.useSandboxExec ? .blue : .secondary)
                    Toggle("Seatbelt Sandbox (`sandbox-exec`)", isOn: $appState.settings.useSandboxExec)
                        .font(.headline)
                    Spacer()
                    StatusPill(
                        title: appState.settings.useSandboxExec ? "Enabled" : "Off (Default)",
                        tint: appState.settings.useSandboxExec ? .blue : .secondary
                    )
                }

                Text("Per-run directory & cache isolation (HOME, TMPDIR, work, and tool caches) is always active. Enabling optional Seatbelt (`sandbox-exec`) blocks `osascript` / Finder AppleEvents used by `create-dmg` and Tauri `bundle_dmg.sh`.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()

                DisclosureGroup(isExpanded: $showSeatbeltPreview) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("When enabled, uses a permissive blacklist protecting ~/.ssh, ~/.gnupg, ~/.aws, ~/.kube, ~/Desktop, ~/Documents, ~/Downloads, ~/Pictures, ~/Movies, ~/Music, and core OS directories.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(appState.sampleSeatbeltProfile, forType: .string)
                            } label: {
                                Label("Copy Profile", systemImage: "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        ScrollView {
                            Text(appState.sampleSeatbeltProfile)
                                .font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .textSelection(.enabled)
                        }
                        .frame(height: 210)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(AppSurface.consoleBackground)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(AppSurface.border.opacity(0.6), lineWidth: 1)
                        )
                    }
                    .padding(.top, 10)
                } label: {
                    Text("Seatbelt (`sandbox-exec`) Profile Preview")
                        .font(.subheadline.weight(.medium))
                }
            }
        }
    }
}
