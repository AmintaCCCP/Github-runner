import XCTest
@testable import GithubRunnerCore

final class RunnerCoordinatorTests: XCTestCase {
    func testGlobalSwitchEnableAndDisableLifecycle() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerCoordTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()

        let fakeBinaryDir = paths.binariesURL.appendingPathComponent("fake-runner", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBinaryDir, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: fakeBinaryDir.appendingPathComponent("config.sh"))
        try Data("#!/bin/sh\n".utf8).write(to: fakeBinaryDir.appendingPathComponent("run.sh"))

        let api = FakeGitHubAPIClient()
        let binaryManager = StubBinaryManager(
            binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)
        )
        let processRunner = MockLifecycleProcessRunner()
        let storageManager = StorageManager(paths: paths)

        let repo = Repository(
            id: 7,
            name: "my-mac-app",
            fullName: "acme/my-mac-app",
            owner: RepositoryOwner(login: "acme"),
            isPrivate: false,
            defaultBranch: "main",
            htmlURL: URL(string: "https://github.com/acme/my-mac-app")!
        )

        let coordinator = RunnerCoordinator(
            apiClient: api,
            binaryManager: binaryManager,
            processRunner: processRunner,
            storageManager: storageManager,
            settings: AppSettings(useSandboxExec: true, autoCleanupAfterJob: true),
            architecture: .arm64,
            sandboxExecPath: "/nonexistent/sandbox-exec",
            maxCyclesPerRepo: 1
        )

        try await coordinator.enableGlobalSwitch(managedRepositories: [repo])

        // Verify LOCAL_RUNNER_ENABLED was set to true
        XCTAssertEqual(api.variables["acme/my-mac-app:LOCAL_RUNNER_ENABLED"], "true")

        // Give the background ephemeral loop time to register, run, and clean up 1 cycle
        try await Task.sleep(nanoseconds: 250_000_000)

        XCTAssertGreaterThanOrEqual(api.registrationTokenRequests, 1)
        XCTAssertTrue(processRunner.ranConfigWithEphemeral)
        XCTAssertTrue(processRunner.spawnedRunScript)

        let midSnapshot = await coordinator.snapshot()
        XCTAssertTrue(midSnapshot.isGlobalSwitchEnabled)
        XCTAssertTrue(midSnapshot.logs.contains { $0.message.contains("falling back to directory-isolated execution") })

        // Now turn global switch OFF (simulating user toggle or app quit)
        await coordinator.shutdownForAppTermination()

        XCTAssertEqual(api.variables["acme/my-mac-app:LOCAL_RUNNER_ENABLED"], "false")
        let finalSnapshot = await coordinator.snapshot()
        XCTAssertFalse(finalSnapshot.isGlobalSwitchEnabled)
        XCTAssertTrue(finalSnapshot.activeSessions.isEmpty)

        // Verify sandboxes were auto-cleaned
        let breakdown = storageManager.computeStorageBreakdown()
        XCTAssertEqual(breakdown.reclaimableSandboxesBytes, 0)
    }
}

private final class StubBinaryManager: RunnerBinaryManaging, Sendable {
    let binary: InstalledRunnerBinary
    init(binary: InstalledRunnerBinary) { self.binary = binary }

    func ensureRunnerBinary(
        architecture: HostArchitecture,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> InstalledRunnerBinary {
        onProgress?("Using stub binary")
        return binary
    }
}

private final class MockRunningHandle: RunningProcessHandle, @unchecked Sendable {
    var terminated = false
    func terminate() { terminated = true }
    func waitUntilExit() async -> Int32 {
        try? await Task.sleep(nanoseconds: 30_000_000)
        return 0
    }
}

private final class MockLifecycleProcessRunner: ProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    var ranConfigWithEphemeral = false
    var spawnedRunScript = false

    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?
    ) async throws -> ProcessExecutionResult {
        lock.withLock {
            if executablePath.hasSuffix("config.sh") && arguments.contains("--ephemeral") {
                ranConfigWithEphemeral = true
            }
        }
        return ProcessExecutionResult(exitCode: 0, stdout: "configured", stderr: "")
    }

    func spawn(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?,
        onOutput: @escaping @Sendable (String) -> Void
    ) throws -> any RunningProcessHandle {
        lock.lock()
        if executablePath.hasSuffix("run.sh") {
            spawnedRunScript = true
        }
        lock.unlock()
        onOutput("Listening for Jobs")
        onOutput("Running job: build-mac")
        return MockRunningHandle()
    }
}
