import XCTest
@testable import GithubRunnerCore

final class WorkflowAnalyzerAndPatcherTests: XCTestCase {
    private let analyzer = WorkflowAnalyzer()
    private let patcher = WorkflowPatcher()

    func testDetectsAndPatchesScalarMacOSJobIdempotently() {
        let yaml = """
        name: CI
        on: [push, pull_request]

        jobs:
          lint:
            runs-on: ubuntu-latest
            steps:
              - uses: actions/checkout@v4

          build-mac:
            needs: lint
            runs-on: macos-15
            steps:
              - uses: actions/checkout@v4
              - run: swift test
        """

        let analysis = analyzer.analyze(yaml: yaml)
        XCTAssertFalse(analysis.isAlreadyManaged)
        XCTAssertEqual(analysis.macOSJobs.count, 1)
        XCTAssertEqual(analysis.macOSJobs[0].jobName, "build-mac")
        XCTAssertEqual(analysis.macOSJobs[0].originalRunsOn, "macos-15")
        XCTAssertFalse(analysis.macOSJobs[0].isMatrix)

        let patchResult = patcher.patch(yaml: yaml, workflowPath: ".github/workflows/ci.yml")
        XCTAssertTrue(patchResult.changed)
        XCTAssertEqual(patchResult.patchedJobNames, ["build-mac"])
        XCTAssertTrue(patchResult.patchedContent.contains("# managed-by: github-local-runner"))
        XCTAssertTrue(patchResult.patchedContent.contains("resolve-macos-runner:"))
        XCTAssertTrue(patchResult.patchedContent.contains("vars.LOCAL_RUNNER_ENABLED"))
        XCTAssertTrue(patchResult.patchedContent.contains("needs: [resolve-macos-runner, lint]"))
        XCTAssertTrue(patchResult.patchedContent.contains("|| 'macos-15'"))
        // Unrelated Linux job remains untouched
        XCTAssertTrue(patchResult.patchedContent.contains("runs-on: ubuntu-latest"))
        XCTAssertTrue(patchResult.diff.contains("--- a/.github/workflows/ci.yml"))
        XCTAssertTrue(patchResult.diff.contains("+++ b/.github/workflows/ci.yml"))

        // Idempotency: patching already-patched YAML yields no changes
        let secondPass = patcher.patch(yaml: patchResult.patchedContent, workflowPath: ".github/workflows/ci.yml")
        XCTAssertFalse(secondPass.changed)
        XCTAssertEqual(secondPass.patchedContent, patchResult.patchedContent)
        XCTAssertEqual(secondPass.diff, "")

        let postAnalysis = analyzer.analyze(yaml: patchResult.patchedContent)
        XCTAssertTrue(postAnalysis.isAlreadyManaged)
    }

    func testDetectsAndPatchesMatrixMacOSWorkflowPreservingNonMacTargets() {
        let yaml = """
        name: Cross-Platform
        on: push
        jobs:
          test:
            strategy:
              matrix:
                os: [ubuntu-latest, macos-14]
            runs-on: ${{ matrix.os }}
            steps:
              - run: echo hello
        """

        let analysis = analyzer.analyze(yaml: yaml)
        XCTAssertEqual(analysis.macOSJobs.count, 1)
        XCTAssertTrue(analysis.macOSJobs[0].isMatrix)
        XCTAssertEqual(analysis.macOSJobs[0].matrixVariable, "matrix.os")

        let result = patcher.patch(yaml: yaml)
        XCTAssertTrue(result.changed)
        XCTAssertTrue(result.patchedContent.contains("needs: resolve-macos-runner"))
        XCTAssertTrue(result.patchedContent.contains("startsWith(matrix.os, 'macos')"))
        XCTAssertTrue(result.patchedContent.contains("|| matrix.os"))
    }

    func testDetectsInlineArrayMacOSLabel() {
        let yaml = """
        name: Array Runner
        on: push
        jobs:
          mac-job:
            needs: [prep, lint]
            runs-on: [macos-latest]
            steps:
              - run: swift build
        """

        let result = patcher.patch(yaml: yaml)
        XCTAssertTrue(result.changed)
        XCTAssertTrue(result.patchedContent.contains("needs: [resolve-macos-runner, prep, lint]"))
        XCTAssertTrue(result.patchedContent.contains("fromJSON('[\"macos-latest\"]')"))
    }

    func testIgnoresLinuxOnlyWorkflow() {
        let yaml = """
        name: Linux Only
        on: push
        jobs:
          test:
            runs-on: ubuntu-latest
            steps:
              - run: echo ok
        """

        let analysis = analyzer.analyze(yaml: yaml)
        XCTAssertFalse(analysis.hasMacOSJobs)
        let result = patcher.patch(yaml: yaml)
        XCTAssertFalse(result.changed)
        XCTAssertEqual(result.patchedContent, yaml)
    }

