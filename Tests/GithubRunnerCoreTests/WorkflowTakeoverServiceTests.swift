import XCTest
import Foundation
@testable import GithubRunnerCore

final class WorkflowTakeoverServiceTests: XCTestCase {
    private let sampleUnmanagedYAML = """
    name: Mac CI
    on: [push, pull_request]
    jobs:
      build:
        runs-on: macos-15
        steps:
          - run: swift test
    """

    private let sampleManagedYAML = """
    name: Mac CI
    on: [push, pull_request]
    jobs:
      # managed-by: github-local-runner
      resolve-macos-runner:
        runs-on: ubuntu-latest
        outputs:
          use_local: ${{ steps.check.outputs.use_local }}
        steps:
          - id: check
            run: echo "use_local=true" >> "$GITHUB_OUTPUT"
      build:
        needs: resolve-macos-runner
        runs-on: ${{ needs.resolve-macos-runner.outputs.use_local == 'true' && fromJSON('["self-hosted", "macOS", "local-mac-runner"]') || 'macos-15' }}
        steps:
          - run: swift test
    """

    private func makeRepo(id: Int = 1, owner: String = "acme", name: String = "demo") -> Repository {
        Repository(
            id: id,
            name: name,
            fullName: "\(owner)/\(name)",
            owner: RepositoryOwner(login: owner),
            isPrivate: false,
            defaultBranch: "main",
            htmlURL: URL(string: "https://github.com/\(owner)/\(name)")!
        )
    }

    private func makeWorkflow(name: String = "ci.yml", yaml: String? = nil) -> DiscoveredWorkflow {
        let content = yaml ?? sampleUnmanagedYAML
        return DiscoveredWorkflow(
            repositoryFullName: "acme/demo",
            name: name,
            path: ".github/workflows/\(name)",
            sha: "blobsha-\(name)",
            content: content,
            macOSJobs: [MacOSJobMatch(jobName: "build", originalRunsOn: "macos-15")],
            status: .unmanaged
        )
    }

    func testCreateTakeoverPRFallsBackToTimestampedBranchOnHTTP422() async throws {
        let client = ScriptedTakeoverAPIClient()
        await client.setBranchConflicts(Set(["local-runner/enable-ci"]))

        let service = WorkflowTakeoverService(apiClient: client)
        let pr = try await service.createTakeoverPullRequest(
            repository: makeRepo(),
            workflow: makeWorkflow()
        )

        let attempted = await client.attemptedBranches
        XCTAssertEqual(attempted.count, 2)
        XCTAssertEqual(attempted[0], "local-runner/enable-ci")
        XCTAssertTrue(attempted[1].hasPrefix("local-runner/enable-ci-"))
        XCTAssertEqual(pr.head.ref, attempted[1])

        let updated = await client.updatedFiles
        XCTAssertEqual(updated.count, 1)
        XCTAssertEqual(updated[0].branch, attempted[1])
    }

