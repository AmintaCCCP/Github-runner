import Foundation

public enum WorkflowTakeoverError: Error, LocalizedError, Equatable, Sendable {
    case noChangesNeeded
    case invalidRepositoryName(String)

    public var errorDescription: String? {
        switch self {
        case .noChangesNeeded:
            return "This workflow is already configured for local-first routing or has no macOS jobs."
        case .invalidRepositoryName(let name):
            return "Invalid repository name: \(name)"
        }
    }
}

public struct WorkflowTakeoverService: Sendable {
    public static let branchPrefix = "local-runner/enable-"

    private let apiClient: any GitHubAPIClient
    private let analyzer: WorkflowAnalyzer
    private let patcher: WorkflowPatcher

    public init(
        apiClient: any GitHubAPIClient,
        analyzer: WorkflowAnalyzer = WorkflowAnalyzer(),
        patcher: WorkflowPatcher = WorkflowPatcher()
    ) {
        self.apiClient = apiClient
        self.analyzer = analyzer
        self.patcher = patcher
    }

    public func inspectRepository(_ repository: Repository) async throws -> RepositoryWorkflowState {
        let owner = repository.owner.login
        let repo = repository.name

        async let workflowItemsTask = apiClient.listWorkflowFiles(owner: owner, repo: repo)
        async let openPRsTask = apiClient.listOpenPullRequests(owner: owner, repo: repo)
        async let variableTask = apiClient.getActionsVariable(
            owner: owner,
            repo: repo,
            name: AppSettings.actionsVariableName
        )

        let workflowItems = try await workflowItemsTask
        let openPRs = (try? await openPRsTask) ?? []
        let variable = try? await variableTask

        let variableState: LocalRunnerVariableState
        if let variable {
            variableState = variable.value.lowercased() == "true" ? .enabled : .disabled
        } else {
            variableState = .unset
        }

        var workflows: [DiscoveredWorkflow] = []
        for item in workflowItems {
            let detail = try await apiClient.getFileContent(owner: owner, repo: repo, path: item.path)
            let content = detail.decodedUTF8Content ?? ""
            let analysis = analyzer.analyze(yaml: content)

            let expectedBranch = takeoverBranchName(for: item.name)
            let pendingPR = openPRs.first { pr in
                pr.head.ref == expectedBranch || pr.head.ref.hasPrefix(expectedBranch)
            }

            let status: WorkflowStatus
            if analysis.isAlreadyManaged {
                status = .managed
            } else if let pendingPR {
                status = .prPending(pendingPR)
            } else if analysis.hasMacOSJobs {
                status = .unmanaged
            } else {
                status = .noMacOSJobs
            }

            workflows.append(
                DiscoveredWorkflow(
                    repositoryFullName: repository.fullName,
                    name: item.name,
                    path: item.path,
                    sha: detail.sha,
                    content: content,
                    macOSJobs: analysis.macOSJobs,
                    status: status,
                    htmlURL: detail.htmlURL ?? item.htmlURL
                )
            )
        }

        return RepositoryWorkflowState(
            repository: repository,
            workflows: workflows,
            variableState: variableState
        )
    }

    public func previewTakeover(
        workflow: DiscoveredWorkflow,
        runnerLabel: String = AppSettings.defaultRunnerLabel
    ) -> WorkflowPatchResult {
        patcher.patch(
            yaml: workflow.content,
            workflowPath: workflow.path,
            runnerLabel: runnerLabel
        )
    }

    public func createTakeoverPullRequest(
        repository: Repository,
        workflow: DiscoveredWorkflow,
        runnerLabel: String = AppSettings.defaultRunnerLabel
    ) async throws -> PullRequestSummary {
        let patchResult = previewTakeover(workflow: workflow, runnerLabel: runnerLabel)
        guard patchResult.changed else {
            throw WorkflowTakeoverError.noChangesNeeded
        }

        let owner = repository.owner.login
        let repo = repository.name
        let baseBranch = repository.defaultBranch
        let baseSHA = try await apiClient.getBranchSHA(owner: owner, repo: repo, branch: baseBranch)

        let branchName = takeoverBranchName(for: workflow.name)
        try await apiClient.createBranch(
            owner: owner,
            repo: repo,
            branchName: branchName,
            fromSHA: baseSHA
        )

        try await apiClient.updateFile(
            owner: owner,
            repo: repo,
            path: workflow.path,
            content: patchResult.patchedContent,
            sha: workflow.sha,
            branch: branchName,
            message: "ci: enable local-first macOS runner routing for \(workflow.name)"
        )

        let jobsList = patchResult.patchedJobNames.map { "- `\($0)`" }.joined(separator: "\n")
        let body = """
        ## Enable Local-First macOS Runner Routing

        This one-time PR updates `\(workflow.path)` to support zero-touch switching between your local Mac runner and GitHub-hosted macOS cloud runners.

        ### How It Works
        - Adds a lightweight `\(WorkflowAnalyzer.resolverJobName)` preflight job that checks the repository Actions variable `vars.\(AppSettings.actionsVariableName) == 'true'` (and optionally verifies an online local runner if `secrets.LOCAL_RUNNER_CHECK_TOKEN` is configured).
        - Routes the following macOS jobs to `["self-hosted", "macOS", "\(runnerLabel)"]` when local mode is enabled, and automatically falls back to their original GitHub-hosted macOS runner labels when disabled or offline:
        \(jobsList)

        After merging this PR, you never need to edit workflow YAML again—just toggle the Global Switch in the **GithubRunner** macOS app.
        """

        return try await apiClient.createPullRequest(
            owner: owner,
            repo: repo,
            title: "ci: enable local-first macOS runner for \(workflow.name)",
            body: body,
            head: branchName,
            base: baseBranch
        )
    }

    public func takeoverBranchName(for workflowFilename: String) -> String {
        let base = workflowFilename
            .replacingOccurrences(of: ".yaml", with: "")
            .replacingOccurrences(of: ".yml", with: "")
            .lowercased()
            .map { ch -> Character in
                (ch.isLetter || ch.isNumber || ch == "-") ? ch : "-"
            }
        let sanitized = String(base).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return "\(Self.branchPrefix)\(sanitized.isEmpty ? "workflow" : sanitized)"
    }
}
