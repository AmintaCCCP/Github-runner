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
                    .frame(width: 20, height: 20, alignment: .center)
                VStack(alignment: .leading, spacing: 1) {
                    Text("GithubRunner")
                        .font(.headline)
                        .lineLimit(1)
                    Text(statusSubtitle)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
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
                let sessions = appState.coordinatorSnapshot.activeSessions
                let listHeight = min(CGFloat(sessions.count) * 22, 110)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Active Runners")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(sessions) { session in
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(session.state == .runningJob ? .orange : .green)
                                        .frame(width: 7, height: 7)
                                    Text(session.repositoryFullName)
                                        .font(.caption)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 6)
                                    Text(session.currentJobName ?? session.state.displayTitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .frame(maxWidth: 110, alignment: .trailing)
                                }
                                .frame(height: 18)
                            }
                        }
                    }
                    .frame(height: listHeight)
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
                    .lineLimit(1)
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
        .transaction { $0.animation = nil }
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
