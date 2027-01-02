import Foundation
@testable import GithubRunnerCore

/// 统一测试基础替身，集中实现 `GitHubAPIClient` 默认行为以消除各测试文件中的样板实现。
final class FakeGitHubAPIClient: GitHubAPIClient, @unchecked Sendable {
    var variables: [String: String] = [:]
    var createdBranches: [String] = []
    var updatedFiles: [(path: String, content: String, branch: String)] = []
    var registrationTokenRequests = 0
    var removeTokenRequests = 0
    var deletedRunnerIDs: [Int] = []
    var releaseOverride: GitHubRelease?
    var releaseAssetDigest: String?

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
        if let releaseOverride {
            return releaseOverride
        }
        return GitHubRelease(
            tagName: "v2.321.0",
            assets: [
                GitHubReleaseAsset(
                    name: "actions-runner-osx-arm64-2.321.0.tar.gz",
                    browserDownloadURL: URL(string: "https://example.com/arm64.tar.gz")!,
                    size: 1024,
                    digest: releaseAssetDigest
                ),
                GitHubReleaseAsset(
                    name: "actions-runner-osx-x64-2.321.0.tar.gz",
                    browserDownloadURL: URL(string: "https://example.com/x64.tar.gz")!,
                    size: 1024,
                    digest: releaseAssetDigest
                )
            ]
        )
    }
}

/// 转发协议，便于特化测试替身仅覆写目标方法而复用 `FakeGitHubAPIClient` 的默认实现。
internal protocol ForwardingGitHubAPIClient: GitHubAPIClient {
    var baseClient: FakeGitHubAPIClient { get }
}

extension ForwardingGitHubAPIClient {
    func validateToken() async throws -> GitHubUser { try await baseClient.validateToken() }
    func listRepositories(page: Int, perPage: Int) async throws -> [Repository] { try await baseClient.listRepositories(page: page, perPage: perPage) }
    func listWorkflowFiles(owner: String, repo: String) async throws -> [GitHubContentItem] { try await baseClient.listWorkflowFiles(owner: owner, repo: repo) }
    func getFileContent(owner: String, repo: String, path: String, ref: String?) async throws -> GitHubContentItem { try await baseClient.getFileContent(owner: owner, repo: repo, path: path, ref: ref) }
    func listOpenPullRequests(owner: String, repo: String) async throws -> [PullRequestSummary] { try await baseClient.listOpenPullRequests(owner: owner, repo: repo) }
    func getActionsVariable(owner: String, repo: String, name: String) async throws -> ActionsVariable? { try await baseClient.getActionsVariable(owner: owner, repo: repo, name: name) }
    func upsertActionsVariable(owner: String, repo: String, name: String, value: String) async throws { try await baseClient.upsertActionsVariable(owner: owner, repo: repo, name: name, value: value) }
    func getBranchSHA(owner: String, repo: String, branch: String) async throws -> String { try await baseClient.getBranchSHA(owner: owner, repo: repo, branch: branch) }
    func createBranch(owner: String, repo: String, branchName: String, fromSHA: String) async throws { try await baseClient.createBranch(owner: owner, repo: repo, branchName: branchName, fromSHA: fromSHA) }
    func updateFile(owner: String, repo: String, path: String, content: String, sha: String, branch: String, message: String) async throws { try await baseClient.updateFile(owner: owner, repo: repo, path: path, content: content, sha: sha, branch: branch, message: message) }
    func createPullRequest(owner: String, repo: String, title: String, body: String, head: String, base: String) async throws -> PullRequestSummary { try await baseClient.createPullRequest(owner: owner, repo: repo, title: title, body: body, head: head, base: base) }
    func createRegistrationToken(owner: String, repo: String) async throws -> RunnerTokenResponse { try await baseClient.createRegistrationToken(owner: owner, repo: repo) }
    func createRemoveToken(owner: String, repo: String) async throws -> RunnerTokenResponse { try await baseClient.createRemoveToken(owner: owner, repo: repo) }
    func listSelfHostedRunners(owner: String, repo: String) async throws -> [SelfHostedRunner] { try await baseClient.listSelfHostedRunners(owner: owner, repo: repo) }
    func deleteSelfHostedRunner(owner: String, repo: String, runnerID: Int) async throws { try await baseClient.deleteSelfHostedRunner(owner: owner, repo: repo, runnerID: runnerID) }
    func latestActionsRunnerRelease() async throws -> GitHubRelease { try await baseClient.latestActionsRunnerRelease() }
}
