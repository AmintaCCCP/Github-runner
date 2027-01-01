import SwiftUI
import GithubRunnerCore

struct RepositoriesView: View {
    @EnvironmentObject private var appState: AppState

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
                ContentUnavailableView(
                    "未找到匹配的仓库",
                    systemImage: "magnifyingglass",
                    description: Text("请尝试清空搜索关键词、切换筛选条件或点击右上角刷新仓库列表。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(displayedRepos) { state in
                            repositoryCard(state)
                        }
                    }
                    .padding(24)
                }
                .transaction { $0.animation = nil }
            }
        }
        .background(AppSurface.windowBackground)
        .navigationTitle("仓库与工作流")
        .searchable(text: $appState.searchQuery, prompt: "搜索仓库名称或简介…")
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
            .frame(maxWidth: 320)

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
        SurfaceCard(padding: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: state.repository.isPrivate ? "lock.fill" : "book.closed")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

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

                    variableStateBadge(state.variableState)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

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
            Link(destination: pr.htmlURL) {
                Label("查看 PR #\(pr.number)", systemImage: "safari")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

        case .managed:
            StatusPill(
                title: "已就绪",
                systemImage: "checkmark.circle.fill",
                tint: .green
            )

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
