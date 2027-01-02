import Foundation

public enum WorkflowTakeoverError: Error, LocalizedError, Equatable, Sendable {
    case noChangesNeeded
    case invalidRepositoryName(String)

    public var errorDescription: String? {
        switch self {
        case .noChangesNeeded:
            return "该工作流已完成本地优先路由配置，或不包含 macOS 作业。"
        case .invalidRepositoryName(let name):
            return "无效的仓库名称：\(name)"
        }
    }
}

public struct WorkflowTakeoverService: Sendable {
    public static let branchPrefix = "local-runner/enable-"
    public static let batchTakeoverBranch = "local-runner/enable-batch"
    public static let rollbackBranchPrefix = "local-runner/rollback-"
    public static let batchRollbackBranch = "local-runner/rollback-batch"
    public static let labelSyncBranch = "local-runner/sync-label"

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
        maxConcurrentFileFetches: Int = 4,
        includeManagedPullRequests: Bool = false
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

        // 3. 仅当存在未接管且含 macOS 任务的工作流，或显式要求检查托管 PR（回滚/标签同步）时才查询开放 PR 列表
        let needsOpenPRCheck = parsedEntries.contains { !$0.isAlreadyManaged && $0.hasMacOSJobs }
            || (includeManagedPullRequests && parsedEntries.contains(where: \.isAlreadyManaged))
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

        let pendingBatchTakeoverPR = openPRs.first { pr in
            Self.matchesTakeoverBranch(pr.head.ref, expectedBranch: Self.batchTakeoverBranch)
        }
        let pendingRollbackPR = openPRs.first { pr in
            Self.classifyPullRequestBranch(pr.head.ref) == .rollback
        }
        let pendingLabelSyncPR = openPRs.first { pr in
            Self.matchesTakeoverBranch(pr.head.ref, expectedBranch: Self.labelSyncBranch)
        }

