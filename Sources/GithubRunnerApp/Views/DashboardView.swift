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

                if let pausedReason = appState.autoPausedReason {
                    InlineBanner(
                        message: pausedReason,
                        systemImage: "battery.25percent",
                        tint: .orange,
                        actionTitle: appState.managedRepositories.isEmpty ? nil : "立即恢复",
                        actionDisabled: appState.coordinatorSnapshot.isTransitioning,
                        onAction: {
                            Task { await appState.setGlobalSwitch(true) }
                        }
                    )
                }

                if let error = appState.globalSwitchError {
                    let hasNoManaged = appState.managedRepositories.isEmpty
                    InlineBanner(
                        message: error,
                        systemImage: "exclamationmark.triangle.fill",
                        tint: .red,
                        actionTitle: hasNoManaged ? "前往仓库接管" : "重试",
                        actionDisabled: !hasNoManaged && appState.coordinatorSnapshot.isTransitioning,
                        onAction: {
                            if hasNoManaged {
                                appState.navigateToRepositories(filter: .macOS)
                            } else {
                                Task { await appState.setGlobalSwitch(true) }
                            }
                        },
                        details: appState.globalSwitchErrorDetails,
                        onDismiss: {
                            appState.globalSwitchError = nil
                            appState.globalSwitchErrorDetails = []
                        }
                    )
                }

                summaryMetricsStrip

                activeRunnersSection
            }
            .padding(24)
        }
        .background(AppSurface.windowBackground)
        .transaction { $0.animation = nil }
        .navigationTitle("仪表盘")
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await appState.refreshRepositories() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .disabled(appState.isLoadingRepos)
            }
        }
    }

    private var heroControlCard: some View {
        let snapshot = appState.coordinatorSnapshot
        let isEnabled = snapshot.isGlobalSwitchEnabled
        let hasManagedRepos = !appState.managedRepositories.isEmpty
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
                            Text(isEnabled ? "本地 Mac 运行器已开启" : (hasManagedRepos ? "GitHub 云端回退模式" : "等待接管首个工作流"))
                                .font(.title3.weight(.semibold))
                                .lineLimit(1)

                            StatusPill(
                                title: snapshot.isTransitioning ? "切换中…" : (isEnabled ? "运行中" : (hasManagedRepos ? "待机" : "待配置")),
                                showDot: true,
                                tint: tint
                            )

                            if appState.isPreventingSleep {
                                StatusPill(
                                    title: "防休眠中",
                                    systemImage: "bolt.shield.fill",
                                    tint: .orange
                                )
                            }
                        }

                        Text(heroSubtitle(isEnabled: isEnabled, hasManagedRepos: hasManagedRepos))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .help("本地开关会自动同步各已接管仓库的 \(AppSettings.actionsVariableName) 路由变量。")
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
                            Text("本地 Mac 运行器")
                        }
                        .toggleStyle(.switch)
                        .controlSize(.large)
                        .labelsHidden()
                        .accessibilityLabel("本地 Mac 运行器开关")
                        .disabled(snapshot.isTransitioning || (!isEnabled && !hasManagedRepos))
                        .help(hasManagedRepos ? "切换本地 Mac 运行器与 GitHub 云端回退模式" : "请先前往“仓库”页面接管并合并至少一个 macOS 工作流 PR")
                    }
                }

                Divider()

                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        Image(systemName: "cpu")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(
                            snapshot.installedBinary.map { "运行器组件 v\($0.version)（\($0.architecture.rawValue)）" }
                            ?? "运行器组件（\(HostArchitecture.current.rawValue)）将在首次开启时自动下载"
                        )
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    }

                    Spacer(minLength: 8)

                    Button {
                        appState.runSafeCleanup(clearLogs: false)
                    } label: {
                        if appState.isCleaningStorage {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("清理中…")
                            }
                        } else {
                            Label("清理磁盘", systemImage: "sparkles")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appState.isCleaningStorage || appState.storageBreakdown.reclaimableSandboxesBytes == 0)
                }
            }
        }
    }

    private func heroSubtitle(isEnabled: Bool, hasManagedRepos: Bool) -> String {
        if isEnabled {
            return "已接管仓库已切换为本地优先路由，独立临时沙箱运行器正在监听 macOS 构建任务。"
        }
        if !hasManagedRepos {
            return "尚未检测到已接管的 macOS 工作流，请先前往“仓库”页面发起接管 PR 并合并后再开启本地运行器。"
        }
        return "已接管仓库当前处于云端回退模式，macOS 工作流将自动由 GitHub 托管云端运行器执行。"
    }

    private var summaryMetricsStrip: some View {
        let sessions = appState.coordinatorSnapshot.activeSessions
        let runningJobs = sessions.filter { $0.state == .runningJob }.count
        let listeningCount = sessions.filter { $0.state == .listening }.count

        return LazyVGrid(columns: metricColumns, spacing: 14) {
            MetricTile(
                title: "已接管仓库",
                value: "\(appState.managedRepositories.count)",
                subtitle: "已发现 \(appState.repoStates.count) 个仓库",
                systemImage: "checkmark.shield.fill",
                tint: .blue
            )

            MetricTile(
                title: "活跃作业",
                value: "\(runningJobs)",
                subtitle: sessions.isEmpty
                    ? "暂无监听中的运行器"
                    : "\(listeningCount) 个监听中 • 共 \(sessions.count) 个会话",
                systemImage: "bolt.fill",
                tint: runningJobs > 0 ? .orange : .green
            )

            MetricTile(
                title: "可回收空间",
                value: StorageManager.formatBytes(appState.storageBreakdown.reclaimableSandboxesBytes),
                subtitle: "总计占用 \(StorageManager.formatBytes(appState.storageBreakdown.totalBytes))",
                systemImage: "internaldrive",
                tint: .indigo
            )
        }
    }

    private var activeRunnersSection: some View {
        let sessions = appState.coordinatorSnapshot.activeSessions

        return VStack(alignment: .leading, spacing: 10) {
            SectionHeader(
                "活跃临时运行器",
                subtitle: "每次构建均在独立沙箱中运行，完成后自动隔离回收。"
            ) {
                if !sessions.isEmpty {
                    StatusPill(
                        title: "\(sessions.count) 个在线",
                        showDot: true,
                        tint: .green
                    )
                }
            }

            SurfaceCard(padding: sessions.isEmpty ? 20 : 0) {
                if appState.isLoadingRepos && appState.repoStates.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.regular)
                        Text("正在扫描仓库与 macOS 工作流…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 170)
                } else if appState.managedRepositories.isEmpty && sessions.isEmpty {
                    firstTimeOnboardingChecklist
                } else if sessions.isEmpty {
                    ContentUnavailableView(
                        "暂无活跃本地运行器",
                        systemImage: "moon.zzz",
                        description: Text("开启上方的“本地 Mac 运行器”开关后，将为已接管仓库启动独立临时运行器。")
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

    private var firstTimeOnboardingChecklist: some View {
        let macOSRepoCount = appState.repoStates.filter(\.hasMacOSWorkflows).count
        let userHandle = appState.currentUser.map { "@\($0.login)" } ?? "GitHub 账号"

        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 12) {
                IconBadge(
                    systemImage: "checklist",
                    tint: .blue,
                    size: 38,
                    iconSize: 17
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text("快速入门：三步开启本地 Mac 构建")
                        .font(.headline)
                    Text(
                        macOSRepoCount > 0
                        ? "已发现 \(macOSRepoCount) 个包含 macOS 工作流的仓库，接管首个工作流后即可启用本地运行器。"
                        : "前往“仓库”页面查看包含 macOS 工作流的仓库，发起一次性接管 PR 即可开始使用。"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button {
                    appState.navigateToRepositories(filter: .macOS)
                } label: {
                    Label("前往仓库接管", systemImage: "folder.badge.gearshape")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                onboardingStepRow(
                    stepNumber: 1,
                    title: "连接 GitHub 账号（\(userHandle)）",
                    subtitle: "已完成账号认证，访问令牌已安全保存至 macOS 钥匙串。",
                    isCompleted: true,
                    isCurrent: false
                )
                onboardingStepRow(
                    stepNumber: 2,
                    title: "接管至少一个 macOS 工作流并合并 PR",
                    subtitle: "点击“前往仓库接管”，为目标工作流发起一次性路由 PR 并在 GitHub 合并。",
                    isCompleted: false,
                    isCurrent: true
                )
                onboardingStepRow(
                    stepNumber: 3,
                    title: "返回仪表盘开启本地 Mac 运行器",
                    subtitle: "合并 PR 并刷新后，上方开关将自动解锁，随时可在本地执行与云端回退间一键切换。",
                    isCompleted: false,
                    isCurrent: false
                )
            }
        }
    }

    private func onboardingStepRow(
        stepNumber: Int,
        title: String,
        subtitle: String,
        isCompleted: Bool,
        isCurrent: Bool
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(isCompleted ? Color.green.opacity(0.18) : (isCurrent ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12)))
                    .frame(width: 24, height: 24)
                if isCompleted {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.green)
                } else {
                    Text("\(stepNumber)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(isCurrent ? .semibold : .medium))
                    .foregroundStyle(isCompleted ? .secondary : .primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func runnerSessionRow(_ session: ActiveRunnerSession) -> some View {
        let isRunning = session.state == .runningJob
        let stateTint = session.state.statusTint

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
                        title: SemanticCopy.sessionStateTitle(session.state),
                        showDot: true,
                        tint: stateTint
                    )

                    if session.usingSandboxExec {
                        StatusPill(
                            title: "写入隔离",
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

                    Text(session.currentJobName.map { "作业：\($0)" } ?? "等待匹配的 macOS 作业…")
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
