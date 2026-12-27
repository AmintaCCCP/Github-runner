import XCTest
@testable import GithubRunnerCore

final class SeatbeltAndSandboxTests: XCTestCase {
    func testSeatbeltProfileRestrictsWritesToSandboxAndEscapesPaths() {
        let builder = SeatbeltProfileBuilder()
        let sandbox = URL(fileURLWithPath: "/Users/dev/Library/Application Support/GithubRunner/Sandboxes/run \"1\"")
        let runnerDir = URL(fileURLWithPath: "/Users/dev/Library/Application Support/GithubRunner/Binaries/v2")

        let profile = builder.buildProfile(
            for: SeatbeltProfileConfiguration(
                sandboxRoot: sandbox,
                runnerBinaryDirectory: runnerDir,
                allowNetwork: true,
                extraReadPaths: ["/opt/custom-sdk"],
                extraWritePaths: ["/tmp/custom-out"]
            )
        )

        XCTAssertTrue(profile.contains("(version 1)"))
        XCTAssertTrue(profile.contains("(deny file-write* (subpath \"/\"))"))
        XCTAssertTrue(profile.contains("(subpath \"/System\")"))
        XCTAssertTrue(profile.contains("(subpath \"/Applications\")"))
        XCTAssertTrue(profile.contains("(subpath \"/opt/custom-sdk\")"))
        XCTAssertTrue(profile.contains("(subpath \"/tmp/custom-out\")"))
        XCTAssertTrue(profile.contains("run \\\"1\\\""))
        XCTAssertTrue(profile.contains("(allow network*)"))
    }

    func testSeatbeltProfileCanDenyNetwork() {
        let builder = SeatbeltProfileBuilder()
        let profile = builder.buildProfile(
            for: SeatbeltProfileConfiguration(
                sandboxRoot: URL(fileURLWithPath: "/tmp/sb"),
                runnerBinaryDirectory: URL(fileURLWithPath: "/tmp/bin"),
                allowNetwork: false
            )
        )
        XCTAssertTrue(profile.contains("(deny network*)"))
    }

    func testSandboxEnvironmentBuilderCreatesIsolatedLayoutAndEnvVars() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerSandboxTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let builder = SandboxEnvironmentBuilder()
        let layout = try builder.createSandbox(under: tempBase, runID: "run-test-42")

        for dir in layout.allDirectories {
            var isDir: ObjCBool = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir))
            XCTAssertTrue(isDir.boolValue)
        }

        let env = builder.buildEnvironment(for: layout, baseEnvironment: ["PATH": "/usr/bin"])
        XCTAssertEqual(env["TMPDIR"], layout.tmpURL.path)
        XCTAssertEqual(env["SWIFTPM_CACHE_PATH"], layout.swiftPMCacheURL.path)
        XCTAssertEqual(env["CLANG_MODULE_CACHE_PATH"], layout.clangModuleCacheURL.path)
        XCTAssertEqual(env["DERIVED_DATA_PATH"], layout.derivedDataURL.path)
        XCTAssertEqual(env["ACTIONS_RUNNER_EPHEMERAL_SANDBOX"], layout.rootURL.path)
    }

    func testSHA256HasherMatchesKnownVector() {
        let digest = SHA256Hasher.hexDigest(of: Data("abc".utf8))
        XCTAssertEqual(digest, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testRunnerBinaryManagerRejectsChecksumMismatch() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerBinaryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let fakeAPI = ChecksumReleaseAPIClient(expectedDigest: "sha256:0000000000000000000000000000000000000000000000000000000000000000")
        let mockHTTP = MockHTTPClient(downloadData: Data("corrupted-tarball".utf8)) { _ in
            HTTPResponse(statusCode: 200)
        }
        let manager = RunnerBinaryManager(
            apiClient: fakeAPI,
            httpClient: mockHTTP,
            storagePaths: AppStoragePaths(baseURL: tempBase)
        )

        do {
            _ = try await manager.ensureRunnerBinary(architecture: .arm64)
            XCTFail("Expected checksum mismatch error")
        } catch let error as RunnerBinaryError {
            if case .checksumMismatch = error {
                // Expected
            } else {
                XCTFail("Unexpected RunnerBinaryError: \(error)")
            }
        }
    }

    func testRunnerBinaryManagerCleansResidualRuntimeStateFromCachedBinary() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerBinaryCleanTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()

        let fm = FileManager.default
        let cachedDir = paths.binariesURL.appendingPathComponent("actions-runner-2.321.0-arm64", isDirectory: true)
        let binDir = cachedDir.appendingPathComponent("bin", isDirectory: true)
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: cachedDir.appendingPathComponent("config.sh"))
        try Data("#!/bin/sh\n".utf8).write(to: cachedDir.appendingPathComponent("run.sh"))
        try Data("#!/bin/sh\n".utf8).write(to: cachedDir.appendingPathComponent("env.sh"))
        try Data("listener".utf8).write(to: binDir.appendingPathComponent("Runner.Listener"))

        // Pollute the cached binary directory with residual state from an older build
        let residualFiles = [
            ".runner",
            ".credentials",
            ".credentials_rsaparams",
            ".runner_migrated",
            ".credentials_migrated",
            "custom.rsaparams",
            ".env",
            ".path",
            ".service"
        ]
        for file in residualFiles {
            try Data("stale".utf8).write(to: cachedDir.appendingPathComponent(file))
        }
        let diagDir = cachedDir.appendingPathComponent("_diag", isDirectory: true)
        let workDir = cachedDir.appendingPathComponent("_work", isDirectory: true)
        try fm.createDirectory(at: diagDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        try Data("log".utf8).write(to: diagDir.appendingPathComponent("Runner.log"))
        try Data("checkout".utf8).write(to: workDir.appendingPathComponent("file.txt"))

        let fakeAPI = ChecksumReleaseAPIClient(expectedDigest: "sha256:0000000000000000000000000000000000000000000000000000000000000000")
        let mockHTTP = MockHTTPClient(downloadData: Data()) { _ in
            XCTFail("Should reuse cached binary without downloading")
            return HTTPResponse(statusCode: 500)
        }
        let manager = RunnerBinaryManager(
            apiClient: fakeAPI,
            httpClient: mockHTTP,
            storagePaths: paths
        )

        let binary = try await manager.ensureRunnerBinary(architecture: .arm64)
        XCTAssertEqual(binary.directoryURL, cachedDir)

        // All residual runtime state files & directories must be removed
        for file in residualFiles + ["_diag", "_work"] {
            XCTAssertFalse(
                fm.fileExists(atPath: cachedDir.appendingPathComponent(file).path),
                "Expected residual item '\(file)' to be cleaned from cached binary directory"
            )
        }

        // Distribution files must remain untouched
        XCTAssertTrue(fm.fileExists(atPath: cachedDir.appendingPathComponent("config.sh").path))
        XCTAssertTrue(fm.fileExists(atPath: cachedDir.appendingPathComponent("run.sh").path))
        XCTAssertTrue(fm.fileExists(atPath: cachedDir.appendingPathComponent("env.sh").path))
        XCTAssertTrue(fm.fileExists(atPath: binDir.appendingPathComponent("Runner.Listener").path))

        XCTAssertFalse(RunnerBinaryManager.isRuntimeStateItemName("env.sh"))
        XCTAssertFalse(RunnerBinaryManager.isRuntimeStateItemName("bin"))
        XCTAssertFalse(RunnerBinaryManager.isRuntimeStateItemName("externals"))
        XCTAssertTrue(RunnerBinaryManager.isRuntimeStateItemName(".runner"))
        XCTAssertTrue(RunnerBinaryManager.isRuntimeStateItemName(".credentials_rsaparams"))
        XCTAssertTrue(RunnerBinaryManager.isRuntimeStateItemName("_diag"))
        XCTAssertTrue(RunnerBinaryManager.isRuntimeStateItemName("_work"))
    }
}

