import SwiftUI
import GithubRunnerCore

struct RepositoriesView: View {
    @EnvironmentObject private var appState: AppState
    @State private var lookupInput = ""
    @State private var isSearchPresented = false

    var body: some View {
        let displayedRepos = appState.filteredRepoStates

        VStack(spacing: 0) {
            filterHeaderBar

            Divider()

            if let error = appState.repoError {
                InlineBanner(
                    message: error,
                    systemImage: "exclamationmark.triangle.fill",
                    tint: .red,
                    actionTitle: "重新同步",
                    actionDisabled: appState.isLoadingRepos,
                    onAction: {
                        Task { await appState.refreshRepositories() }
                    },
                    details: appState.repoErrorDetails,
                    onDismiss: {
                        appState.repoError = nil
                        appState.repoErrorDetails = []
                    }
                )
                .padding(.horizontal, 24)
                .padding(.top, 16)
            }

            if !appState.repoInspectionFailures.isEmpty {
                let hasUnauthorized = appState.repoInspectionFailures.contains(where: \.isUnauthorized)
                let failureDetails = appState.repoInspectionFailures.map {
                    "\($0.repository.fullName)：\($0.errorDescription)"
                }
                InlineBanner(
                    message: hasUnauthorized
                        ? "部分仓库因访问令牌权限不足或已失效而无法扫描（共 \(appState.repoInspectionFailures.count) 个），建议重新登录或检查令牌权限。"
                        : "有 \(appState.repoInspectionFailures.count) 个仓库未能完成工作流扫描，其余仓库已正常加载。",
                    systemImage: hasUnauthorized ? "key.slash.fill" : "exclamationmark.triangle.fill",
                    tint: hasUnauthorized ? .red : .orange,
                    actionTitle: hasUnauthorized ? "重新登录" : "重新扫描",
                    actionDisabled: !hasUnauthorized && appState.isLoadingRepos,
                    onAction: {
                        if hasUnauthorized {
                            Task { await appState.signOut() }
                        } else {
                            Task { await appState.refreshRepositories() }
                        }
                    },
                    details: failureDetails,
                    onDismiss: {
                        appState.repoInspectionFailures = []
                    }
                )
                .padding(.horizontal, 24)
                .padding(.top, 12)
            }

            if appState.isLoadingRepos && appState.repoStates.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("正在发现 GitHub 仓库与 macOS 工作流…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if displayedRepos.isEmpty {
                emptyStateView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(displayedRepos) { state in
                            repositoryCard(state)
                        }

                        if appState.hasMoreRepositories {
                            HStack {
                                Spacer()
                                Button {
                                    Task { await appState.loadMoreRepositories() }
                                } label: {
                                    if appState.isLoadingMoreRepos {
                                        HStack(spacing: 6) {
                                            ProgressView()
                                                .controlSize(.small)
                                            Text("正在加载更多仓库…")
                                        }
                                    } else {
                                        Label("加载更多仓库", systemImage: "arrow.down.circle")
                                    }
                                }
                                .buttonStyle(.bordered)
                                .disabled(appState.isLoadingMoreRepos || appState.isLoadingRepos)
                                Spacer()
                            }
                            .padding(.top, 4)
                        }
                    }
                    .padding(24)
                }
                .transaction { $0.animation = nil }
            }
        }
        .background(AppSurface.windowBackground)
        .navigationTitle("仓库与工作流")
        .searchable(text: $appState.searchQuery, isPresented: $isSearchPresented, prompt: "搜索仓库名称或简介…（⌘F）")
        .onChange(of: appState.searchFocusRequestCount) { _, _ in
            isSearchPresented = true
        }
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await appState.refreshRepositories() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .help("刷新仓库与工作流列表（⌘R）")
                .disabled(appState.isLoadingRepos)
            }
        }
    }

    @ViewBuilder
    private var emptyStateView: some View {
        let trimmedQuery = appState.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuery.isEmpty {
            ContentUnavailableView {
                Label("未找到匹配“\(trimmedQuery)”的仓库", systemImage: "magnifyingglass")
            } description: {
                Text("可以清空搜索词、查看全部仓库，或按 owner/repo 全名直接向 GitHub 查询。")
            } actions: {
                Button("清空搜索") {
                    appState.searchQuery = ""
                }
                .buttonStyle(.bordered)

                if trimmedQuery.contains("/") {
                    Button("按全名直达查找") {
                        Task { await appState.lookupRepository(fullName: trimmedQuery) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(appState.isLookingUpRepo)
                }
            }
        } else if appState.selectedRepoFilter != .all && !appState.repoStates.isEmpty {
            ContentUnavailableView {
                Label(
                    appState.selectedRepoFilter == .managed ? "尚未接管任何仓库" : "当前筛选下暂无 macOS 工作流仓库",
                    systemImage: "line.3.horizontal.decrease.circle"
                )
            } description: {
                Text(
                    appState.selectedRepoFilter == .managed
                        ? "请切换到“macOS 工作流”或“全部”标签，为目标工作流发起一次性接管 PR 并在 GitHub 合并。"
                        : "当前已加载的仓库中未检测到 macOS 工作流，可切换至“全部”查看或通过上方输入框按 owner/repo 直达查找。"
                )
            } actions: {
                Button("查看全部仓库") {
                    appState.selectedRepoFilter = .all
                }
                .buttonStyle(.borderedProminent)
            }
        } else {
            ContentUnavailableView {
                Label("尚未发现可访问的 GitHub 仓库", systemImage: "folder.badge.questionmark")
            } description: {
                Text("请确认当前访问令牌包含 repo 权限，或点击下方按钮重新同步仓库列表。")
            } actions: {
                Button("重新同步") {
                    Task { await appState.refreshRepositories() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(appState.isLoadingRepos)
            }
        }
    }

    private var filterHeaderBar: some View {
        let managedCount = appState.repoStates.filter(\.hasManagedWorkflows).count
        let macOSCount = appState.repoStates.filter(\.hasMacOSWorkflows).count

        return HStack(spacing: 12) {
            Picker("筛选仓库", selection: $appState.selectedRepoFilter) {
                ForEach(RepoFilter.allCases) { filter in
                    Text(filter.rawValue).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("仓库筛选")
            .frame(maxWidth: 300)

            HStack(spacing: 6) {
                TextField("直达 owner/repo", text: $lookupInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 170)
                    .accessibilityLabel("按 owner/repo 直达查找仓库")
                    .onSubmit {
                        let query = lookupInput
                        Task { await appState.lookupRepository(fullName: query) }
                    }
                Button {
                    let query = lookupInput
                    Task { await appState.lookupRepository(fullName: query) }
                } label: {
                    if appState.isLookingUpRepo {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("查找")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(lookupInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || appState.isLookingUpRepo)
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                StatusPill(
                    title: "已接管 \(managedCount)",
                    systemImage: "checkmark.circle.fill",
                    tint: .green
                )
                StatusPill(
                    title: "含 macOS \(macOSCount)",
                    systemImage: "desktopcomputer",
                    tint: .blue
                )
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func repositoryCard(_ state: RepositoryWorkflowState) -> some View {
        let healthStatus = appState.coordinatorSnapshot.repositoryStatuses[state.repository.fullName]
        let unmanagedWorkflows = state.workflows.filter { $0.status == .unmanaged }
        let managedWorkflows = state.workflows.filter { $0.status == .managed }
        let hasBatchActions = unmanagedWorkflows.count >= 2
            || !managedWorkflows.isEmpty
            || state.pendingBatchTakeoverPR != nil
            || state.pendingRollbackPR != nil
            || state.pendingLabelSyncPR != nil

        return SurfaceCard(padding: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: state.repository.isPrivate ? "lock.fill" : "book.closed")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.repository.fullName)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if let description = state.repository.description, !description.isEmpty {
                            Text(description)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }

                    Spacer(minLength: 8)

                    if let healthStatus {
                        healthLifecycleBadge(healthStatus.lifecycleState)
                    }

                    variableStateBadge(state.variableState)

                    if state.hasManagedWorkflows {
                        Toggle("", isOn: Binding(
                            get: { appState.isRepositoryLocallyEnabled(state.repository.id) },
                            set: { enabled in
                                appState.setRepositoryLocallyEnabled(state.repository.id, enabled: enabled)
                            }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .help("单独启用或停用该仓库的本地运行器（不影响其他已接管仓库）")
                        .accessibilityLabel("启用或停用 \(state.repository.fullName) 的本地运行器")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                if hasBatchActions {
                    Divider()
                    HStack(spacing: 8) {
                        if unmanagedWorkflows.count >= 2 {
                            Button {
                                appState.prepareBatchTakeover(
                                    repository: state.repository,
                                    workflows: unmanagedWorkflows
                                )
                            } label: {
                                Label("一键接管全部（\(unmanagedWorkflows.count)）", systemImage: "arrow.triangle.pull")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }

                        if !managedWorkflows.isEmpty {
                            Button {
                                appState.prepareRollback(
                                    repository: state.repository,
                                    workflows: managedWorkflows
                                )
                            } label: {
                                Label(
                                    managedWorkflows.count > 1 ? "批量回滚（\(managedWorkflows.count)）" : "回滚工作流",
                                    systemImage: "arrow.uturn.backward.circle"
                                )
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        Spacer(minLength: 8)

                        if let pr = state.pendingBatchTakeoverPR {
                            Button {
                                appState.openSafeGitHubURL(pr.htmlURL)
                            } label: {
                                Label("批量接管 PR #\(pr.number)", systemImage: "safari")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        if let pr = state.pendingRollbackPR {
                            Button {
                                appState.openSafeGitHubURL(pr.htmlURL)
                            } label: {
                                Label("回滚 PR #\(pr.number)", systemImage: "safari")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        if let pr = state.pendingLabelSyncPR {
                            Button {
                                appState.openSafeGitHubURL(pr.htmlURL)
                            } label: {
                                Label("标签同步 PR #\(pr.number)", systemImage: "safari")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(AppSurface.windowBackground.opacity(0.45))
                }

                if let healthStatus,
                   healthStatus.lifecycleState == .backingOff || healthStatus.lifecycleState == .paused {
                    Divider()
                    HStack(spacing: 10) {
                        Image(systemName: healthStatus.lifecycleState == .paused ? "pause.circle.fill" : "clock.arrow.circlepath")
                            .foregroundStyle(healthStatus.lifecycleState == .paused ? .red : .orange)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(healthStatus.lastErrorMessage ?? "该仓库的本地运行器暂时不可用")
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            if let nextRetryAt = healthStatus.nextRetryAt, nextRetryAt > Date() {
                                HStack(spacing: 4) {
                                    Text("下次自动重试：")
                                    Text(nextRetryAt, style: .relative)
                                }
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button("立即重试") {
                            Task { await appState.retryRepository(state.repository.fullName) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background((healthStatus.lifecycleState == .paused ? Color.red : Color.orange).opacity(0.08))
                }

                Divider()

                if state.workflows.isEmpty {
                    Text("未在仓库中发现工作流配置文件（.github/workflows/*.yml）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(state.workflows.enumerated()), id: \.element.id) { index, workflow in
                            if index > 0 {
                                Divider()
                                    .padding(.leading, 16)
                            }
                            workflowRow(repo: state.repository, workflow: workflow)
                        }
                    }
                }
            }
        }
    }

    private func workflowRow(repo: Repository, workflow: DiscoveredWorkflow) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(workflow.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    statusBadge(workflow.status)
                }

                if !workflow.macOSJobs.isEmpty {
                    let jobsSummary = workflow.macOSJobs
                        .map { "\($0.jobName) (\($0.originalRunsOn))" }
                        .joined(separator: "、")
                    Text("macOS 作业：\(jobsSummary)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text(workflow.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 12)

            actionControl(repo: repo, workflow: workflow)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    @ViewBuilder
    private func actionControl(repo: Repository, workflow: DiscoveredWorkflow) -> some View {
        switch workflow.status {
        case .unmanaged:
            Button {
                appState.prepareTakeover(repository: repo, workflow: workflow)
            } label: {
                Label("接管工作流", systemImage: "arrow.triangle.pull")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

        case .prPending(let pr):
            Button {
                appState.openSafeGitHubURL(pr.htmlURL)
            } label: {
                Label("查看 PR #\(pr.number)", systemImage: "safari")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

        case .managed:
            HStack(spacing: 8) {
                StatusPill(
                    title: "已就绪",
                    systemImage: "checkmark.circle.fill",
                    tint: .green
                )
                Button {
                    appState.prepareRollback(repository: repo, workflows: [workflow])
                } label: {
                    Label("回滚", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("发起工作流回滚 PR，还原为原始云端 macOS 运行器")
            }

        case .noMacOSJobs:
            Text("非 macOS")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }

    private func statusBadge(_ status: WorkflowStatus) -> some View {
        switch status {
        case .unmanaged:
            return StatusPill(title: SemanticCopy.workflowStatusBadgeTitle(status), tint: .orange)
        case .prPending:
            return StatusPill(title: SemanticCopy.workflowStatusBadgeTitle(status), tint: .blue)
        case .managed:
            return StatusPill(title: SemanticCopy.workflowStatusBadgeTitle(status), systemImage: "checkmark", tint: .green)
        case .noMacOSJobs:
            return StatusPill(title: SemanticCopy.workflowStatusBadgeTitle(status), tint: .secondary)
        }
    }

    private func healthLifecycleBadge(_ state: RepositoryLifecycleState) -> some View {
        let tint: Color
        switch state {
        case .active: tint = .green
        case .standby: tint = .teal
        case .queued: tint = .blue
        case .backingOff: tint = .orange
        case .draining: tint = .indigo
        case .paused: tint = .red
        case .stopped: tint = .secondary
        }
        return StatusPill(
            title: SemanticCopy.lifecycleStateTitle(state),
            showDot: state == .active || state == .standby,
            tint: tint
        )
    }

    private func variableStateBadge(_ state: LocalRunnerVariableState) -> some View {
        let tint: Color
        switch state {
        case .enabled: tint = .green
        case .disabled: tint = .secondary
        case .unset: tint = .gray
        case .unknown: tint = .orange
        }
        return StatusPill(
            title: SemanticCopy.variableStateTitle(state),
            showDot: state == .enabled,
            tint: tint,
            monospaced: false
        )
        .help(SemanticCopy.variableStateHelp(state))
    }
}
