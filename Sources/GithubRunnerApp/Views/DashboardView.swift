import AppKit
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

                if let alertMessage = appState.coordinatorSnapshot.globalAlertMessage {
                    let isAuthAlert = alertMessage.contains("令牌") || alertMessage.contains("凭证") || alertMessage.contains("认证")
                    InlineBanner(
                        message: alertMessage,
                        systemImage: "exclamationmark.octagon.fill",
                        tint: .red,
                        actionTitle: isAuthAlert ? "重新登录" : "查看日志",
                        onAction: {
                            if isAuthAlert {
                                Task { await appState.signOut() }
                            } else {
                                appState.navigateToLogs()
                            }
                        }
                    )
                }

                if appState.coordinatorSnapshot.isNetworkOffline {
                    InlineBanner(
                        message: "当前网络已断开，本地运行器已暂停轮询与任务接管；网络恢复后将自动重连。",
                        systemImage: "wifi.slash",
                        tint: .orange
                    )
                }

                if appState.coordinatorSnapshot.isDraining {
                    InlineBanner(
                        message: "正在优雅排空运行中的作业，待当前作业完成后自动停止并切回 GitHub 云端运行器。",
                        systemImage: "hourglass",
                        tint: .blue,
                        actionTitle: "立即强制停止",
                        onAction: {
                            Task { await appState.forceStopImmediately() }
                        }
                    )
                }

                if let download = appState.coordinatorSnapshot.downloadProgress, download.isInProgress {
                    downloadProgressCard(download)
                }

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
                    let actionTitle: String = hasNoManaged
                        ? "前往仓库接管"
                        : (appState.globalSwitchErrorAction?.buttonTitle ?? "重试")
                    InlineBanner(
                        message: error,
                        systemImage: "exclamationmark.triangle.fill",
                        tint: .red,
                        actionTitle: actionTitle,
                        actionDisabled: !hasNoManaged && appState.coordinatorSnapshot.isTransitioning,
                        onAction: {
                            if hasNoManaged {
                                appState.navigateToRepositories(filter: .macOS)
                            } else if let action = appState.globalSwitchErrorAction {
                                appState.handleRecoveryAction(action)
                            } else {
                                Task { await appState.setGlobalSwitch(true) }
                            }
                        },
                        details: appState.globalSwitchErrorDetails,
                        onDismiss: {
                            appState.globalSwitchError = nil
                            appState.globalSwitchErrorDetails = []
                            appState.globalSwitchErrorAction = nil
                        }
                    )
                }

                if let cleanup = appState.lastCleanupResult {
                    CleanupResultBanner(
                        cleanup: cleanup,
                        isCleaning: appState.isCleaningStorage,
                        detailsExpandedByDefault: false,
                        onRetry: {
                            appState.runSafeCleanup(clearLogs: false)
                        },
                        onDismiss: {
                            appState.lastCleanupResult = nil
                        }
                    )
                }

                summaryMetricsStrip

                activeRunnersSection

                recentCompletedJobsSection

                environmentPreflightSection
            }
            .padding(24)
        }
        .background(AppSurface.windowBackground)
        .transaction { $0.animation = nil }
        .navigationTitle("仪表盘")
        .task {
            if appState.preflightChecks.isEmpty && !appState.isRunningPreflight {
                await appState.runEnvironmentPreflight()
            }
        }
        .toolbar {
            ToolbarItem {
                Button {
                    appState.refreshStorage()
                    Task {
                        await appState.refreshRepositories()
                        await appState.runEnvironmentPreflight()
                    }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .help("刷新仓库、存储与环境预检（⌘R）")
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
                                .minimumScaleFactor(0.85)

                            StatusPill(
                                title: snapshot.isDraining ? "排空中…" : (snapshot.isTransitioning ? "切换中…" : (isEnabled ? "运行中" : (hasManagedRepos ? "待机" : "待配置"))),
                                showDot: true,
                                tint: snapshot.isDraining ? .blue : tint
                            )

                            if isEnabled {
                                StatusPill(
                                    title: "槽位 \(snapshot.activeConcurrencyCount)/\(snapshot.maxConcurrencyLimit)",
                                    systemImage: "square.stack.3d.up",
                                    tint: .blue
                                )
                            }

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
                        .accessibilityHint(
                            hasManagedRepos
                                ? (isEnabled ? "关闭后将停止本地接管并切回 GitHub 云端运行器" : "开启后将在本地 Mac 优先执行已接管仓库的 macOS 作业")
                                : "当前尚无已接管仓库，请先前往仓库页面发起接管 PR"
                        )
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

    private func downloadProgressCard(_ progress: RunnerBinaryDownloadProgress) -> some View {
        let stageTitle: String
        switch progress.stage {
        case .downloading:
            if let version = progress.version, !version.isEmpty {
                stageTitle = "正在下载运行器组件 v\(version)"
            } else {
                stageTitle = progress.stage.displayTitle
            }
        case .checkingRelease, .verifying, .extracting, .completed, .fallbackToCache, .cancelled, .failed:
            stageTitle = progress.stage.displayTitle
        }

        return SurfaceCard(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    IconBadge(
                        systemImage: "arrow.down.circle.fill",
                        tint: .blue,
                        size: 30,
                        iconSize: 15
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(stageTitle)
                            .font(.callout.weight(.semibold))
                        Text(downloadDetailText(progress))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("取消下载", role: .cancel) {
                        appState.cancelDownload()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if let fraction = progress.progressFraction, progress.stage == .downloading {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }
            }
        }
    }

    private func downloadDetailText(_ progress: RunnerBinaryDownloadProgress) -> String {
        if progress.stage == .downloading {
            let received = StorageManager.formatBytes(progress.downloadedBytes)
            if let total = progress.totalBytes, total > 0 {
                let pct = Int((Double(progress.downloadedBytes) / Double(total) * 100).rounded())
                return "已下载 \(received) / \(StorageManager.formatBytes(total))（\(pct)%）"
            }
            return "已下载 \(received)"
        }
        return progress.message.isEmpty ? "请稍候…" : progress.message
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
                tint: .blue,
                onTap: {
                    appState.navigateToRepositories(filter: .managed)
                }
            )

            MetricTile(
                title: "活跃作业",
                value: "\(runningJobs)",
                subtitle: sessions.isEmpty
                    ? "暂无监听中的运行器"
                    : "\(listeningCount) 个监听中 • 共 \(sessions.count) 个会话",
                systemImage: "bolt.fill",
                tint: runningJobs > 0 ? .orange : .green,
                onTap: {
                    appState.navigateToLogs()
                }
            )

            MetricTile(
                title: "可回收空间",
                value: StorageManager.formatBytes(appState.storageBreakdown.reclaimableSandboxesBytes),
                subtitle: "总计占用 \(StorageManager.formatBytes(appState.storageBreakdown.totalBytes))",
                systemImage: "internaldrive",
                tint: .indigo,
                onTap: {
                    appState.navigateToStorage()
                }
            )
        }
    }

    private var activeRunnersSection: some View {
        let sessions = appState.coordinatorSnapshot.activeSessions
        let runningJobs = sessions.filter { $0.state == .runningJob }.count

        return VStack(alignment: .leading, spacing: 10) {
            SectionHeader(
                "活跃临时运行器",
                subtitle: "每次构建均在独立沙箱中运行，完成后自动隔离回收。"
            ) {
                if !sessions.isEmpty {
                    StatusPill(
                        title: runningJobs > 0 ? "\(runningJobs) 个执行中" : "\(sessions.count) 个在线",
                        showDot: true,
                        tint: runningJobs > 0 ? .orange : .green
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
                    title: appState.lastCreatedPR.map { "合并已创建的接管 PR #\($0.number)" } ?? "接管至少一个 macOS 工作流并合并 PR",
                    subtitle: appState.lastCreatedPR != nil
                        ? "已发起接管 Pull Request，请在 GitHub 合并该 PR 后返回应用点击刷新。"
                        : "点击“前往仓库接管”，为目标工作流发起一次性路由 PR 并在 GitHub 合并。",
                    isCompleted: false,
                    isCurrent: true
                )
                if let pr = appState.lastCreatedPR {
                    HStack {
                        Button {
                            appState.openSafeGitHubURL(pr.htmlURL)
                        } label: {
                            Label("在 GitHub 打开 PR #\(pr.number)", systemImage: "safari")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Spacer()
                    }
                    .padding(.leading, 34)
                }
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

                    if session.isDraining {
                        StatusPill(
                            title: "排空中",
                            systemImage: "hourglass",
                            tint: .blue
                        )
                    }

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

                if session.state == .failed, let failureSummary = session.lastMessage {
                    HStack(spacing: 8) {
                        Text(failureSummary)
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                        Button("查看日志") {
                            appState.navigateToLogs(filter: session.repositoryFullName)
                        }
                        .buttonStyle(.link)
                        .font(.caption2.weight(.semibold))
                    }
                }
            }

            Spacer(minLength: 10)

            HStack(spacing: 6) {
                if let actionsURL = session.actionsURL, GitHubURLSafety.isSafeGitHubURL(actionsURL) {
                    Button {
                        appState.openSafeGitHubURL(actionsURL)
                    } label: {
                        Label("打开 Actions", systemImage: "safari")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("在浏览器中安全打开此作业对应的 GitHub Actions 页面")
                }

                Button(role: .destructive) {
                    Task { await appState.stopSession(runID: session.id, forceKill: false) }
                } label: {
                    Label("停止会话", systemImage: "stop.circle")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(session.state == .stopping || session.state == .cleaningUp)
                .help("仅停止当前单个运行器会话，不影响其他作业与全局开关")

                Text(session.startedAt, style: .relative)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(minWidth: 74, alignment: .trailing)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var recentCompletedJobsSection: some View {
        let recentJobs = Array(appState.coordinatorSnapshot.completedJobs.prefix(5))
        return VStack(alignment: .leading, spacing: 10) {
            SectionHeader(
                "最近完成的作业",
                subtitle: "展示最近 5 条已归档作业，支持快速回放日志或前往历史列表。"
            ) {
                Button {
                    appState.navigateToJobHistory()
                } label: {
                    Label("查看全部", systemImage: "clock.arrow.circlepath")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            SurfaceCard(padding: recentJobs.isEmpty ? 16 : 0) {
                if recentJobs.isEmpty {
                    Text("尚无已完成的本地作业记录。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(recentJobs.enumerated()), id: \.element.id) { index, record in
                            if index > 0 {
                                Divider().padding(.leading, 16)
                            }
                            HStack(spacing: 10) {
                                Image(systemName: record.status == .succeeded ? "checkmark.circle.fill" : (record.status == .failed ? "xmark.octagon.fill" : "stop.circle.fill"))
                                    .foregroundStyle(record.status == .succeeded ? .green : (record.status == .failed ? .red : .orange))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(record.repositoryFullName)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    Text(record.jobName ?? record.runnerName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Text(record.finishedAt, style: .relative)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Button("查看日志") {
                                    appState.navigateToSessionLogs(runID: record.runID)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                        }
                    }
                }
            }
        }
    }

    private var environmentPreflightSection: some View {
        let checks = appState.preflightChecks
        let passedCount = checks.filter { $0.status == .passed }.count

        return VStack(alignment: .leading, spacing: 10) {
            SectionHeader(
                "宿主机环境预检",
                subtitle: "异步检测 Xcode CLT、Git、GitHub 令牌、运行器缓存、磁盘空间与自动化权限。"
            ) {
                HStack(spacing: 8) {
                    if !checks.isEmpty {
                        StatusPill(
                            title: "\(passedCount)/\(checks.count) 通过",
                            tint: passedCount == checks.count ? .green : .orange
                        )
                    }
                    Button {
                        Task { await appState.runEnvironmentPreflight() }
                    } label: {
                        if appState.isRunningPreflight {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("重新检测", systemImage: "arrow.clockwise")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appState.isRunningPreflight)
                }
            }

            SurfaceCard(padding: checks.isEmpty ? 16 : 0) {
                if checks.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("正在执行宿主机环境预检…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(checks.enumerated()), id: \.element.id) { index, item in
                            if index > 0 {
                                Divider().padding(.leading, 48)
                            }
                            preflightRow(item)
                        }
                    }
                }
            }
        }
    }

    private func preflightRow(_ item: PreflightCheckItem) -> some View {
        let tint: Color
        let icon: String
        switch item.status {
        case .passed:
            tint = .green
            icon = "checkmark.circle.fill"
        case .warning:
            tint = .orange
            icon = "exclamationmark.triangle.fill"
        case .failed:
            tint = .red
            icon = "xmark.octagon.fill"
        case .checking:
            tint = .secondary
            icon = "clock.fill"
        }

        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.subheadline.weight(.medium))
                Text(item.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let remediation = item.remediation, !remediation.isEmpty {
                    Text(remediation)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            preflightActionButton(item)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func preflightActionButton(_ item: PreflightCheckItem) -> some View {
        switch item.actionKind {
        case .none:
            EmptyView()
        case .copyCommand(let command):
            Button("复制安装命令") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        case .openStorage:
            Button("前往存储") {
                appState.navigateToStorage()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        case .openAutomationSettings:
            Button("系统设置") {
                appState.openAutomationPrivacySettings()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        case .openGitHubTokenPage:
            Button("令牌设置") {
                if let url = URL(string: "https://github.com/settings/tokens") {
                    appState.openSafeGitHubURL(url)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        case .recheck:
            Button("重试") {
                Task { await appState.runEnvironmentPreflight() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }
}