private final class ChecksumReleaseAPIClient: GitHubAPIClient, @unchecked Sendable {
    let expectedDigest: String
    init(expectedDigest: String) { self.expectedDigest = expectedDigest }

    func validateToken() async throws -> GitHubUser { GitHubUser(id: 1, login: "u") }
    func listRepositories(page: Int, perPage: Int) async throws -> [Repository] { [] }
    func listWorkflowFiles(owner: String, repo: String) async throws -> [GitHubContentItem] { [] }
    func getFileContent(owner: String, repo: String, path: String, ref: String?) async throws -> GitHubContentItem {
        GitHubContentItem(name: "", path: "", sha: "", type: "file")
    }
    func listOpenPullRequests(owner: String, repo: String) async throws -> [PullRequestSummary] { [] }
    func getActionsVariable(owner: String, repo: String, name: String) async throws -> ActionsVariable? { nil }
    func upsertActionsVariable(owner: String, repo: String, name: String, value: String) async throws {}
    func getBranchSHA(owner: String, repo: String, branch: String) async throws -> String { "" }
    func createBranch(owner: String, repo: String, branchName: String, fromSHA: String) async throws {}
    func updateFile(owner: String, repo: String, path: String, content: String, sha: String, branch: String, message: String) async throws {}
    func createPullRequest(owner: String, repo: String, title: String, body: String, head: String, base: String) async throws -> PullRequestSummary {
        fatalError()
    }
    func createRegistrationToken(owner: String, repo: String) async throws -> RunnerTokenResponse { RunnerTokenResponse(token: "") }
    func createRemoveToken(owner: String, repo: String) async throws -> RunnerTokenResponse { RunnerTokenResponse(token: "") }
    func listSelfHostedRunners(owner: String, repo: String) async throws -> [SelfHostedRunner] { [] }
    func deleteSelfHostedRunner(owner: String, repo: String, runnerID: Int) async throws {}
    func latestActionsRunnerRelease() async throws -> GitHubRelease {
        GitHubRelease(
            tagName: "v2.321.0",
            assets: [
                GitHubReleaseAsset(
                    name: "actions-runner-osx-arm64-2.321.0.tar.gz",
                    browserDownloadURL: URL(string: "https://example.com/arm64.tar.gz")!,
                    size: 17,
                    digest: expectedDigest
                )
            ]
        )
    }
}
