import SwiftUI
import GithubRunnerCore

struct DashboardView: View {
    @EnvironmentObject private var appState: AppState

    private let metricColumns = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                heroControlCard

                if let error = appState.globalSwitchError {
                    InlineBanner(
                        message: error,
                        systemImage: "exclamationmark.triangle.fill",
                        tint: .red
                    )
                }

                summaryMetricsStrip

                activeRunnersSection
            }
            .padding(24)
        }
        .background(AppSurface.windowBackground)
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

    private var heroControlCard: some View {
        let snapshot = appState.coordinatorSnapshot
        let isEnabled = snapshot.isGlobalSwitchEnabled
        let tint: Color = snapshot.isTransitioning ? .orange : (isEnabled ? .green : .secondary)

        return SurfaceCard(padding: 18) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 14) {
                    IconBadge(
                        systemImage: isEnabled ? "bolt.horizontal.circle.fill" : "cloud.fill",
                        tint: isEnabled ? .green : .indigo,
                        size: 46,
                        iconSize: 22
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(isEnabled ? "Local Mac Runner Active" : "GitHub Cloud Fallback")
                                .font(.title3.weight(.semibold))
                                .lineLimit(1)

                            StatusPill(
                                title: snapshot.isTransitioning ? "Switching..." : (isEnabled ? "Active" : "Standby"),
                                showDot: true,
                                tint: tint
                            )
                        }

                        Text(
                            isEnabled
                            ? "Managed repos have LOCAL_RUNNER_ENABLED=true with isolated ephemeral runners listening."
                            : "Managed repos have LOCAL_RUNNER_ENABLED=false so macOS workflows run on GitHub-hosted cloud runners."
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 12)

                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 18, height: 18)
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
                        .labelsHidden()
                        .disabled(snapshot.isTransitioning)
                    }
                }

                Divider()

                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        Image(systemName: "cpu")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(
                            snapshot.installedBinary.map { "actions/runner v\($0.version) (\($0.architecture.rawValue))" }
                            ?? "actions/runner (\(HostArchitecture.current.rawValue)) downloads on first activation"
                        )
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 8) {
                        Button {
                            Task { await appState.refreshRepositories() }
                        } label: {
                            Label("Sync Repos", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(appState.isLoadingRepos)

                        Button {
                            appState.runSafeCleanup(clearLogs: false)
                        } label: {
                            Label("Clean Disk", systemImage: "sparkles")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(appState.storageBreakdown.reclaimableSandboxesBytes == 0)
                    }
                }
            }
        }
    }

    private var summaryMetricsStrip: some View {
        let sessions = appState.coordinatorSnapshot.activeSessions
        let runningJobs = sessions.filter { $0.state == .runningJob }.count
        let listeningCount = sessions.filter { $0.state == .listening }.count

        return LazyVGrid(columns: metricColumns, spacing: 14) {
            MetricTile(
                title: "Managed Repos",
                value: "\(appState.managedRepositories.count)",
                subtitle: "\(appState.repoStates.count) total discovered",
                systemImage: "checkmark.shield.fill",
                tint: .blue
            )

            MetricTile(
                title: "Active Jobs",
                value: "\(runningJobs)",
                subtitle: sessions.isEmpty
                    ? "No runners listening"
                    : "\(listeningCount) listening • \(sessions.count) total",
                systemImage: "bolt.fill",
                tint: runningJobs > 0 ? .orange : .green
            )

            MetricTile(
                title: "Reclaimable Space",
                value: StorageManager.formatBytes(appState.storageBreakdown.reclaimableSandboxesBytes),
                subtitle: "\(StorageManager.formatBytes(appState.storageBreakdown.totalBytes)) total used",
                systemImage: "internaldrive",
                tint: .indigo
            )
        }
    }

    private var activeRunnersSection: some View {
        let sessions = appState.coordinatorSnapshot.activeSessions

        return VStack(alignment: .leading, spacing: 10) {
            SectionHeader(
                "Active Ephemeral Runners",
                subtitle: "Each job runs in an isolated sandbox and recycles cleanly upon completion."
            ) {
                if !sessions.isEmpty {
                    StatusPill(
                        title: "\(sessions.count) online",
                        showDot: true,
                        tint: .green
                    )
                }
            }

            SurfaceCard(padding: sessions.isEmpty ? 20 : 0) {
                if sessions.isEmpty {
                    ContentUnavailableView(
                        "No Active Local Runners",
                        systemImage: "moon.zzz",
                        description: Text("Enable the Local Mac Runner switch above to launch isolated ephemeral runners for your managed repositories.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 170)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(sessions.enumerated()), id: \.element.id) { index, session in
                            if index > 0 {
                                Divider()
                                    .padding(.leading, 54)
                            }
                            runnerSessionRow(session)
                        }
                    }
                }
            }
        }
    }

    private func runnerSessionRow(_ session: ActiveRunnerSession) -> some View {
        let isRunning = session.state == .runningJob
        let stateTint: Color = {
            switch session.state {
            case .runningJob: return .orange
            case .listening: return .green
            case .failed: return .red
            case .preparing, .registering, .cleaningUp, .stopping: return .blue
            case .stopped: return .secondary
            }
        }()

        return HStack(spacing: 12) {
            IconBadge(
                systemImage: isRunning ? "gearshape.2.fill" : "antenna.radiowaves.left.and.right",
                tint: stateTint,
                size: 32,
                iconSize: 14
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(session.repositoryFullName)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    StatusPill(
                        title: session.state.displayTitle,
                        showDot: true,
                        tint: stateTint
                    )

                    if session.usingSandboxExec {
                        StatusPill(
                            title: "Seatbelt",
                            systemImage: "lock.shield",
                            tint: .blue
                        )
                    }
                }

                HStack(spacing: 6) {
                    Text(session.runnerName)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text("•")
                        .font(.caption)
                        .foregroundStyle(.tertiary)

                    Text(session.currentJobName.map { "Job: \($0)" } ?? "Waiting for matching macOS job...")
                        .font(.caption.weight(session.currentJobName == nil ? .regular : .medium))
                        .foregroundStyle(session.currentJobName == nil ? Color.secondary : Color.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: 10)

            Text(session.startedAt, style: .relative)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(minWidth: 92, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}