        let workflows: [DiscoveredWorkflow] = parsedEntries.map { entry in
            let expectedBranch = takeoverBranchName(for: entry.name)
            let pendingPR = openPRs.first { pr in
                Self.matchesTakeoverBranch(pr.head.ref, expectedBranch: expectedBranch)
            } ?? (entry.hasMacOSJobs ? pendingBatchTakeoverPR : nil)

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
            inspectionWarnings: warnings,
            pendingBatchTakeoverPR: pendingBatchTakeoverPR,
            pendingRollbackPR: pendingRollbackPR,
            pendingLabelSyncPR: pendingLabelSyncPR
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

    /// 预览单个工作流回滚至原生 GitHub 托管运行器后的 Diff。
    public func previewRollback(workflow: DiscoveredWorkflow) -> WorkflowPatchResult {
        patcher.unpatch(
            yaml: workflow.content,
            workflowPath: workflow.path,
            includeDiff: true
        )
    }

    /// 预览已接管工作流更新运行器标签后的 Diff。
    public func previewLabelSync(
        workflow: DiscoveredWorkflow,
        newRunnerLabel: String
    ) -> WorkflowPatchResult {
        patcher.updateRunnerLabel(
            yaml: workflow.content,
            workflowPath: workflow.path,
            newRunnerLabel: newRunnerLabel,
            includeDiff: true
        )
    }

    public func createTakeoverPullRequest(
        repository: Repository,
        workflow: DiscoveredWorkflow,
        runnerLabel: String = AppSettings.defaultRunnerLabel,
        precomputedPatch: WorkflowPatchResult? = nil
    ) async throws -> PullRequestSummary {
        let owner = repository.owner.login
        let repo = repository.name
        let baseBranch = repository.defaultBranch

        // 创建分支前重新拉取默认分支上的最新工作流内容与 SHA，避免基于陈旧缓存提交导致 409/422 冲突
        var latestContent = workflow.content
        var latestSHA = workflow.sha
        if let freshItem = try? await apiClient.getFileContent(
            owner: owner,
            repo: repo,
            path: workflow.path,
            ref: baseBranch
        ) {
            if let decoded = freshItem.decodedUTF8Content, !decoded.isEmpty {
                latestContent = decoded
            }
            if !freshItem.sha.isEmpty {
                latestSHA = freshItem.sha
            }
        }

        let patchResult: WorkflowPatchResult
        if let precomputedPatch, latestContent == workflow.content {
            patchResult = precomputedPatch
        } else {
            patchResult = patcher.patch(
                yaml: latestContent,
                workflowPath: workflow.path,
                runnerLabel: runnerLabel,
                includeDiff: false
            )
        }
        guard patchResult.changed else {
            throw WorkflowTakeoverError.noChangesNeeded
        }

        let baseSHA = try await apiClient.getBranchSHA(owner: owner, repo: repo, branch: baseBranch)

        let baseBranchName = takeoverBranchName(for: workflow.name)
        let branchName = try await createBranchWithConflictFallback(
            owner: owner,
            repo: repo,
            baseBranchName: baseBranchName,
            fromSHA: baseSHA
        )

        do {
            try await apiClient.updateFile(
                owner: owner,
                repo: repo,
                path: workflow.path,
                content: patchResult.patchedContent,
                sha: latestSHA,
                branch: branchName,
                message: "ci: 为 \(workflow.name) 启用本地优先 macOS 运行器路由"
            )

            let jobsList = patchResult.patchedJobNames.map { "- `\($0)`" }.joined(separator: "\n")
            let body = """
            ## 启用本地优先 macOS 运行器路由

            此一次性 Pull Request 将更新 `\(workflow.path)`，以支持在本地 Mac 运行器与 GitHub 托管的 macOS 云端运行器之间实现零接触自动切换。

            ### 工作原理
            - 新增轻量级 `\(WorkflowAnalyzer.resolverJobName)` 预检作业，自动检查仓库 Actions 变量 `vars.\(AppSettings.actionsVariableName) == 'true'`，并自动阻止外部 Fork 的 Pull Request 使用本地自托管运行器。
            - 可选进阶配置：如需在云端额外检测本地运行器是否实时在线，可按需在仓库 Secrets 中配置 `secrets.LOCAL_RUNNER_CHECK_TOKEN`（不配置亦可正常按总开关切换）。
            - 开启本地运行器时，以下 macOS 作业将自动路由至 `["self-hosted", "macOS", "\(runnerLabel)"]`；关闭或离线时自动回退至原始 GitHub 托管 macOS 运行器标签：
            \(jobsList)

            合并此 PR 后，您无需再次修改工作流 YAML 文件，只需在 **GithubRunner** 桌面应用中切换总开关即可。
            """

            return try await apiClient.createPullRequest(
                owner: owner,
                repo: repo,
                title: "ci: 为 \(workflow.name) 启用本地优先 macOS 运行器",
                body: body,
                head: branchName,
                base: baseBranch
            )
        } catch {
            // 更新文件或创建 PR 失败时，尽力回滚刚创建的临时分支，同时绝不掩盖原始错误
            try? await apiClient.deleteBranch(owner: owner, repo: repo, branchName: branchName)
            throw error
        }
    }

    /// 单分支多文件批量接管 PR：在一个分支上顺序提交所有选中工作流的补丁并创建汇总 PR。
    public func createBatchTakeoverPullRequest(
        repository: Repository,
        workflows: [DiscoveredWorkflow],
        runnerLabel: String = AppSettings.defaultRunnerLabel
    ) async throws -> PullRequestSummary {
        let safeLabel = RunnerLabelPolicy.sanitizedOrDefault(runnerLabel)
        let baseBranchName = workflows.count == 1 ? takeoverBranchName(for: workflows[0].name) : Self.batchTakeoverBranch
        return try await executeMultiFileWorkflowPR(
            repository: repository,
            workflows: workflows,
            baseBranchName: baseBranchName,
            commitMessage: { "ci: 为 \($0.name) 启用本地优先 macOS 运行器路由" },
            transform: { workflow, latestContent in
                self.patcher.patch(
                    yaml: latestContent,
                    workflowPath: workflow.path,
                    runnerLabel: safeLabel,
                    includeDiff: false
                )
            },
            prTitle: { updated in
                if updated.count == 1 {
                    return "ci: 为 \(updated[0].workflow.name) 启用本地优先 macOS 运行器"
                }
                return "ci: 批量为 \(updated.count) 个工作流启用本地优先 macOS 运行器"
            },
            prBody: { updated in
                let fileSections = updated.map { item -> String in
                    let jobs = item.result.patchedJobNames.map { "`\($0)`" }.joined(separator: "、")
                    return "- `\(item.workflow.path)`：接管作业 \(jobs)"
                }.joined(separator: "\n")
                return """
                ## 批量启用本地优先 macOS 运行器路由

                此汇总 Pull Request 将同时更新以下 \(updated.count) 个工作流文件，以支持在本地 Mac 运行器与 GitHub 云端 macOS 运行器之间零接触切换：

                \(fileSections)

                ### 路由说明
                - 自动注入 `\(WorkflowAnalyzer.resolverJobName)` 预检作业，依据 `vars.\(AppSettings.actionsVariableName) == 'true'` 与同源防 Fork 校验决定是否路由至本地 `["self-hosted", "macOS", "\(safeLabel)"]`。
                - 合并此 PR 后，只需在 **GithubRunner** 桌面应用中切换开关即可生效。
                """
            }
        )
    }

    /// 单分支单/多文件回滚 PR：将已接管工作流还原至原生 GitHub 托管 macOS 运行器。
    public func createRollbackPullRequest(
        repository: Repository,
        workflows: [DiscoveredWorkflow]
    ) async throws -> PullRequestSummary {
        let baseBranchName = workflows.count == 1 ? rollbackBranchName(for: workflows[0].name) : Self.batchRollbackBranch
        return try await executeMultiFileWorkflowPR(
            repository: repository,
            workflows: workflows,
            baseBranchName: baseBranchName,
            commitMessage: { "ci: 回滚 \($0.name) 至原生 GitHub 托管 macOS 运行器" },
            transform: { workflow, latestContent in
                self.patcher.unpatch(
                    yaml: latestContent,
                    workflowPath: workflow.path,
                    includeDiff: false
                )
            },
            prTitle: { updated in
                if updated.count == 1 {
                    return "ci: 回滚 \(updated[0].workflow.name) 的本地运行器接管配置"
                }
                return "ci: 批量回滚 \(updated.count) 个工作流的本地运行器接管配置"
            },
            prBody: { updated in
                let fileSections = updated.map { item -> String in
                    let jobs = item.result.patchedJobNames.map { "`\($0)`" }.joined(separator: "、")
                    let skippedNote = item.result.skippedJobs.isEmpty
                        ? ""
                        : "（保守跳过 \(item.result.skippedJobs.count) 个手动修改作业）"
                    return "- `\(item.workflow.path)`：已还原作业 \(jobs)\(skippedNote)"
                }.joined(separator: "\n")
                return """
                ## 回滚本地优先 macOS 运行器配置

                此 Pull Request 将以下 \(updated.count) 个工作流还原至原始 GitHub 托管 macOS 运行器标签，并清理托管注入的 `\(WorkflowAnalyzer.resolverJobName)` 预检作业与依赖：

                \(fileSections)

                合并后，上述工作流将恢复为默认 GitHub 云端运行器配置。
                """
            }
        )
    }

    /// 单分支多文件标签同步 PR：在运行器自定义标签变更后批量同步所有已接管工作流。
    public func createLabelSyncPullRequest(
        repository: Repository,
        workflows: [DiscoveredWorkflow],
        newRunnerLabel: String
    ) async throws -> PullRequestSummary {
        let safeLabel = RunnerLabelPolicy.sanitizedOrDefault(newRunnerLabel)
        return try await executeMultiFileWorkflowPR(
            repository: repository,
            workflows: workflows,
            baseBranchName: Self.labelSyncBranch,
            commitMessage: { "ci: 同步 \($0.name) 的本地运行器标签为 \(safeLabel)" },
            transform: { workflow, latestContent in
                self.patcher.updateRunnerLabel(
                    yaml: latestContent,
                    workflowPath: workflow.path,
                    newRunnerLabel: safeLabel,
                    includeDiff: false
                )
            },
            prTitle: { updated in
                "ci: 同步 \(updated.count) 个工作流的本地运行器标签为 \(safeLabel)"
            },
            prBody: { updated in
                let fileSections = updated.map { item -> String in
                    "- `\(item.workflow.path)`"
                }.joined(separator: "\n")
                return """
                ## 同步本地 macOS 运行器标签

                此 Pull Request 将以下 \(updated.count) 个已接管工作流中的本地运行器标签统一更新为 `\(safeLabel)`（保持原有 `needs` 依赖与云端回退标签不变）：

                \(fileSections)
                """
            }
        )
    }

    /// 根据分支名识别开放 PR 的托管操作类型（接管 / 回滚 / 标签同步）。
    public static func classifyPullRequestBranch(_ ref: String) -> WorkflowPullRequestKind? {
        if matchesTakeoverBranch(ref, expectedBranch: batchRollbackBranch) || ref.hasPrefix(rollbackBranchPrefix) {
            return .rollback
        }
        if matchesTakeoverBranch(ref, expectedBranch: labelSyncBranch) {
            return .labelSync
        }
        if matchesTakeoverBranch(ref, expectedBranch: batchTakeoverBranch) || ref.hasPrefix(branchPrefix) {
            return .takeover
        }
        return nil
    }

    public func rollbackBranchName(for workflowFilename: String) -> String {
        let base = workflowFilename
            .replacingOccurrences(of: ".yaml", with: "")
            .replacingOccurrences(of: ".yml", with: "")
            .lowercased()
            .map { ch -> Character in
                (ch.isLetter || ch.isNumber || ch == "-") ? ch : "-"
            }
        let sanitized = String(base).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return "\(Self.rollbackBranchPrefix)\(sanitized.isEmpty ? "workflow" : sanitized)"
    }

    private func executeMultiFileWorkflowPR(
        repository: Repository,
        workflows: [DiscoveredWorkflow],
        baseBranchName: String,
        commitMessage: (DiscoveredWorkflow) -> String,
        transform: (DiscoveredWorkflow, String) -> WorkflowPatchResult,
        prTitle: ([(workflow: DiscoveredWorkflow, result: WorkflowPatchResult)]) -> String,
        prBody: ([(workflow: DiscoveredWorkflow, result: WorkflowPatchResult)]) -> String
    ) async throws -> PullRequestSummary {
        guard !workflows.isEmpty else {
            throw WorkflowTakeoverError.noChangesNeeded
        }

        let owner = repository.owner.login
        let repo = repository.name
        let baseBranch = repository.defaultBranch

        // 1. 顺序拉取默认分支最新内容与 SHA，并计算实际需要变更的工作流集合
        var preparedUpdates: [(workflow: DiscoveredWorkflow, latestSHA: String, result: WorkflowPatchResult)] = []
        for workflow in workflows {
            var latestContent = workflow.content
            var latestSHA = workflow.sha
            if let freshItem = try? await apiClient.getFileContent(
                owner: owner,
                repo: repo,
                path: workflow.path,
                ref: baseBranch
            ) {
                if let decoded = freshItem.decodedUTF8Content, !decoded.isEmpty {
                    latestContent = decoded
                }
                if !freshItem.sha.isEmpty {
                    latestSHA = freshItem.sha
                }
            }

            let patchResult = transform(workflow, latestContent)
            if patchResult.changed {
                preparedUpdates.append((workflow, latestSHA, patchResult))
            }
        }

        guard !preparedUpdates.isEmpty else {
            throw WorkflowTakeoverError.noChangesNeeded
        }

        // 2. 创建单条工作分支，并在同一分支上顺序提交每个文件；任一步骤失败时自动清理该临时分支
        let baseSHA = try await apiClient.getBranchSHA(owner: owner, repo: repo, branch: baseBranch)
        let branchName = try await createBranchWithConflictFallback(
            owner: owner,
            repo: repo,
            baseBranchName: baseBranchName,
            fromSHA: baseSHA
        )

        do {
            for item in preparedUpdates {
                try await apiClient.updateFile(
                    owner: owner,
                    repo: repo,
                    path: item.workflow.path,
                    content: item.result.patchedContent,
                    sha: item.latestSHA,
                    branch: branchName,
                    message: commitMessage(item.workflow)
                )
            }

            let summaryItems = preparedUpdates.map { (workflow: $0.workflow, result: $0.result) }
            return try await apiClient.createPullRequest(
                owner: owner,
                repo: repo,
                title: prTitle(summaryItems),
                body: prBody(summaryItems),
                head: branchName,
                base: baseBranch
            )
        } catch {
            try? await apiClient.deleteBranch(owner: owner, repo: repo, branchName: branchName)
            throw error
        }
    }

    /// 精确匹配接管分支名：仅允许完全相等、`-<14位UTC时间戳>` 或 `-<14位UTC时间戳>-<6位十六进制>`，
    /// 避免 `ci.yml` 的分支前缀误匹配 `ci-release.yml`。
    public static func matchesTakeoverBranch(_ candidateRef: String, expectedBranch: String) -> Bool {
        if candidateRef == expectedBranch {
            return true
        }
        let prefix = expectedBranch + "-"
        guard candidateRef.hasPrefix(prefix) else {
            return false
        }
        let suffix = String(candidateRef.dropFirst(prefix.count))
        return suffix.range(of: #"^[0-9]{14}(-[0-9a-f]{6})?$"#, options: .regularExpression) != nil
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
        var results = [ParsedWorkflowEntry?](repeating: nil, count: items.count)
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
            case .rateLimited(let statusCode, _, _, _):
                return RepositoryInspectionFailure(
                    repository: repository,
                    errorDescription: apiError.localizedDescription,
                    statusCode: statusCode,
                    isRateLimited: true,
                    isUnauthorized: false
                )
            case .httpError(let statusCode, _):
                return RepositoryInspectionFailure(
                    repository: repository,
                    errorDescription: apiError.localizedDescription,
                    statusCode: statusCode,
                    isRateLimited: false,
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
