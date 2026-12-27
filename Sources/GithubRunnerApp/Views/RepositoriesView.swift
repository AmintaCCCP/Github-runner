import SwiftUI
import GithubRunnerCore

struct RepositoriesView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        VStack(spacing: 0) {
            if let error = appState.repoError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.red.opacity(0.08))
            }

            if appState.isLoadingRepos && appState.repoStates.isEmpty {
                ProgressView("Discovering repositories and macOS workflows...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if appState.filteredRepoStates.isEmpty {
                ContentUnavailableView(
                    "No Matching Repositories",
                    systemImage: "magnifyingglass",
                    description: Text("Try clearing the search filter or refreshing your GitHub repositories.")
                )
            } else {
                List {
                    ForEach(appState.filteredRepoStates) { state in
                        Section {
                            if state.workflows.isEmpty {
                                Text("No `.github/workflows/*.yml` files found.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(state.workflows) { workflow in
                                    workflowRow(repo: state.repository, workflow: workflow)
                                }
                            }
                        } header: {
                            HStack(spacing: 8) {
                                Image(systemName: state.repository.isPrivate ? "lock.fill" : "book.closed")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 16, height: 16, alignment: .center)
                                Text(state.repository.fullName)
                                    .font(.headline)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer()
                                variableStateBadge(state.variableState)
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .transaction { $0.animation = nil }
            }
        }
        .navigationTitle("Repositories & Workflows")
        .searchable(text: $appState.searchQuery, prompt: "Filter repositories...")
        .toolbar {
            ToolbarItem {
                Toggle("macOS Only", isOn: $appState.showOnlyMacOSRepos)
                    .toggleStyle(.checkbox)
            }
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

    private func workflowRow(repo: Repository, workflow: DiscoveredWorkflow) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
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
                }
            }

            Spacer()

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
                .controlSize(.small)

            case .managed:
                Label("Ready", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)

            case .noMacOSJobs:
                Text("Non-macOS")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
    }

    private func statusBadge(_ status: WorkflowStatus) -> some View {
        let color: Color
        switch status {
        case .unmanaged: color = .orange
        case .prPending: color = .blue
        case .managed: color = .green
        case .noMacOSJobs: color = .secondary
        }
        return Text(status.displayTitle)
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    private func variableStateBadge(_ state: LocalRunnerVariableState) -> some View {
        let color: Color
        switch state {
        case .enabled: color = .green
        case .disabled: color = .secondary
        case .unset: color = .gray
        case .unknown: color = .orange
        }
        return Text(state.displayTitle)
            .font(.caption2.monospaced())
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(color)
    }
}
