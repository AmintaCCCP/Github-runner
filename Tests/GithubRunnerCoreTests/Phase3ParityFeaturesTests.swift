import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import GithubRunnerCore

final class Phase3ParityFeaturesTests: XCTestCase {
    // MARK: - Item 19: 安全 URL 校验、单会话精准终止与历史日志回放

    func testGitHubURLSafetyAllowsOnlyHTTPSGitHubDomains() {
        let validURLs = [
            "https://github.com/acme/demo/actions",
            "https://github.com/login/device",
            "https://api.github.com/repos/acme/demo",
            "https://docs.github.com/en/actions"
        ]
        for raw in validURLs {
            let url = URL(string: raw)
            XCTAssertNotNil(url)
            XCTAssertTrue(GitHubURLSafety.isSafeGitHubURL(url!), "应允许安全 GitHub URL: \(raw)")
        }

        let invalidURLs = [
            "http://github.com/acme/demo/actions",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "https://evilgithub.com/acme/demo",
            "https://github.com.evil.com/acme/demo",
            "https://user@github.com/acme/demo",
            "https://example.com/acme/demo"
        ]
        for raw in invalidURLs {
            if let url = URL(string: raw) {
                XCTAssertFalse(GitHubURLSafety.isSafeGitHubURL(url), "应拦截非安全 URL: \(raw)")
            }
        }
    }

    func testStopSessionStopsOnlyTargetAndPreservesGlobalSwitchAndPersistedLogs() async throws {
        let tempRoot = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = AppStoragePaths(baseURL: tempRoot)
        try paths.ensureDirectoriesExist()
        let storage = StorageManager(paths: paths)
        let binaryDir = paths.binariesURL.appendingPathComponent("v2.321.0", isDirectory: true)
        try FileManager.default.createDirectory(at: binaryDir, withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: binaryDir.appendingPathComponent("config.sh"))
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: binaryDir.appendingPathComponent("run.sh"))