    func testCreateTakeoverPRPropagatesNon422BranchErrorsImmediately() async {
        let client = ScriptedTakeoverAPIClient()
        await client.setBranchError(GitHubAPIError.httpError(statusCode: 403, message: "Forbidden"))

        let service = WorkflowTakeoverService(apiClient: client)
        do {
            _ = try await service.createTakeoverPullRequest(
                repository: makeRepo(),
                workflow: makeWorkflow()
            )
            XCTFail("Expected HTTP 403 error")
        } catch let error as GitHubAPIError {
            XCTAssertEqual(error, .httpError(statusCode: 403, message: "Forbidden"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let attempted = await client.attemptedBranches
        XCTAssertEqual(attempted.count, 1)
    }

    func testInspectRepositorySkipsPullsAndVariablesWhenNoWorkflowsExist() async throws {
        let client = ScriptedTakeoverAPIClient()
        let service = WorkflowTakeoverService(apiClient: client)

        let state = try await service.inspectRepository(makeRepo())
        XCTAssertTrue(state.workflows.isEmpty)
        XCTAssertEqual(state.variableState, .unset)
        XCTAssertTrue(state.inspectionWarnings.isEmpty)

        let prCalls = await client.openPRCallCount
        let varCalls = await client.variableCallCount
        XCTAssertEqual(prCalls, 0)
        XCTAssertEqual(varCalls, 0)
    }

    func testInspectRepositorySkipsPullsWhenAllWorkflowsAreManaged() async throws {
        let client = ScriptedTakeoverAPIClient()
        let item = GitHubContentItem(name: "ci.yml", path: ".github/workflows/ci.yml", sha: "sha-managed", type: "file")
        await client.setWorkflowFiles(for: "acme/demo", items: [item])
        await client.setFileContent(
            for: "acme/demo:.github/workflows/ci.yml",
            item: GitHubContentItem(
                name: "ci.yml",
                path: ".github/workflows/ci.yml",
                sha: "sha-managed",
                type: "file",
                content: Data(sampleManagedYAML.utf8).base64EncodedString(),
                encoding: "base64"
            )
        )

        let service = WorkflowTakeoverService(apiClient: client)
        let state = try await service.inspectRepository(makeRepo())
        XCTAssertEqual(state.workflows.count, 1)
        XCTAssertEqual(state.workflows[0].status, .managed)

        let prCalls = await client.openPRCallCount
        XCTAssertEqual(prCalls, 0)
    }

    func testInspectRepositoryUsesSHACacheAndRefreshesPRStatusForUnmanagedWorkflows() async throws {
        let client = ScriptedTakeoverAPIClient()
        let item = GitHubContentItem(name: "ci.yml", path: ".github/workflows/ci.yml", sha: "sha-v1", type: "file")
        await client.setWorkflowFiles(for: "acme/demo", items: [item])
        await client.setFileContent(
            for: "acme/demo:.github/workflows/ci.yml",
            item: GitHubContentItem(
                name: "ci.yml",
                path: ".github/workflows/ci.yml",
                sha: "sha-v1",
                type: "file",
                content: Data(sampleUnmanagedYAML.utf8).base64EncodedString(),
                encoding: "base64"
            )
        )

        let service = WorkflowTakeoverService(apiClient: client)
        let repo = makeRepo()

        // 首次检查：命中网络拉取
        let first = try await service.inspectRepository(repo)
        XCTAssertEqual(first.workflows.count, 1)
        XCTAssertEqual(first.workflows[0].status, .unmanaged)
        let callsAfterFirst = await client.fileContentCallCount
        XCTAssertEqual(callsAfterFirst, 1)

        // 第二次检查：SHA 不变，但外部新建了开放接管 PR
        let openPR = PullRequestSummary(
            id: 77,
            number: 77,
            title: "Enable local runner",
            state: "open",
            htmlURL: URL(string: "https://github.com/acme/demo/pull/77")!,
            head: PullRequestRef(ref: "local-runner/enable-ci-20260101000000", sha: "headsha"),
            base: PullRequestRef(ref: "main", sha: "basesha")
        )
        await client.setOpenPRs(for: "acme/demo", prs: [openPR])

        let cachedMap = Dictionary(uniqueKeysWithValues: first.workflows.map { ($0.path, $0) })
        let second = try await service.inspectRepository(repo, cachedWorkflowsByPath: cachedMap)
        let callsAfterSecond = await client.fileContentCallCount
        XCTAssertEqual(callsAfterSecond, 1, "SHA 未变化时不应再次调用 getFileContent")
        XCTAssertEqual(second.workflows[0].status, .prPending(openPR))

        // 第三次检查：SHA 变化时应重新拉取并解析
        let updatedItem = GitHubContentItem(name: "ci.yml", path: ".github/workflows/ci.yml", sha: "sha-v2", type: "file")
        await client.setWorkflowFiles(for: "acme/demo", items: [updatedItem])
        await client.setFileContent(
            for: "acme/demo:.github/workflows/ci.yml",
            item: GitHubContentItem(
                name: "ci.yml",
                path: ".github/workflows/ci.yml",
                sha: "sha-v2",
                type: "file",
                content: Data(sampleManagedYAML.utf8).base64EncodedString(),
                encoding: "base64"
            )
        )

        let third = try await service.inspectRepository(repo, cachedWorkflowsByPath: cachedMap)
        let callsAfterThird = await client.fileContentCallCount
        XCTAssertEqual(callsAfterThird, 2)
        XCTAssertEqual(third.workflows[0].status, .managed)
    }

    func testInspectRepositoryBoundsFileFetchConcurrencyAndPreservesOrder() async throws {
        let client = ScriptedTakeoverAPIClient()
        await client.setFileFetchDelayNanoseconds(20_000_000)

        var items: [GitHubContentItem] = []
        for idx in 0..<8 {
            let name = "wf-\(idx).yml"
            let path = ".github/workflows/\(name)"
            items.append(GitHubContentItem(name: name, path: path, sha: "sha-\(idx)", type: "file"))
            await client.setFileContent(
                for: "acme/demo:\(path)",
                item: GitHubContentItem(
                    name: name,
                    path: path,
                    sha: "sha-\(idx)",
                    type: "file",
                    content: Data(sampleManagedYAML.utf8).base64EncodedString(),
                    encoding: "base64"
                )
            )
        }
        await client.setWorkflowFiles(for: "acme/demo", items: items)

        let service = WorkflowTakeoverService(apiClient: client)
        let state = try await service.inspectRepository(makeRepo(), maxConcurrentFileFetches: 3)

        XCTAssertEqual(state.workflows.map(\.name), items.map(\.name))
        let maxConcurrent = await client.maxConcurrentFileFetches
        XCTAssertLessThanOrEqual(maxConcurrent, 3)
        XCTAssertGreaterThanOrEqual(maxConcurrent, 1)
    }

    func testInspectRepositorySurfacesVariableAndPullRequestErrorsAsWarnings() async throws {
        let client = ScriptedTakeoverAPIClient()
        let item = GitHubContentItem(name: "ci.yml", path: ".github/workflows/ci.yml", sha: "sha-1", type: "file")
        await client.setWorkflowFiles(for: "acme/demo", items: [item])
        await client.setFileContent(
            for: "acme/demo:.github/workflows/ci.yml",
            item: GitHubContentItem(
                name: "ci.yml",
                path: ".github/workflows/ci.yml",
                sha: "sha-1",
                type: "file",
                content: Data(sampleUnmanagedYAML.utf8).base64EncodedString(),
                encoding: "base64"
            )
        )
        await client.setVariableError(GitHubAPIError.httpError(statusCode: 403, message: "Forbidden"))
        await client.setOpenPRError(GitHubAPIError.httpError(statusCode: 500, message: "Server error"))

        let service = WorkflowTakeoverService(apiClient: client)
        let state = try await service.inspectRepository(makeRepo())

        XCTAssertEqual(state.variableState, .unknown)
        XCTAssertEqual(state.workflows.count, 1)
        XCTAssertEqual(state.inspectionWarnings.count, 2)
    }

    func testInspectRepositoriesBoundsConcurrencyAndCollectsPartialFailures() async {
        let client = ScriptedTakeoverAPIClient()
        await client.setWorkflowListDelayNanoseconds(15_000_000)

        let repos = (1...10).map { makeRepo(id: $0, owner: "acme", name: "repo-\($0)") }
        await client.setWorkflowListError(
            for: "acme/repo-3",
            error: GitHubAPIError.rateLimited(statusCode: 403, message: "Rate limit", retryAfterSeconds: 60, resetAt: nil)
        )
        await client.setWorkflowListError(
            for: "acme/repo-5",
            error: GitHubAPIError.httpError(statusCode: 403, message: "Forbidden")
        )
        await client.setWorkflowListError(for: "acme/repo-7", error: GitHubAPIError.unauthorized)

        let service = WorkflowTakeoverService(apiClient: client)
        let result = await service.inspectRepositories(repos, maxConcurrentRepositories: 3)

        XCTAssertEqual(result.states.count, 7)
        XCTAssertEqual(result.failures.count, 3)
        XCTAssertTrue(result.failures.contains { $0.repository.fullName == "acme/repo-3" && $0.isRateLimited })
        XCTAssertTrue(result.failures.contains { $0.repository.fullName == "acme/repo-5" && !$0.isRateLimited && $0.statusCode == 403 })
        XCTAssertTrue(result.failures.contains { $0.repository.fullName == "acme/repo-7" && $0.isUnauthorized })

        let peakConcurrency = await client.maxConcurrentWorkflowListCalls
        XCTAssertLessThanOrEqual(peakConcurrency, 3)
    }

    func testExactTakeoverBranchMatchingAndRollbackOnUpdateFailure() async throws {
        // 1. 精确分支匹配：ci 不会误匹配 ci-release 的分支
        XCTAssertTrue(
            WorkflowTakeoverService.matchesTakeoverBranch(
                "github-runner/takeover-ci",
                expectedBranch: "github-runner/takeover-ci"
            )
        )
        XCTAssertTrue(
            WorkflowTakeoverService.matchesTakeoverBranch(
                "github-runner/takeover-ci-20260401123045",
                expectedBranch: "github-runner/takeover-ci"
            )
        )
        XCTAssertTrue(
            WorkflowTakeoverService.matchesTakeoverBranch(
                "github-runner/takeover-ci-20260401123045-a1b2c3",
                expectedBranch: "github-runner/takeover-ci"
            )
        )
        XCTAssertFalse(
            WorkflowTakeoverService.matchesTakeoverBranch(
                "github-runner/takeover-ci-release",
                expectedBranch: "github-runner/takeover-ci"
            )
        )

        // 2. 创建 PR 前重拉最新 SHA，且 updateFile 失败时自动清理孤儿分支并保留原始错误
        let client = ScriptedTakeoverAPIClient()
        await client.setFileContent(
            for: "acme/demo:.github/workflows/ci.yml",
            item: GitHubContentItem(
                name: "ci.yml",
                path: ".github/workflows/ci.yml",
                sha: "latest-sha-999",
                type: "file",
                content: Data(sampleUnmanagedYAML.utf8).base64EncodedString(),
                encoding: "base64"
            )
        )
        await client.setUpdateFileError(GitHubAPIError.httpError(statusCode: 409, message: "Conflict"))

        let staleWorkflow = DiscoveredWorkflow(
            repositoryFullName: "acme/demo",
            name: "ci.yml",
            path: ".github/workflows/ci.yml",
            sha: "stale-sha-001",
            content: sampleUnmanagedYAML,
            macOSJobs: [MacOSJobMatch(jobName: "build", originalRunsOn: "macos-14")],
            status: .unmanaged
        )

        let service = WorkflowTakeoverService(apiClient: client)
        do {
            _ = try await service.createTakeoverPullRequest(
                repository: makeRepo(),
                workflow: staleWorkflow,
                runnerLabel: "local-mac-runner"
            )
            XCTFail("Expected updateFile error to propagate")
        } catch let GitHubAPIError.httpError(statusCode, _) {
            XCTAssertEqual(statusCode, 409)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let deletedBranches = await client.deletedBranches
        XCTAssertEqual(deletedBranches, ["local-runner/enable-ci"])
    }
}

private actor ScriptedTakeoverAPIClient: GitHubAPIClient {
    var workflowFilesByRepo: [String: [GitHubContentItem]] = [:]
    var fileContentsByKey: [String: GitHubContentItem] = [:]
    var openPRsByRepo: [String: [PullRequestSummary]] = [:]
    var branchConflicts: Set<String> = []
    var branchError: Error?
    var updateFileError: Error?
    var variableError: Error?
    var openPRError: Error?
    var workflowListErrorsByRepo: [String: Error] = [:]

    var attemptedBranches: [String] = []
    var deletedBranches: [String] = []
    var updatedFiles: [(path: String, content: String, branch: String)] = []
    var openPRCallCount = 0
    var variableCallCount = 0
    var fileContentCallCount = 0

    var fileFetchDelayNanoseconds: UInt64 = 0
    var workflowListDelayNanoseconds: UInt64 = 0
    var activeFileFetches = 0
    var maxConcurrentFileFetches = 0
    var activeWorkflowListCalls = 0
    var maxConcurrentWorkflowListCalls = 0

    func setWorkflowFiles(for repoFullName: String, items: [GitHubContentItem]) {
        workflowFilesByRepo[repoFullName] = items
    }

    func setFileContent(for key: String, item: GitHubContentItem) {
        fileContentsByKey[key] = item
    }

    func setOpenPRs(for repoFullName: String, prs: [PullRequestSummary]) {
        openPRsByRepo[repoFullName] = prs
    }

    func setBranchConflicts(_ names: Set<String>) {
        branchConflicts = names
    }

    func setBranchError(_ error: Error?) {
        branchError = error
    }

    func setUpdateFileError(_ error: Error?) {
        updateFileError = error
    }

    func setVariableError(_ error: Error?) {
        variableError = error
    }

    func setOpenPRError(_ error: Error?) {
        openPRError = error
    }

    func setWorkflowListError(for repoFullName: String, error: Error) {
        workflowListErrorsByRepo[repoFullName] = error
    }

    func setFileFetchDelayNanoseconds(_ delay: UInt64) {
        fileFetchDelayNanoseconds = delay
    }

    func setWorkflowListDelayNanoseconds(_ delay: UInt64) {
        workflowListDelayNanoseconds = delay
    }

    func validateToken() async throws -> GitHubUser {
        GitHubUser(id: 1, login: "acme")
    }

    func listRepositories(page: Int, perPage: Int) async throws -> [Repository] { [] }

    func listWorkflowFiles(owner: String, repo: String) async throws -> [GitHubContentItem] {
        activeWorkflowListCalls += 1
        maxConcurrentWorkflowListCalls = max(maxConcurrentWorkflowListCalls, activeWorkflowListCalls)
        defer { activeWorkflowListCalls -= 1 }

        if workflowListDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: workflowListDelayNanoseconds)
        }
        let key = "\(owner)/\(repo)"
        if let err = workflowListErrorsByRepo[key] {
            throw err
        }
        return workflowFilesByRepo[key] ?? []
    }

    func getFileContent(owner: String, repo: String, path: String, ref: String?) async throws -> GitHubContentItem {
        fileContentCallCount += 1
        activeFileFetches += 1
        maxConcurrentFileFetches = max(maxConcurrentFileFetches, activeFileFetches)
        defer { activeFileFetches -= 1 }

        if fileFetchDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: fileFetchDelayNanoseconds)
        }
        let key = "\(owner)/\(repo):\(path)"
        if let item = fileContentsByKey[key] {
            return item
        }
        throw GitHubAPIError.notFound(path)
    }

