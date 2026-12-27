import AppKit
import SwiftUI
import GithubRunnerCore

struct MenuBarView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: appState.coordinatorSnapshot.isGlobalSwitchEnabled ? "bolt.horizontal.circle.fill" : "cloud.fill")
                    .foregroundStyle(appState.coordinatorSnapshot.isGlobalSwitchEnabled ? .green : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("GithubRunner")
                        .font(.headline)
                    Text(statusSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if appState.isAuthenticated {
                    Toggle("", isOn: Binding(
                        get: { appState.coordinatorSnapshot.isGlobalSwitchEnabled },
                        set: { enabled in
                            Task { await appState.setGlobalSwitch(enabled) }
                        }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(appState.coordinatorSnapshot.isTransitioning)
                }
            }

            Divider()

            if !appState.coordinatorSnapshot.activeSessions.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Active Runners")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(appState.coordinatorSnapshot.activeSessions) { session in
                        HStack {
                            Circle()
                                .fill(session.state == .runningJob ? .orange : .green)
                                .frame(width: 7, height: 7)
                            Text(session.repositoryFullName)
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                            Text(session.currentJobName ?? session.state.displayTitle)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Divider()
            }

            HStack {
                Text("Reclaimable Disk:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(StorageManager.formatBytes(appState.storageBreakdown.reclaimableSandboxesBytes))
                    .font(.caption.monospacedDigit())
            }

            Button {
                appState.runSafeCleanup()
            } label: {
                Label("Quick Cleanup", systemImage: "sparkles")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderless)
            .disabled(appState.storageBreakdown.reclaimableSandboxesBytes == 0)

            Divider()

            Button {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "main")
            } label: {
                Label("Open GithubRunner Window", systemImage: "macwindow")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderless)

            Button {
                NSApp.terminate(nil)
            } label: {
                Label("Quit (Fallback to Cloud)", systemImage: "power")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 280)
    }

    private var statusSubtitle: String {
        if !appState.isAuthenticated {
            return "Not Connected"
        }
        if appState.coordinatorSnapshot.isTransitioning {
            return "Switching..."
        }
        if appState.coordinatorSnapshot.isGlobalSwitchEnabled {
            return "Local-First Active (\(appState.managedRepositories.count) repos)"
        }
        return "Cloud Fallback Active"
    }
}
