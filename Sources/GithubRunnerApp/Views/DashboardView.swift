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
        .transaction { $0.animation = nil }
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
                    .frame(width: 44, height: 44, alignment: .center)

                VStack(alignment: .leading, spacing: 4) {
                    Text(snapshot.isGlobalSwitchEnabled ? "Local Mac Runner Active" : "GitHub Cloud Fallback Mode")
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                    Text(
                        snapshot.isGlobalSwitchEnabled
                        ? "Managed repositories have LOCAL_RUNNER_ENABLED=true and ephemeral sandboxed runners listening."
                        : "Managed repositories have LOCAL_RUNNER_ENABLED=false so macOS jobs automatically run on GitHub-hosted cloud runners."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                    Text(
                        snapshot.installedBinary.map { "actions/runner v\($0.version) (\($0.architecture.rawValue))" }
                        ?? "actions/runner binary downloads automatically on first activation"
                    )
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }

                Spacer()

                ProgressView()
                    .controlSize(.small)
                    .frame(width: 20, height: 20)
                    .opacity(snapshot.isTransitioning ? 1 : 0)
                    .accessibilityHidden(!snapshot.isTransitioning)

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
                        .frame(width: 16, height: 16, alignment: .center)
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(value)
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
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
                                .frame(width: 22, height: 22, alignment: .center)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(session.repositoryFullName)
                                    .font(.headline)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                HStack(spacing: 8) {
                                    Text(session.runnerName)
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text("•")
                                    Text(session.state.displayTitle)
                                        .font(.caption)
                                        .lineLimit(1)
                                    if session.usingSandboxExec {
                                        Label("Seatbelt", systemImage: "lock.shield")
                                            .font(.caption2)
                                            .foregroundStyle(.blue)
                                            .lineLimit(1)
                                            .fixedSize()
                                    }
                                }
                                .foregroundStyle(.secondary)
                                Text(session.currentJobName.map { "Job: \($0)" } ?? "Waiting for matching macOS job...")
                                    .font(.caption.weight(session.currentJobName == nil ? .regular : .medium))
                                    .foregroundStyle(session.currentJobName == nil ? Color.secondary : Color.primary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            Spacer(minLength: 8)
                            Text(session.startedAt, style: .relative)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .frame(minWidth: 92, alignment: .trailing)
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
