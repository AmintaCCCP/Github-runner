import AppKit
import SwiftUI
import GithubRunnerCore

struct MenuBarView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let snapshot = appState.coordinatorSnapshot
        let sessions = snapshot.activeSessions

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                IconBadge(
                    systemImage: snapshot.isGlobalSwitchEnabled ? "bolt.horizontal.circle.fill" : "cloud.fill",
                    tint: snapshot.isGlobalSwitchEnabled ? .green : .indigo,
                    size: 34,
                    iconSize: 16
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text("GithubRunner")
                        .font(.headline)
                        .lineLimit(1)
                    Text(statusSubtitle)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(snapshot.isGlobalSwitchEnabled ? Color.green : Color.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                if appState.isAuthenticated {
                    Toggle("", isOn: Binding(
                        get: { snapshot.isGlobalSwitchEnabled },
                        set: { enabled in
                            Task { await appState.setGlobalSwitch(enabled) }
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .disabled(snapshot.isTransitioning)
                }
            }

            Divider()

            if !sessions.isEmpty {
                let listHeight = min(CGFloat(sessions.count) * 26, 120)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Active Runners")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(sessions.count)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(sessions) { session in
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(session.state == .runningJob ? Color.orange : Color.green)
                                        .frame(width: 7, height: 7)
                                    Text(session.repositoryFullName)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 6)
                                    Text(session.currentJobName ?? session.state.displayTitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .frame(maxWidth: 118, alignment: .trailing)
                                }
                                .frame(height: 22)
                            }
                        }
                    }
                    .frame(height: listHeight)
                }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "moon.zzz")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(appState.isAuthenticated ? "No local runners active (cloud fallback)" : "Sign in to enable local runners")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.vertical, 2)
            }

            Divider()

            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "internaldrive")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Reclaimable Disk")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(StorageManager.formatBytes(appState.storageBreakdown.reclaimableSandboxesBytes))
                    .font(.caption.weight(.medium).monospacedDigit())
                    .lineLimit(1)

                Button {
                    appState.runSafeCleanup()
                } label: {
                    Text("Clean")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(appState.storageBreakdown.reclaimableSandboxesBytes == 0)
            }

            Divider()

            HStack(spacing: 8) {
                Button {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "main")
                } label: {
                    Label("Open Window", systemImage: "macwindow")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    NSApp.terminate(nil)
                } label: {
                    Label("Quit", systemImage: "power")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Quit GithubRunner and fall back to GitHub cloud runners")
            }
        }
        .padding(14)
        .frame(width: 320)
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
