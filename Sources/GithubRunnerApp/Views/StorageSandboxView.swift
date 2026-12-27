import SwiftUI
import GithubRunnerCore

struct StorageSandboxView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showSeatbeltPreview = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                storageOverviewCard

                if let cleanup = appState.lastCleanupResult {
                    HStack {
                        Image(systemName: "sparkles")
                            .foregroundStyle(.green)
                        Text("Reclaimed \(StorageManager.formatBytes(cleanup.reclaimedBytes)) across \(cleanup.removedSandboxIDs.count) sandbox(es). Active jobs untouched (\(cleanup.skippedActiveSandboxIDs.count)).")
                            .font(.callout.monospacedDigit())
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.green.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }

                sandboxesListCard

                DisclosureGroup("Seatbelt (sandbox-exec) Profile Preview", isExpanded: $showSeatbeltPreview) {
                    ScrollView {
                        Text(appState.sampleSeatbeltProfile)
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(height: 200)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(24)
        }
        .transaction { $0.animation = nil }
        .navigationTitle("Storage & Sandbox")
        .toolbar {
            ToolbarItem {
                Button {
                    appState.refreshStorage()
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
        }
    }

    private var storageOverviewCard: some View {
        let breakdown = appState.storageBreakdown
        return GroupBox("Disk Space Breakdown") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Total Local Runner Storage")
                        .font(.headline)
                    Spacer()
                    Text(StorageManager.formatBytes(breakdown.totalBytes))
                        .font(.title3.weight(.semibold).monospacedDigit())
                }

                Divider()

                breakdownRow(title: "actions/runner Binaries", bytes: breakdown.runnerBinariesBytes, color: .blue)
                breakdownRow(title: "Active Sandboxes (Protected)", bytes: breakdown.activeSandboxesBytes, color: .green)
                breakdownRow(title: "Reclaimable Sandboxes & Caches", bytes: breakdown.reclaimableSandboxesBytes, color: .orange)
                breakdownRow(title: "Logs", bytes: breakdown.logsBytes, color: .purple)
            }
            .padding(8)
        }
    }

    private func breakdownRow(title: String, bytes: Int64, color: Color) -> some View {
        let total = max(appState.storageBreakdown.totalBytes, 1)
        let fraction = min(max(Double(bytes) / Double(total), 0), 1)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
                Text(title)
                    .font(.callout)
                Spacer()
                Text(StorageManager.formatBytes(bytes))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(minWidth: 72, alignment: .trailing)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(.quaternary)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(color)
                        .frame(width: geo.size.width * fraction)
                }
            }
            .frame(height: 6)
        }
    }

    private var sandboxesListCard: some View {
        GroupBox("Per-Run Ephemeral Sandboxes") {
            let sandboxes = appState.storageBreakdown.sandboxes
            if sandboxes.isEmpty {
                ContentUnavailableView(
                    "No Sandboxes on Disk",
                    systemImage: "checkmark.seal",
                    description: Text("All ephemeral run directories have been cleaned up.")
                )
                .frame(minHeight: 140)
            } else {
                VStack(spacing: 8) {
                    ForEach(sandboxes) { sandbox in
                        HStack {
                            Image(systemName: sandbox.isActive ? "lock.fill" : "folder")
                                .foregroundStyle(sandbox.isActive ? .green : .secondary)
                                .frame(width: 18, height: 18, alignment: .center)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sandbox.runID)
                                    .font(.body.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(sandbox.isActive ? "Active Job (Protected)" : "Reclaimable")
                                    .font(.caption)
                                    .foregroundStyle(sandbox.isActive ? .green : .orange)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text(StorageManager.formatBytes(sandbox.sizeBytes))
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .frame(minWidth: 72, alignment: .trailing)
                        }
                        .padding(6)
                    }
                }
                .padding(6)
            }
        }
    }
}
