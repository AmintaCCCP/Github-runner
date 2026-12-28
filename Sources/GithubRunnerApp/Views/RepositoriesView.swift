import SwiftUI
import GithubRunnerCore

struct RepositoriesView: View {
    @EnvironmentObject private var appState: AppState
    @State private var selectedFilter: RepoFilter = .all

    private enum RepoFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case macOS = "macOS Workflows"
        case managed = "Managed"

        var id: String { rawValue }
    }

    private var displayedRepoStates: [RepositoryWorkflowState] {
        appState.filteredRepoStates.filter { state in
            switch selectedFilter {
            case .all: return true
            case .macOS: return state.hasMacOSWorkflows
            case .managed: return state.hasManagedWorkflows
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            filterHeaderBar

            Divider()

            if let error = appState.repoError {
                InlineBanner(
                    message: error,
                    systemImage: "exclamationmark.triangle.fill",
                    tint: .red
                )
                .padding(.horizontal, 24)
                .padding(.top, 16)
            }

            if appState.isLoadingRepos && appState.repoStates.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("Discovering repositories and macOS workflows...")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if displayedRepoStates.isEmpty {
                ContentUnavailableView(
                    "No Matching Repositories",
                    systemImage: "magnifyingglass",
                    description: Text("Try clearing the search query, changing the filter, or refreshing your GitHub repositories.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(displayedRepoStates) { state in
                            repositoryCard(state)
                        }
                    }
                    .padding(24)
                }
                .transaction { $0.animation = nil }
            }
        }
        .background(AppSurface.windowBackground)
        .navigationTitle("Repositories & Workflows")
        .searchable(text: $appState.searchQuery, prompt: "Filter repositories...")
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
        .onChange(of: selectedFilter) { _, newValue in
            appState.showOnlyMacOSRepos = (newValue == .macOS)
        }
    }

    private var filterHeaderBar: some View {
        let managedCount = appState.repoStates.filter(\.hasManagedWorkflows).count
        let macOSCount = appState.repoStates.filter(\.hasMacOSWorkflows).count

        return HStack(spacing: 12) {
            Picker("Filter", selection: $selectedFilter) {
                ForEach(RepoFilter.allCases) { filter in
                    Text(filter.rawValue).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 320)

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                StatusPill(
                    title: "\(managedCount) Managed",
                    systemImage: "checkmark.circle.fill",
                    tint: .green
                )
                StatusPill(
                    title: "\(macOSCount) macOS",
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
                    Text("No `.github/workflows/*.yml` files found.")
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
                        .joined(separator: ", ")
                    Text("macOS jobs: \(jobsSummary)")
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
                Label("Take Over / 接管", systemImage: "arrow.triangle.pull")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

        case .prPending(let pr):
            Link(destination: pr.htmlURL) {
                Label("Open PR #\(pr.number)", systemImage: "safari")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

        case .managed:
            StatusPill(
                title: "Ready",
                systemImage: "checkmark.circle.fill",
                tint: .green
            )

        case .noMacOSJobs:
            Text("Non-macOS")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }

    private func statusBadge(_ status: WorkflowStatus) -> some View {
        switch status {
        case .unmanaged:
            return StatusPill(title: "Unmanaged", tint: .orange)
        case .prPending(let pr):
            return StatusPill(title: "PR #\(pr.number) Pending", tint: .blue)
        case .managed:
            return StatusPill(title: "Managed", systemImage: "checkmark", tint: .green)
        case .noMacOSJobs:
            return StatusPill(title: "No macOS Jobs", tint: .secondary)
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
            title: state.displayTitle,
            showDot: state == .enabled,
            tint: tint,
            monospaced: true
        )
    }
}