        let apiClient = FakeGitHubAPIClient()
        let binaryManager = Phase3StubBinaryManager(
            binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: binaryDir)
        )

        let processRunner = ClosureProcessRunner(
            runHandler: { _, _, _, _ in
                ProcessExecutionResult(exitCode: 0, stdout: "ok", stderr: "")
            },
            spawnHandler: { _, _, _, _, onOutput in
                let handle = ControllableProcessHandle()
                onOutput("Running job: Build macOS App")
                return handle
            }
        )

        var settings = AppSettings()
        settings.useSandboxExec = false
        settings.autoCleanupAfterJob = false
        settings.maxConcurrentRunners = 4
        settings.minFreeDiskSpaceGB = 0.0001

        let coordinator = RunnerCoordinator(
            apiClient: apiClient,
            binaryManager: binaryManager,
            processRunner: processRunner,
            storageManager: storage,
            settings: settings,
            architecture: .arm64,
            sandboxExecPath: "/nonexistent/sandbox-exec"
        )

        let repoA = TestFixtures.makeRepository(id: 101, owner: "acme", name: "alpha")
        let repoB = TestFixtures.makeRepository(id: 102, owner: "acme", name: "beta")
        try await coordinator.enableGlobalSwitch(managedRepositories: [repoA, repoB])

        let deadline = Date().addingTimeInterval(3)
        var snapshot = await coordinator.snapshot()
        while snapshot.activeSessions.count < 2 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(30))
            snapshot = await coordinator.snapshot()
        }
        XCTAssertEqual(snapshot.activeSessions.count, 2)
        XCTAssertTrue(snapshot.isGlobalSwitchEnabled)

        guard let targetSession = snapshot.activeSessions.first(where: { $0.repositoryFullName == "acme/alpha" }) else {
            return XCTFail("未找到 acme/alpha 活跃会话")
        }
        XCTAssertEqual(targetSession.actionsURL?.absoluteString, "https://github.com/acme/alpha/actions")

        await coordinator.stopSession(runID: targetSession.id, forceKill: true)

        let stopDeadline = Date().addingTimeInterval(3)
        var afterStop = await coordinator.snapshot()
        while (afterStop.activeSessions.contains(where: { $0.id == targetSession.id })
               || !afterStop.completedJobs.contains(where: { $0.id == targetSession.id }))
                && Date() < stopDeadline {
            try await Task.sleep(for: .milliseconds(30))
            afterStop = await coordinator.snapshot()
        }
        XCTAssertTrue(afterStop.isGlobalSwitchEnabled, "精准停止单会话不应关闭全局总开关")
        XCTAssertFalse(afterStop.activeSessions.contains(where: { $0.id == targetSession.id }))
        XCTAssertTrue(afterStop.activeSessions.contains(where: { $0.repositoryFullName == "acme/beta" }))

        let archived = afterStop.completedJobs.first(where: { $0.id == targetSession.id })
        XCTAssertEqual(archived?.status, .cancelled)

        // 验证单会话磁盘日志回放
        let hasDiskLog = await coordinator.hasPersistedLogFile(forRunID: targetSession.id)
        XCTAssertTrue(hasDiskLog)
        let exported = try await coordinator.exportLogs(forRunID: targetSession.id)
        XCTAssertTrue(exported.contains("Build macOS App") || !exported.isEmpty)

        await coordinator.disableGlobalSwitch()
    }

    // MARK: - Item 20: 单仓库启用/停用开关与协调器增量对账

    func testAppSettingsPerRepositoryEnableAndDisableSemantics() {
        var settings = AppSettings()
        XCTAssertNil(settings.enabledRepoIDs)
        XCTAssertTrue(settings.isRepositoryEnabled(1))
        XCTAssertTrue(settings.isRepositoryEnabled(2))

        // 从默认全启用（nil）禁用仓库 2 时，自动物化其余启用 ID
        settings = settings.updatingRepositoryEnabled(2, enabled: false, allManagedRepoIDs: [1, 2, 3])
        XCTAssertEqual(settings.enabledRepoIDs, [1, 3])
        XCTAssertTrue(settings.isRepositoryEnabled(1))
        XCTAssertFalse(settings.isRepositoryEnabled(2))
        XCTAssertTrue(settings.isRepositoryEnabled(3))

        // 重新启用仓库 2 后，全部受管仓库恢复启用
        settings = settings.updatingRepositoryEnabled(2, enabled: true, allManagedRepoIDs: [1, 2, 3])
        XCTAssertTrue(settings.isRepositoryEnabled(2))
        XCTAssertEqual(settings.enabledRepoIDs, [1, 2, 3])
    }

    func testReconcileEnabledRepositoriesDisablesAndReenablesSingleRepoWithoutStoppingOthers() async throws {
        let tempRoot = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = AppStoragePaths(baseURL: tempRoot)
        try paths.ensureDirectoriesExist()
        let storage = StorageManager(paths: paths)
        let binaryDir = paths.binariesURL.appendingPathComponent("v2.321.0", isDirectory: true)
        try FileManager.default.createDirectory(at: binaryDir, withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: binaryDir.appendingPathComponent("config.sh"))
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: binaryDir.appendingPathComponent("run.sh"))

        let apiClient = FakeGitHubAPIClient()
        let binaryManager = Phase3StubBinaryManager(
            binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: binaryDir)
        )
        let processRunner = ClosureProcessRunner(
            runHandler: { _, _, _, _ in ProcessExecutionResult(exitCode: 0, stdout: "", stderr: "") },
            spawnHandler: { _, _, _, _, _ in ControllableProcessHandle() }
        )

        var settings = AppSettings()
        settings.useSandboxExec = false
        settings.autoCleanupAfterJob = false
        settings.maxConcurrentRunners = 4
        settings.minFreeDiskSpaceGB = 0.0001

        let coordinator = RunnerCoordinator(
            apiClient: apiClient,
            binaryManager: binaryManager,
            processRunner: processRunner,
            storageManager: storage,
            settings: settings,
            architecture: .arm64,
            sandboxExecPath: "/nonexistent/sandbox-exec"
        )

        let repoA = TestFixtures.makeRepository(id: 201, owner: "acme", name: "repo-a")
        let repoB = TestFixtures.makeRepository(id: 202, owner: "acme", name: "repo-b")
        try await coordinator.enableGlobalSwitch(managedRepositories: [repoA, repoB])

        let startDeadline = Date().addingTimeInterval(3)
        while (await coordinator.snapshot()).activeSessions.count < 2 && Date() < startDeadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(apiClient.variables["acme/repo-a:LOCAL_RUNNER_ENABLED"], "true")
        XCTAssertEqual(apiClient.variables["acme/repo-b:LOCAL_RUNNER_ENABLED"], "true")

        // 仅禁用 repo-b
        let disabledBSettings = settings.updatingRepositoryEnabled(repoB.id, enabled: false, allManagedRepoIDs: [repoA.id, repoB.id])
        await coordinator.updateSettings(disabledBSettings)

        let disableDeadline = Date().addingTimeInterval(3)
        var snapAfterDisable = await coordinator.snapshot()
        while (apiClient.variables["acme/repo-b:LOCAL_RUNNER_ENABLED"] != "false"
               || snapAfterDisable.activeSessions.contains(where: { $0.repositoryFullName == "acme/repo-b" }))
                && Date() < disableDeadline {
            try await Task.sleep(for: .milliseconds(30))
            snapAfterDisable = await coordinator.snapshot()
        }
        XCTAssertEqual(apiClient.variables["acme/repo-a:LOCAL_RUNNER_ENABLED"], "true")
        XCTAssertEqual(apiClient.variables["acme/repo-b:LOCAL_RUNNER_ENABLED"], "false")
        XCTAssertTrue(snapAfterDisable.activeSessions.contains(where: { $0.repositoryFullName == "acme/repo-a" }))
        XCTAssertFalse(snapAfterDisable.activeSessions.contains(where: { $0.repositoryFullName == "acme/repo-b" }))

        let manifestDeadline = Date().addingTimeInterval(3)
        var manifestAfterDisable = storage.loadRunManifest()
        while manifestAfterDisable?.enabledRepositories != ["acme/repo-a"] && Date() < manifestDeadline {
            try await Task.sleep(for: .milliseconds(30))
            manifestAfterDisable = storage.loadRunManifest()
        }
        XCTAssertEqual(manifestAfterDisable?.enabledRepositories, ["acme/repo-a"])

        // 重新启用 repo-b
        let reenabledSettings = disabledBSettings.updatingRepositoryEnabled(repoB.id, enabled: true, allManagedRepoIDs: [repoA.id, repoB.id])
        await coordinator.updateSettings(reenabledSettings)

        let resumeDeadline = Date().addingTimeInterval(3)
        var finalSnap = await coordinator.snapshot()
        while (apiClient.variables["acme/repo-b:LOCAL_RUNNER_ENABLED"] != "true"
               || finalSnap.activeSessions.count < 2)
                && Date() < resumeDeadline {
            try await Task.sleep(for: .milliseconds(30))
            finalSnap = await coordinator.snapshot()
        }
        XCTAssertEqual(apiClient.variables["acme/repo-b:LOCAL_RUNNER_ENABLED"], "true")
        XCTAssertEqual(finalSnap.activeSessions.count, 2)

        await coordinator.disableGlobalSwitch()
    }

    // MARK: - Item 21: OAuth Device Flow、令牌分类/只读探测与 6 项环境预检

    func testDeviceFlowAuthServicePollsThroughPendingAndSlowDownToSuccess() async throws {
        let stepCounter = LockedBox(0)
        let stubHTTP = StubHTTPClient { request in
            let url = request.url!.absoluteString
            if url.contains("/login/device/code") {
                let body = """
                {
                  "device_code": "dev-code-123",
                  "user_code": "ABCD-1234",
                  "verification_uri": "https://github.com/login/device",
                  "expires_in": 600,
                  "interval": 1
                }
                """
                return HTTPResponse(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
            }

            let attempt = stepCounter.withLock { count -> Int in
                count += 1
                return count
            }
            let expectedDeviceToken = TestFixtures.fakeToken(prefix: "gho", suffix: "device_token_xyz")
            let payload: String
            switch attempt {
            case 1:
                payload = #"{"error":"authorization_pending"}"#
            case 2:
                payload = #"{"error":"slow_down","interval":1}"#
            default:
                payload = #"{"access_token":"\#(expectedDeviceToken)","token_type":"bearer","scope":"repo,workflow"}"#
            }
            return HTTPResponse(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(payload.utf8))
        }

        let service = GitHubDeviceFlowAuthService(
            httpClient: stubHTTP,
            sleepSeconds: { _ in }
        )

        XCTAssertEqual(
            GitHubDeviceFlowAuthService.resolveClientID(
                bundleInfo: ["GitHubOAuthClientID": "Iv1.plist"],
                environment: ["GITHUB_RUNNER_OAUTH_CLIENT_ID": "Iv1.env123"]
            ),
            "Iv1.plist"
        )
        XCTAssertEqual(
            GitHubDeviceFlowAuthService.resolveClientID(
                bundleInfo: ["GitHubOAuthClientID": "   "],
                environment: ["GITHUB_RUNNER_OAUTH_CLIENT_ID": "Iv1.env123"]
            ),
            "Iv1.env123"
        )
        XCTAssertNil(
            GitHubDeviceFlowAuthService.resolveClientID(
                bundleInfo: ["GitHubOAuthClientID": "   "],
                environment: [:]
            )
        )

        let code = try await service.requestDeviceCode(clientID: "Iv1.test")
        XCTAssertEqual(code.userCode, "ABCD-1234")

        let token = try await service.pollForAccessToken(
            clientID: "Iv1.test",
            deviceCode: code.deviceCode,
            interval: code.interval,
            expiresIn: code.expiresIn
        )
        XCTAssertEqual(token.accessToken, TestFixtures.fakeToken(prefix: "gho", suffix: "device_token_xyz"))
        XCTAssertEqual(stepCounter.withLock { $0 }, 3)
    }

    func testDeviceFlowAuthServiceHandlesAccessDenied() async {
        let stubHTTP = StubHTTPClient { _ in
            let body = #"{"error":"access_denied"}"#
            return HTTPResponse(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
        }
        let service = GitHubDeviceFlowAuthService(httpClient: stubHTTP, sleepSeconds: { _ in })
        let deviceCode = GitHubDeviceCodeResponse(
            deviceCode: "dev-1",
            userCode: "WXYZ-9999",
            verificationURI: URL(string: "https://github.com/login/device")!,
            expiresIn: 600,
            interval: 1
        )

        do {
            _ = try await service.pollForAccessToken(
                clientID: "Iv1.test",
                deviceCode: deviceCode.deviceCode,
                interval: deviceCode.interval,
                expiresIn: deviceCode.expiresIn
            )
            XCTFail("应抛出 accessDenied 错误")
        } catch let error as GitHubDeviceFlowError {
            XCTAssertEqual(error, .accessDenied)
        } catch {
            XCTFail("意外错误: \(error)")
        }
    }

    func testClassifyTokenKindAndProbeFineGrainedPermissions() async throws {
        XCTAssertEqual(
            DefaultGitHubAPIClient.classifyTokenKind(
                token: TestFixtures.fakeToken(prefix: "gho", suffix: "abc123"),
                hasOAuthScopesHeader: true
            ),
            .oauth
        )
        XCTAssertEqual(
            DefaultGitHubAPIClient.classifyTokenKind(
                token: TestFixtures.fakeToken(prefix: "ghp", suffix: "classic123"),
                hasOAuthScopesHeader: true
            ),
            .classicPAT
        )
        XCTAssertEqual(
            DefaultGitHubAPIClient.classifyTokenKind(
                token: TestFixtures.fakeToken(prefix: "github_pat", suffix: "11ABC"),
                hasOAuthScopesHeader: false
            ),
            .fineGrainedPAT
        )

        let stubHTTP = StubHTTPClient { request in
            let path = request.url!.path
            if path.hasSuffix("/actions/runners") {
                return HTTPResponse(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(#"{"runners":[]}"#.utf8))
            }
            if path.contains("/actions/variables") {
                return HTTPResponse(
                    statusCode: 403,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{"message":"Resource not accessible by personal access token"}"#.utf8)
                )
            }
            return HTTPResponse(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data("[]".utf8))
        }
        let client = DefaultGitHubAPIClient(
            token: TestFixtures.fakeToken(prefix: "github_pat", suffix: "test"),
            httpClient: stubHTTP
        )
        let probe = await client.probeFineGrainedTokenPermissions(owner: "acme", repo: "demo")
        XCTAssertEqual(probe.repositoryFullName, "acme/demo")
        XCTAssertTrue(probe.canListSelfHostedRunners)
        XCTAssertFalse(probe.canReadActionsVariables)
        XCTAssertTrue(probe.hasPermissionGaps)
        XCTAssertFalse(probe.missingPermissions.isEmpty)
    }

    func testHostEnvironmentPreflightEngineReturnsAllSixChecks() async throws {
        let tempRoot = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let paths = AppStoragePaths(baseURL: tempRoot)
        try paths.ensureDirectoriesExist()
        let storage = StorageManager(paths: paths)

        let stubRunner = ClosureProcessRunner { executablePath, _, _, _ in
            if executablePath.contains("xcode-select") {
                return ProcessExecutionResult(exitCode: 0, stdout: "/Library/Developer/CommandLineTools\n", stderr: "")
            }
            if executablePath.contains("git") {
                return ProcessExecutionResult(exitCode: 0, stdout: "git version 2.45.0\n", stderr: "")
            }
            return ProcessExecutionResult(exitCode: 0, stdout: "", stderr: "")
        }

        let engine = HostEnvironmentPreflightEngine(processRunner: stubRunner)
        let checks = await engine.runAllChecks(
            apiClient: FakeGitHubAPIClient(),
            representativeRepository: TestFixtures.makeRepository(id: 1, owner: "acme", name: "demo"),
            storageManager: storage,
            minFreeDiskSpaceGB: 0.0001,
            architecture: .arm64,
            finderAutomationProvider: { .denied }
        )

        XCTAssertEqual(checks.count, 6)
        XCTAssertEqual(checks.map(\.id), PreflightCheckID.allCases)
        XCTAssertEqual(checks.first(where: { $0.id == .xcodeCLT })?.status, .passed)
        XCTAssertEqual(checks.first(where: { $0.id == .git })?.status, .passed)
        XCTAssertEqual(checks.first(where: { $0.id == .githubAPIAndToken })?.status, .passed)
        XCTAssertEqual(checks.first(where: { $0.id == .runnerBinaryCache })?.status, .warning)
        XCTAssertEqual(checks.first(where: { $0.id == .diskSpace })?.status, .passed)
        XCTAssertEqual(checks.first(where: { $0.id == .finderAutomation })?.status, .warning)
        XCTAssertEqual(checks.first(where: { $0.id == .finderAutomation })?.actionKind, .openAutomationSettings)
    }

    // MARK: - Item 22: WorkflowPatcher 回滚/标签同步与单分支多文件批量 PR

    func testWorkflowPatcherUnpatchCoversAllFiveFormsAndIsIdempotent() {
        let patcher = WorkflowPatcher()
        let originalYAML = """
        name: Full Matrix CI
        on: [push]
        jobs:
          prep:
            runs-on: ubuntu-latest
            outputs:
              macos_runner: macos-15
            steps:
              - run: echo ok
          static_job:
            runs-on: macos-15
            steps:
              - run: swift test
          inline_arr_job:
            needs: prep
            runs-on: [macos-14, arm64]
            steps:
              - run: swift test
          block_seq_job:
            needs: [prep, static_job]
            runs-on:
              - macos-15
              - large
            steps:
              - run: swift test
          matrix_job:
            strategy:
              matrix:
                os: [macos-14, macos-15]
            runs-on: ${{ matrix.os }}
            steps:
              - run: swift test
          needs_out_job:
            needs: prep
            runs-on: ${{ needs.prep.outputs.macos_runner }}
            steps:
              - run: swift test
        """

        let patched = patcher.patch(
            yaml: originalYAML,
            workflowPath: ".github/workflows/ci.yml",
            runnerLabel: "local-mac-runner"
        )
        XCTAssertTrue(patched.changed)
        XCTAssertEqual(patched.patchedJobNames.count, 5)
        XCTAssertTrue(patched.patchedContent.contains("resolve-macos-runner:"))

        let unpatched = patcher.unpatch(
            yaml: patched.patchedContent,
            workflowPath: ".github/workflows/ci.yml"
        )
        XCTAssertTrue(unpatched.changed)
        XCTAssertTrue(unpatched.skippedJobs.isEmpty)
        XCTAssertFalse(unpatched.patchedContent.contains("resolve-macos-runner"))
        XCTAssertTrue(unpatched.patchedContent.contains("runs-on: macos-15"))
        XCTAssertTrue(unpatched.patchedContent.contains("runs-on: [macos-14, arm64]"))
        XCTAssertTrue(unpatched.patchedContent.contains("runs-on: ${{ matrix.os }}"))
        XCTAssertTrue(unpatched.patchedContent.contains("runs-on: ${{ needs.prep.outputs.macos_runner }}"))
        // 保留其他非 resolve-macos-runner 的 needs 依赖
        XCTAssertTrue(unpatched.patchedContent.contains("needs: prep"))
        XCTAssertTrue(unpatched.patchedContent.contains("needs: [prep, static_job]"))

        // 严格幂等性：二次 unpatch 必须无变更
        let secondUnpatch = patcher.unpatch(
            yaml: unpatched.patchedContent,
            workflowPath: ".github/workflows/ci.yml"
        )
        XCTAssertFalse(secondUnpatch.changed)
        XCTAssertEqual(secondUnpatch.patchedContent, unpatched.patchedContent)
    }

    func testWorkflowPatcherUnpatchConservativelySkipsManuallyEditedJob() {
        let patcher = WorkflowPatcher()
        let manuallyEditedYAML = """
        name: Custom CI
        on: [push]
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
            runs-on: ${{ needs.resolve-macos-runner.outputs.use_local == 'true' && 'custom-runner' || 'custom-fallback' }}
            steps:
              - run: swift test
        """

        let result = patcher.unpatch(
            yaml: manuallyEditedYAML,
            workflowPath: ".github/workflows/custom.yml"
        )
        XCTAssertFalse(result.changed)
        XCTAssertEqual(result.skippedJobs.count, 1)
        XCTAssertNotNil(result.skippedJobs["build"])
        XCTAssertTrue(result.patchedContent.contains("resolve-macos-runner:"), "仍被引用时不得误删 resolve-macos-runner")
    }

    func testWorkflowPatcherUpdateRunnerLabelUpdatesOnlyLabel() {
        let patcher = WorkflowPatcher()
        let baseYAML = """
        name: Mac CI
        on: [push]
        jobs:
          build:
            runs-on: macos-15
            steps:
              - run: swift test
        """
        let patched = patcher.patch(
            yaml: baseYAML,
            workflowPath: ".github/workflows/ci.yml",
            runnerLabel: "old-mac-label"
        )

        let synced = patcher.updateRunnerLabel(
            yaml: patched.patchedContent,
            workflowPath: ".github/workflows/ci.yml",
            newRunnerLabel: "m4-max-studio"
        )
        XCTAssertTrue(synced.changed)
        XCTAssertTrue(synced.patchedContent.contains("RUNNER_LABEL: m4-max-studio"))
        XCTAssertTrue(synced.patchedContent.contains(#"fromJSON('["self-hosted", "macOS", "m4-max-studio"]')"#))
        XCTAssertFalse(synced.patchedContent.contains("old-mac-label"))

        // 幂等性校验
        let secondSync = patcher.updateRunnerLabel(
            yaml: synced.patchedContent,
            workflowPath: ".github/workflows/ci.yml",
            newRunnerLabel: "m4-max-studio"
        )
        XCTAssertFalse(secondSync.changed)
    }

    func testWorkflowTakeoverServiceBatchPRRollbackLabelSyncAndBranchCleanup() async throws {
        let repo = TestFixtures.makeRepository(id: 301, owner: "acme", name: "suite")
        let yaml1 = """
        name: CI One
        on: [push]
        jobs:
          build:
            runs-on: macos-15
            steps:
              - run: swift test
        """
        let yaml2 = """
        name: CI Two
        on: [push]
        jobs:
          test:
            runs-on: macos-14
            steps:
              - run: swift test
        """
        let wf1 = DiscoveredWorkflow(
            repositoryFullName: repo.fullName,
            name: "ci-one.yml",
            path: ".github/workflows/ci-one.yml",
            sha: "sha1",
            content: yaml1,
            macOSJobs: [MacOSJobMatch(jobName: "build", originalRunsOn: "macos-15")],
            status: .unmanaged
        )
        let wf2 = DiscoveredWorkflow(
            repositoryFullName: repo.fullName,
            name: "ci-two.yml",
            path: ".github/workflows/ci-two.yml",
            sha: "sha2",
            content: yaml2,
            macOSJobs: [MacOSJobMatch(jobName: "test", originalRunsOn: "macos-14")],
            status: .unmanaged
        )

        // 1. 单分支多文件批量接管 PR
        let client = BatchTakeoverMockAPIClient()
        let service = WorkflowTakeoverService(apiClient: client)
        let batchPR = try await service.createBatchTakeoverPullRequest(
            repository: repo,
            workflows: [wf1, wf2],
            runnerLabel: "studio-runner"
        )
        XCTAssertEqual(WorkflowTakeoverService.classifyPullRequestBranch(batchPR.head.ref), .takeover)
        XCTAssertEqual(client.createdBranches.count, 1, "多文件批量接管应只创建一个分支")
        XCTAssertEqual(client.updatedFiles.count, 2, "应在同一个分支内更新两个文件")
        XCTAssertEqual(Set(client.updatedFiles.map(\.branch)).count, 1)

        // 2. 回滚 PR 与标签同步 PR
        let managedWF1 = DiscoveredWorkflow(
            repositoryFullName: repo.fullName,
            name: "ci-one.yml",
            path: ".github/workflows/ci-one.yml",
            sha: "sha1-managed",
            content: client.updatedFiles[0].content,
            macOSJobs: [MacOSJobMatch(jobName: "build", originalRunsOn: "macos-15")],
            status: .managed
        )
        let rollbackPR = try await service.createRollbackPullRequest(repository: repo, workflows: [managedWF1])
        XCTAssertEqual(WorkflowTakeoverService.classifyPullRequestBranch(rollbackPR.head.ref), .rollback)

        let labelSyncPR = try await service.createLabelSyncPullRequest(
            repository: repo,
            workflows: [managedWF1],
            newRunnerLabel: "m4-ultra"
        )
        XCTAssertEqual(WorkflowTakeoverService.classifyPullRequestBranch(labelSyncPR.head.ref), .labelSync)

        // 3. 中途 updateFile 失败时自动清理残留分支
        let failingClient = BatchTakeoverMockAPIClient()
        failingClient.failOnUpdateIndex = 2
        let failingService = WorkflowTakeoverService(apiClient: failingClient)
        do {
            _ = try await failingService.createBatchTakeoverPullRequest(
                repository: repo,
                workflows: [wf1, wf2],
                runnerLabel: "studio-runner"
            )
            XCTFail("第 2 个文件写入失败时应抛出错误")
        } catch {
            XCTAssertEqual(failingClient.createdBranches.count, 1)
            XCTAssertEqual(failingClient.deletedBranches, failingClient.createdBranches, "失败时必须清理新建的残留分支")
        }

        // 4. inspectRepository(includeManagedPullRequests: true) 识别待合并的回滚与标签同步 PR
        let inspectClient = BatchTakeoverMockAPIClient()
        let managedContent = client.updatedFiles[0].content
        inspectClient.workflowFiles = [
            GitHubContentItem(name: "ci-one.yml", path: ".github/workflows/ci-one.yml", sha: "sha-m1", type: "file")
        ]
        inspectClient.fileContents[".github/workflows/ci-one.yml"] = GitHubContentItem(
            name: "ci-one.yml",
            path: ".github/workflows/ci-one.yml",
            sha: "sha-m1",
            type: "file",
            content: Data(managedContent.utf8).base64EncodedString(),
            encoding: "base64"
        )
        inspectClient.openPRs = [
            PullRequestSummary(
                id: 10,
                number: 10,
                title: "Rollback",
                state: "open",
                htmlURL: URL(string: "https://github.com/acme/suite/pull/10")!,
                head: PullRequestRef(ref: "local-runner/rollback-all", sha: "s1"),
                base: PullRequestRef(ref: "main", sha: "b1")
            ),
            PullRequestSummary(
                id: 11,
                number: 11,
                title: "Sync label",
                state: "open",
                htmlURL: URL(string: "https://github.com/acme/suite/pull/11")!,
                head: PullRequestRef(ref: "local-runner/sync-label", sha: "s2"),
                base: PullRequestRef(ref: "main", sha: "b1")
            )
        ]
        let inspectService = WorkflowTakeoverService(apiClient: inspectClient)
        let state = try await inspectService.inspectRepository(repo, includeManagedPullRequests: true)
        XCTAssertEqual(state.pendingRollbackPR?.number, 10)
        XCTAssertEqual(state.pendingLabelSyncPR?.number, 11)
    }

    // MARK: - 辅助工具

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerPhase3Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeHTTPResponse(url: URL, statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
    }
}

// MARK: - 测试替身

private actor Phase3StubBinaryManager: RunnerBinaryManaging {
    private let binary: InstalledRunnerBinary

    init(binary: InstalledRunnerBinary) {
        self.binary = binary
    }

    func ensureRunnerBinary(
        architecture: HostArchitecture,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> InstalledRunnerBinary {
        binary
    }
}

private final class ControllableProcessHandle: RunningProcessHandle, @unchecked Sendable {
    let processIdentifier: Int32? = Int32.random(in: 20000...50000)
    private let state = LockedBox<(terminated: Bool, continuation: CheckedContinuation<Int32, Never>?)>((false, nil))

    func terminate() {
        let continuation = state.withLock { box -> CheckedContinuation<Int32, Never>? in
            box.terminated = true
            let cont = box.continuation
            box.continuation = nil
            return cont
        }
        continuation?.resume(returning: 15)
    }

    func terminateGracefully(gracePeriodNanoseconds: UInt64) async -> Int32 {
        terminate()
        return 15
    }

    func waitUntilExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            let alreadyTerminated = state.withLock { box -> Bool in
                if box.terminated {
                    return true
                }
                box.continuation = continuation
                return false
            }
            if alreadyTerminated {
                continuation.resume(returning: 15)
            }
        }
    }
}

private struct StubHTTPClient: HTTPClient {
    let handler: @Sendable (URLRequest) async throws -> HTTPResponse

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        try await handler(request)
    }

    func download(from url: URL, headers: [String: String]) async throws -> Data {
        Data()
    }
}

private final class BatchTakeoverMockAPIClient: ForwardingGitHubAPIClient, @unchecked Sendable {
    let baseClient = FakeGitHubAPIClient()
    var deletedBranches: [String] = []
    var failOnUpdateIndex: Int?
    var workflowFiles: [GitHubContentItem] = []
    var fileContents: [String: GitHubContentItem] = [:]
    var openPRs: [PullRequestSummary] = []

    var createdBranches: [String] { baseClient.createdBranches }
    var updatedFiles: [(path: String, content: String, branch: String)] { baseClient.updatedFiles }

    func listWorkflowFiles(owner: String, repo: String) async throws -> [GitHubContentItem] {
        workflowFiles
    }

    func getFileContent(owner: String, repo: String, path: String, ref: String?) async throws -> GitHubContentItem {
        if let item = fileContents[path] {
            return item
        }
        return try await baseClient.getFileContent(owner: owner, repo: repo, path: path, ref: ref)
    }

    func listOpenPullRequests(owner: String, repo: String) async throws -> [PullRequestSummary] {
        openPRs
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
        let nextIndex = baseClient.updatedFiles.count + 1
        if let failOnUpdateIndex, nextIndex == failOnUpdateIndex {
            throw GitHubAPIError.httpError(statusCode: 409, message: "Conflict")
        }
        try await baseClient.updateFile(
            owner: owner,
            repo: repo,
            path: path,
            content: content,
            sha: sha,
            branch: branch,
            message: message
        )
    }

    func deleteBranch(owner: String, repo: String, branchName: String) async throws {
        deletedBranches.append(branchName)
    }
}
