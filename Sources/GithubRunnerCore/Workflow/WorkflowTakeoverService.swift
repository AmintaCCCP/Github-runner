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

    public func inspectRepository(
        _ repository: Repository,
        cachedWorkflowsByPath: [String: DiscoveredWorkflow] = [:],
        maxConcurrentFileFetches: Int = 4
    ) async throws -> RepositoryWorkflowState {
        let owner = repository.owner.login
        let repo = repository.name

        // 1. 先列出工作流目录；无工作流仓库直接返回，避免无意义的开放 PR 与变量查询
        let workflowItems = try await apiClient.listWorkflowFiles(owner: owner, repo: repo)
        guard !workflowItems.isEmpty else {
            return RepositoryWorkflowState(
                repository: repository,
                workflows: [],
                variableState: .unset
            )
        }

        var warnings: [String] = []

        // 2. 并发拉取 Actions 变量与未命中 SHA 缓存的工作流文件内容（滑动窗口有界并发）
        async let variableResult = fetchVariableResult(owner: owner, repo: repo)

        let parsedEntries = try await fetchAndAnalyzeWorkflows(
            items: workflowItems,
            owner: owner,
            repo: repo,
            cachedWorkflowsByPath: cachedWorkflowsByPath,
            maxConcurrentFileFetches: max(1, maxConcurrentFileFetches)
        )

        let variableState: LocalRunnerVariableState
        switch await variableResult {
        case .success(let variable):
            if let variable {
                variableState = variable.value.lowercased() == "true" ? .enabled : .disabled
            } else {
                variableState = .unset
            }
        case .failure(let error):
            variableState = .unknown
            warnings.append("读取 Actions 变量 \(AppSettings.actionsVariableName) 失败：\(error.localizedDescription)")
        }

        // 3. 仅当至少存在一个未接管且含 macOS 任务的工作流时才查询开放 PR 列表
        let needsOpenPRCheck = parsedEntries.contains { !$0.isAlreadyManaged && $0.hasMacOSJobs }
        let openPRs: [PullRequestSummary]
        if needsOpenPRCheck {
            do {
                openPRs = try await apiClient.listOpenPullRequests(owner: owner, repo: repo)
            } catch {
                openPRs = []
                warnings.append("获取开放 PR 列表失败：\(error.localizedDescription)")
            }
        } else {
            openPRs = []
        }

        let workflows: [DiscoveredWorkflow] = parsedEntries.map { entry in
            let expectedBranch = takeoverBranchName(for: entry.name)
            let pendingPR = openPRs.first { pr in
                pr.head.ref == expectedBranch || pr.head.ref.hasPrefix(expectedBranch)
            }

            let status: WorkflowStatus
            if entry.isAlreadyManaged {
                status = .managed
            } else if let pendingPR {
                status = .prPending(pendingPR)
            } else if entry.hasMacOSJobs {
                status = .unmanaged
            } else {
                status = .noMacOSJobs
            }

            return DiscoveredWorkflow(
                repositoryFullName: repository.fullName,
                name: entry.name,
                path: entry.path,
                sha: entry.sha,
                content: entry.content,
                macOSJobs: entry.macOSJobs,
                status: status,
                htmlURL: entry.htmlURL
            )
        }

        return RepositoryWorkflowState(
            repository: repository,
            workflows: workflows,
            variableState: variableState,
            inspectionWarnings: warnings
        )
    }

    /// 以有界并发批量检查多个仓库，收集所有成功结果与失败详情（不再使用 `try?` 静默吞错）。
    public func inspectRepositories(
        _ repositories: [Repository],
        cachedStatesByRepoID: [Int: RepositoryWorkflowState] = [:],
        maxConcurrentRepositories: Int = 6,
        maxConcurrentFileFetches: Int = 4
    ) async -> BatchRepositoryInspectionResult {
        guard !repositories.isEmpty else {
            return BatchRepositoryInspectionResult(states: [], failures: [])
        }

        let concurrencyLimit = max(1, maxConcurrentRepositories)
        let fileConcurrencyLimit = max(1, maxConcurrentFileFetches)

        enum RepoOutcome: Sendable {
            case success(RepositoryWorkflowState)
            case failure(RepositoryInspectionFailure)
        }

        var states: [RepositoryWorkflowState] = []
        var failures: [RepositoryInspectionFailure] = []
        states.reserveCapacity(repositories.count)

        await withTaskGroup(of: RepoOutcome.self) { group in
            var nextIndex = 0
            let initialCount = min(concurrencyLimit, repositories.count)

            while nextIndex < initialCount {
                let repo = repositories[nextIndex]
                nextIndex += 1
                let cachedWorkflows = Self.cachedWorkflowsMap(from: cachedStatesByRepoID[repo.id])
                group.addTask {
                    do {
                        let state = try await self.inspectRepository(
                            repo,
                            cachedWorkflowsByPath: cachedWorkflows,
                            maxConcurrentFileFetches: fileConcurrencyLimit
                        )
                        return .success(state)
                    } catch {
                        return .failure(Self.makeInspectionFailure(repository: repo, error: error))
                    }
                }
            }

            while let outcome = await group.next() {
                switch outcome {
                case .success(let state):
                    states.append(state)
                case .failure(let failure):
                    failures.append(failure)
                }

                if nextIndex < repositories.count {
                    let repo = repositories[nextIndex]
                    nextIndex += 1
                    let cachedWorkflows = Self.cachedWorkflowsMap(from: cachedStatesByRepoID[repo.id])
                    group.addTask {
                        do {
                            let state = try await self.inspectRepository(
                                repo,
                                cachedWorkflowsByPath: cachedWorkflows,
                                maxConcurrentFileFetches: fileConcurrencyLimit
                            )
                            return .success(state)
                        } catch {
                            return .failure(Self.makeInspectionFailure(repository: repo, error: error))
                        }
                    }
                }
            }
        }

        return BatchRepositoryInspectionResult(
            states: Self.sortRepositoryStates(states),
            failures: failures
        )
    }

    public static func sortRepositoryStates(_ states: [RepositoryWorkflowState]) -> [RepositoryWorkflowState] {
        states.sorted { lhs, rhs in
            if lhs.hasManagedWorkflows != rhs.hasManagedWorkflows {
                return lhs.hasManagedWorkflows
            }
            if lhs.hasMacOSWorkflows != rhs.hasMacOSWorkflows {
                return lhs.hasMacOSWorkflows
            }
            return lhs.repository.fullName.lowercased() < rhs.repository.fullName.lowercased()
        }
    }

    public func previewTakeover(
        workflow: DiscoveredWorkflow,
        runnerLabel: String = AppSettings.defaultRunnerLabel
    ) -> WorkflowPatchResult {
        patcher.patch(
            yaml: workflow.content,
            workflowPath: workflow.path,
            runnerLabel: runnerLabel,
            includeDiff: true
        )
    }

    public func createTakeoverPullRequest(
        repository: Repository,
        workflow: DiscoveredWorkflow,
        runnerLabel: String = AppSettings.defaultRunnerLabel,
        precomputedPatch: WorkflowPatchResult? = nil
    ) async throws -> PullRequestSummary {
        // 复用已生成的补丁结果或在提交路径跳过无用的统一差异计算
        let patchResult = precomputedPatch ?? patcher.patch(
            yaml: workflow.content,
            workflowPath: workflow.path,
            runnerLabel: runnerLabel,
            includeDiff: false
        )
        guard patchResult.changed else {
            throw WorkflowTakeoverError.noChangesNeeded
        }

        let owner = repository.owner.login
        let repo = repository.name
        let baseBranch = repository.defaultBranch
        let baseSHA = try await apiClient.getBranchSHA(owner: owner, repo: repo, branch: baseBranch)

        let baseBranchName = takeoverBranchName(for: workflow.name)
        let branchName = try await createBranchWithConflictFallback(
            owner: owner,
            repo: repo,
            baseBranchName: baseBranchName,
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
        - Adds a lightweight `\(WorkflowAnalyzer.resolverJobName)` preflight job that checks the repository Actions variable `vars.\(AppSettings.actionsVariableName) == 'true'` (and optionally verifies an online local runner if `secrets.LOCAL_RUNNER_CHECK_TOKEN` is configured), while automatically blocking external fork PRs from using self-hosted local runners.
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

    // MARK: - Private Helpers

    private struct ParsedWorkflowEntry: Sendable {
        let index: Int
        let name: String
        let path: String
        let sha: String
        let content: String
        let macOSJobs: [MacOSJobMatch]
        let isAlreadyManaged: Bool
        let hasMacOSJobs: Bool
        let htmlURL: URL?
    }

    private func fetchVariableResult(owner: String, repo: String) async -> Result<ActionsVariable?, Error> {
        do {
            let variable = try await apiClient.getActionsVariable(
                owner: owner,
                repo: repo,
                name: AppSettings.actionsVariableName
            )
            return .success(variable)
        } catch {
            return .failure(error)
        }
    }

    private static func cachedWorkflowsMap(from state: RepositoryWorkflowState?) -> [String: DiscoveredWorkflow] {
        guard let state else { return [:] }
        return Dictionary(uniqueKeysWithValues: state.workflows.map { ($0.path, $0) })
    }

    private func fetchAndAnalyzeWorkflows(
        items: [GitHubContentItem],
        owner: String,
        repo: String,
        cachedWorkflowsByPath: [String: DiscoveredWorkflow],
        maxConcurrentFileFetches: Int
    ) async throws -> [ParsedWorkflowEntry] {
        var results = Array<ParsedWorkflowEntry?>(repeating: nil, count: items.count)
        var itemsToFetch: [(index: Int, item: GitHubContentItem)] = []

        for (index, item) in items.enumerated() {
            if let cached = cachedWorkflowsByPath[item.path], cached.sha == item.sha {
                let isManaged = cached.status == .managed
                let hasMacOS = !cached.macOSJobs.isEmpty
                results[index] = ParsedWorkflowEntry(
                    index: index,
                    name: item.name,
                    path: item.path,
                    sha: cached.sha,
                    content: cached.content,
                    macOSJobs: cached.macOSJobs,
                    isAlreadyManaged: isManaged,
                    hasMacOSJobs: hasMacOS,
                    htmlURL: cached.htmlURL ?? item.htmlURL
                )
            } else {
                itemsToFetch.append((index, item))
            }
        }

        if !itemsToFetch.isEmpty {
            try await withThrowingTaskGroup(of: ParsedWorkflowEntry.self) { group in
                var nextIdx = 0
                let initialCount = min(maxConcurrentFileFetches, itemsToFetch.count)

                while nextIdx < initialCount {
                    let target = itemsToFetch[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        let detail = try await self.apiClient.getFileContent(
                            owner: owner,
                            repo: repo,
                            path: target.item.path
                        )
                        let content = detail.decodedUTF8Content ?? ""
                        let analysis = self.analyzer.analyze(yaml: content)
                        return ParsedWorkflowEntry(
                            index: target.index,
                            name: target.item.name,
                            path: target.item.path,
                            sha: detail.sha,
                            content: content,
                            macOSJobs: analysis.macOSJobs,
                            isAlreadyManaged: analysis.isAlreadyManaged,
                            hasMacOSJobs: analysis.hasMacOSJobs,
                            htmlURL: detail.htmlURL ?? target.item.htmlURL
                        )
                    }
                }

                for try await entry in group {
                    results[entry.index] = entry
                    if nextIdx < itemsToFetch.count {
                        let target = itemsToFetch[nextIdx]
                        nextIdx += 1
                        group.addTask {
                            let detail = try await self.apiClient.getFileContent(
                                owner: owner,
                                repo: repo,
                                path: target.item.path
                            )
                            let content = detail.decodedUTF8Content ?? ""
                            let analysis = self.analyzer.analyze(yaml: content)
                            return ParsedWorkflowEntry(
                                index: target.index,
                                name: target.item.name,
                                path: target.item.path,
                                sha: detail.sha,
                                content: content,
                                macOSJobs: analysis.macOSJobs,
                                isAlreadyManaged: analysis.isAlreadyManaged,
                                hasMacOSJobs: analysis.hasMacOSJobs,
                                htmlURL: detail.htmlURL ?? target.item.htmlURL
                            )
                        }
                    }
                }
            }
        }

        return results.compactMap { $0 }
    }

    private func createBranchWithConflictFallback(
        owner: String,
        repo: String,
        baseBranchName: String,
        fromSHA: String
    ) async throws -> String {
        do {
            try await apiClient.createBranch(
                owner: owner,
                repo: repo,
                branchName: baseBranchName,
                fromSHA: fromSHA
            )
            return baseBranchName
        } catch GitHubAPIError.httpError(statusCode: 422, _) {
            let timestamped = "\(baseBranchName)-\(Self.utcTimestampSuffix())"
            do {
                try await apiClient.createBranch(
                    owner: owner,
                    repo: repo,
                    branchName: timestamped,
                    fromSHA: fromSHA
                )
                return timestamped
            } catch GitHubAPIError.httpError(statusCode: 422, _) {
                let uniqueSuffix = UUID().uuidString.prefix(6).lowercased()
                let fallback = "\(timestamped)-\(uniqueSuffix)"
                try await apiClient.createBranch(
                    owner: owner,
                    repo: repo,
                    branchName: fallback,
                    fromSHA: fromSHA
                )
                return fallback
            }
        }
    }

    private static func utcTimestampSuffix(date: Date = Date()) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02d%02d%02d%02d",
            comps.year ?? 1970,
            comps.month ?? 1,
            comps.day ?? 1,
            comps.hour ?? 0,
            comps.minute ?? 0,
            comps.second ?? 0
        )
    }

    private static func makeInspectionFailure(repository: Repository, error: Error) -> RepositoryInspectionFailure {
        if let apiError = error as? GitHubAPIError {
            switch apiError {
            case .unauthorized:
                return RepositoryInspectionFailure(
                    repository: repository,
                    errorDescription: apiError.localizedDescription,
                    statusCode: 401,
                    isRateLimited: false,
                    isUnauthorized: true
                )
            case .httpError(let statusCode, _):
                return RepositoryInspectionFailure(
                    repository: repository,
                    errorDescription: apiError.localizedDescription,
                    statusCode: statusCode,
                    isRateLimited: statusCode == 403 || statusCode == 429,
                    isUnauthorized: statusCode == 401
                )
            default:
                return RepositoryInspectionFailure(
                    repository: repository,
                    errorDescription: apiError.localizedDescription
                )
            }
        }
        return RepositoryInspectionFailure(
            repository: repository,
            errorDescription: error.localizedDescription
        )
    }
}