    func listOpenPullRequests(owner: String, repo: String) async throws -> [PullRequestSummary] {
        openPRCallCount += 1
        if let openPRError {
            throw openPRError
        }
        return openPRsByRepo["\(owner)/\(repo)"] ?? []
    }

    func getActionsVariable(owner: String, repo: String, name: String) async throws -> ActionsVariable? {
        variableCallCount += 1
        if let variableError {
            throw variableError
        }
        return nil
    }

    func upsertActionsVariable(owner: String, repo: String, name: String, value: String) async throws {}

    func getBranchSHA(owner: String, repo: String, branch: String) async throws -> String {
        "basesha123"
    }

    func createBranch(owner: String, repo: String, branchName: String, fromSHA: String) async throws {
        attemptedBranches.append(branchName)
        if let branchError {
            throw branchError
        }
        if branchConflicts.contains(branchName) {
            throw GitHubAPIError.httpError(statusCode: 422, message: "Reference already exists")
        }
    }

    func deleteBranch(owner: String, repo: String, branchName: String) async throws {
        deletedBranches.append(branchName)
    }

    func updateFile(
        owner: String,
        repo: String,
        path: String,
        content: String,
        sha: String,
        branch: String,
        message: String
    ) async throws {
        if let updateFileError {
            throw updateFileError
        }
        updatedFiles.append((path, content, branch))
    }

    func createPullRequest(
        owner: String,
        repo: String,
        title: String,
        body: String,
        head: String,
        base: String
    ) async throws -> PullRequestSummary {
        PullRequestSummary(
            id: 100,
            number: 100,
            title: title,
            state: "open",
            htmlURL: URL(string: "https://github.com/\(owner)/\(repo)/pull/100")!,
            head: PullRequestRef(ref: head, sha: "headsha"),
            base: PullRequestRef(ref: base, sha: "basesha123")
        )
    }

    func createRegistrationToken(owner: String, repo: String) async throws -> RunnerTokenResponse {
        RunnerTokenResponse(token: "REG")
    }

    func createRemoveToken(owner: String, repo: String) async throws -> RunnerTokenResponse {
        RunnerTokenResponse(token: "REM")
    }

    func listSelfHostedRunners(owner: String, repo: String) async throws -> [SelfHostedRunner] { [] }
    func deleteSelfHostedRunner(owner: String, repo: String, runnerID: Int) async throws {}
    func latestActionsRunnerRelease() async throws -> GitHubRelease {
        GitHubRelease(tagName: "v2.321.0", assets: [])
    }
}
