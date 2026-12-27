import SwiftUI
import GithubRunnerCore

struct DashboardView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                globalSwitchCard

                if let error = appState.globalSwitchError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }

                HStack(spacing: 16) {
                    statCard(
                        title: "Managed Repos",
                        value: "\(appState.managedRepositories.count)",
                        icon: "checkmark.shield.fill",
                        tint: .blue
                    )
                    statCard(
                        title: "Active Runners",
                        value: "\(appState.coordinatorSnapshot.activeSessions.count)",
                        icon: "cpu",
                        tint: .green
                    )
                    statCard(
                        title: "Architecture",
                        value: HostArchitecture.current.rawValue,
                        icon: "desktopcomputer",
                        tint: .purple
                    )
                    statCard(
                        title: "Reclaimable Disk",
                        value: StorageManager.formatBytes(appState.storageBreakdown.reclaimableSandboxesBytes),
                        icon: "internaldrive",
                        tint: .orange
                    )
                }

                activeRunnersSection
            }
            .padding(24)
        }
        .navigationTitle("Dashboard")
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await appState.refreshRepositories() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(appState.isLoadingRepos)
            }
        }
    }

    private var globalSwitchCard: some View {
        let snapshot = appState.coordinatorSnapshot
        return GroupBox {
            HStack(spacing: 16) {
                Image(systemName: snapshot.isGlobalSwitchEnabled ? "bolt.horizontal.circle.fill" : "cloud.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(snapshot.isGlobalSwitchEnabled ? .green : .secondary)

                VStack(alignment: .leading, spacing: 4) {
                    Text(snapshot.isGlobalSwitchEnabled ? "Local Mac Runner Active" : "GitHub Cloud Fallback Mode")
                        .font(.title3.weight(.semibold))
                    Text(
                        snapshot.isGlobalSwitchEnabled
                        ? "Managed repositories have LOCAL_RUNNER_ENABLED=true and ephemeral sandboxed runners listening."
                        : "Managed repositories have LOCAL_RUNNER_ENABLED=false so macOS jobs automatically run on GitHub-hosted cloud runners."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)

                    if let binary = snapshot.installedBinary {
                        Text("actions/runner v\(binary.version) (\(binary.architecture.rawValue))")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if snapshot.isTransitioning {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.trailing, 8)
                }

                Toggle(isOn: Binding(
                    get: { snapshot.isGlobalSwitchEnabled },
                    set: { newValue in
                        Task { await appState.setGlobalSwitch(newValue) }
                    }
                )) {
                    EmptyView()
                }
                .toggleStyle(.switch)
                .controlSize(.large)
                .disabled(snapshot.isTransitioning)
            }
            .padding(12)
        }
    }

    private func statCard(title: String, value: String, icon: String, tint: Color) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: icon)
                        .foregroundStyle(tint)
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(value)
                    .font(.title2.weight(.semibold).monospacedDigit())
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
        }
    }

    private var activeRunnersSection: some View {
        GroupBox("Active Ephemeral Runners") {
            let sessions = appState.coordinatorSnapshot.activeSessions
            if sessions.isEmpty {
                ContentUnavailableView(
                    "No Active Local Runners",
                    systemImage: "moon.zzz",
                    description: Text("Enable the Global Switch above to launch isolated ephemeral runners for your managed repositories.")
                )
                .frame(minHeight: 160)
            } else {
                VStack(spacing: 10) {
                    ForEach(sessions) { session in
                        HStack(spacing: 12) {
                            Image(systemName: session.state == .runningJob ? "gearshape.2.fill" : "antenna.radiowaves.left.and.right")
                                .foregroundStyle(session.state == .runningJob ? .orange : .green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(session.repositoryFullName)
                                    .font(.headline)
                                HStack(spacing: 8) {
                                    Text(session.runnerName)
                                        .font(.caption.monospaced())
                                    Text("•")
                                    Text(session.state.displayTitle)
                                        .font(.caption)
                                    if session.usingSandboxExec {
                                        Label("Seatbelt", systemImage: "lock.shield")
                                            .font(.caption2)
                                            .foregroundStyle(.blue)
                                    }
                                }
                                .foregroundStyle(.secondary)
                                if let job = session.currentJobName {
                                    Text("Job: \(job)")
                                        .font(.caption.weight(.medium))
                                }
                            }
                            Spacer()
                            Text(session.startedAt, style: .relative)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(8)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(8)
            }
        }
    }
}