    func testWorkflowTakeoverServiceCreatesBranchCommitsAndOpensPR() async throws {
        let repo = Repository(
            id: 1,
            name: "demo",
            fullName: "acme/demo",
            owner: RepositoryOwner(login: "acme"),
            isPrivate: false,
            defaultBranch: "main",
            htmlURL: URL(string: "https://github.com/acme/demo")!
        )
        let workflowYAML = """
        name: Mac CI
        on: push
        jobs:
          build:
            runs-on: macos-15
            steps:
              - run: swift test
        """
        let workflow = DiscoveredWorkflow(
            repositoryFullName: "acme/demo",
            name: "mac-ci.yml",
            path: ".github/workflows/mac-ci.yml",
            sha: "blobsha123",
            content: workflowYAML,
            macOSJobs: [MacOSJobMatch(jobName: "build", originalRunsOn: "macos-15")],
            status: .unmanaged
        )

        let fakeAPI = FakeGitHubAPIClient()
        let service = WorkflowTakeoverService(apiClient: fakeAPI)
        let pr = try await service.createTakeoverPullRequest(repository: repo, workflow: workflow)

        XCTAssertEqual(pr.number, 99)
        XCTAssertEqual(fakeAPI.createdBranches, ["local-runner/enable-mac-ci"])
        XCTAssertEqual(fakeAPI.updatedFiles.count, 1)
        XCTAssertTrue(fakeAPI.updatedFiles[0].content.contains("resolve-macos-runner:"))
    }
}

final class FakeGitHubAPIClient: GitHubAPIClient, @unchecked Sendable {
    var variables: [String: String] = [:]
    var createdBranches: [String] = []
    var updatedFiles: [(path: String, content: String, branch: String)] = []
    var registrationTokenRequests = 0
    var removeTokenRequests = 0
    var deletedRunnerIDs: [Int] = []

    func validateToken() async throws -> GitHubUser {
        GitHubUser(id: 1, login: "acme")
    }

    func listRepositories(page: Int, perPage: Int) async throws -> [Repository] { [] }
    func listWorkflowFiles(owner: String, repo: String) async throws -> [GitHubContentItem] { [] }
    func getFileContent(owner: String, repo: String, path: String, ref: String?) async throws -> GitHubContentItem {
        GitHubContentItem(name: "ci.yml", path: path, sha: "abc", type: "file")
    }
    func listOpenPullRequests(owner: String, repo: String) async throws -> [PullRequestSummary] { [] }

    func getActionsVariable(owner: String, repo: String, name: String) async throws -> ActionsVariable? {
        guard let val = variables["\(owner)/\(repo):\(name)"] else { return nil }
        return ActionsVariable(name: name, value: val)
    }

    func upsertActionsVariable(owner: String, repo: String, name: String, value: String) async throws {
        variables["\(owner)/\(repo):\(name)"] = value
    }

    func getBranchSHA(owner: String, repo: String, branch: String) async throws -> String {
        "basesha123"
    }

    func createBranch(owner: String, repo: String, branchName: String, fromSHA: String) async throws {
        createdBranches.append(branchName)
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
            id: 99,
            number: 99,
            title: title,
            state: "open",
            htmlURL: URL(string: "https://github.com/\(owner)/\(repo)/pull/99")!,
            head: PullRequestRef(ref: head, sha: "headsha"),
            base: PullRequestRef(ref: base, sha: "basesha123")
        )
    }

    func createRegistrationToken(owner: String, repo: String) async throws -> RunnerTokenResponse {
        registrationTokenRequests += 1
        return RunnerTokenResponse(token: "REG_TOKEN_\(registrationTokenRequests)")
    }

    func createRemoveToken(owner: String, repo: String) async throws -> RunnerTokenResponse {
        removeTokenRequests += 1
        return RunnerTokenResponse(token: "REM_TOKEN_\(removeTokenRequests)")
    }

    func listSelfHostedRunners(owner: String, repo: String) async throws -> [SelfHostedRunner] {
        []
    }

    func deleteSelfHostedRunner(owner: String, repo: String, runnerID: Int) async throws {
        deletedRunnerIDs.append(runnerID)
    }

    func latestActionsRunnerRelease() async throws -> GitHubRelease {
        GitHubRelease(
            tagName: "v2.321.0",
            assets: [
                GitHubReleaseAsset(
                    name: "actions-runner-osx-arm64-2.321.0.tar.gz",
                    browserDownloadURL: URL(string: "https://example.com/arm64.tar.gz")!,
                    size: 1024
                ),
                GitHubReleaseAsset(
                    name: "actions-runner-osx-x64-2.321.0.tar.gz",
                    browserDownloadURL: URL(string: "https://example.com/x64.tar.gz")!,
                    size: 1024
                )
            ]
        )
    }
}
