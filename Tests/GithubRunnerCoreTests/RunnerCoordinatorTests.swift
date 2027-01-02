import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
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
        try await Task.sleep(for: .milliseconds(250))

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

    func testHighFrequencyRunnerOutputCoalescesSnapshotEmissions() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerCoalesceTests-\(UUID().uuidString)", isDirectory: true)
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
        let burstProcessRunner = BurstOutputProcessRunner(lineCount: 100)
        let storageManager = StorageManager(paths: paths)

        let repo = Repository(
            id: 8,
            name: "fast-build",
            fullName: "acme/fast-build",
            owner: RepositoryOwner(login: "acme"),
            isPrivate: false,
            defaultBranch: "main",
            htmlURL: URL(string: "https://github.com/acme/fast-build")!
        )

        let coordinator = RunnerCoordinator(
            apiClient: api,
            binaryManager: binaryManager,
            processRunner: burstProcessRunner,
            storageManager: storageManager,
            settings: AppSettings(useSandboxExec: false, autoCleanupAfterJob: true),
            architecture: .arm64,
            maxCyclesPerRepo: 1,
            outputFlushIntervalNanoseconds: 100_000_000
        )

        let emissionCounter = EmissionCounter()
        await coordinator.setStateChangeHandler { snapshot in
            emissionCounter.record(snapshot)
        }

        try await coordinator.enableGlobalSwitch(managedRepositories: [repo])
        try await Task.sleep(for: .milliseconds(350))

        let finalSnapshot = await coordinator.snapshot()
        let compilerLines = finalSnapshot.logs.filter { $0.message.hasPrefix("Compiling file ") }
        XCTAssertEqual(compilerLines.count, 100)

        // 100 rapid output lines must be coalesced into far fewer than 50 snapshot emissions
        // (previously 100 lines caused 200+ snapshot emissions).
        let totalEmissions = emissionCounter.count
        XCTAssertLessThan(totalEmissions, 30)

        await coordinator.disableGlobalSwitch()
    }

    func testStageRunnerDirectoryCopiesRealFilesWithoutSymlinksAndCleansPollutedCache() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerStageTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()

        let fm = FileManager.default
        let fakeBinaryDir = paths.binariesURL.appendingPathComponent("actions-runner-2.321.0-arm64", isDirectory: true)
        let binDir = fakeBinaryDir.appendingPathComponent("bin", isDirectory: true)
        let externalsDir = fakeBinaryDir.appendingPathComponent("externals/node20/bin", isDirectory: true)
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalsDir, withIntermediateDirectories: true)

        try Data("#!/bin/sh\n".utf8).write(to: fakeBinaryDir.appendingPathComponent("config.sh"))
        try Data("#!/bin/sh\n".utf8).write(to: fakeBinaryDir.appendingPathComponent("run.sh"))
        try Data("#!/bin/sh\n".utf8).write(to: fakeBinaryDir.appendingPathComponent("env.sh"))
        try Data("listener-bin".utf8).write(to: binDir.appendingPathComponent("Runner.Listener"))
        try Data("node-bin".utf8).write(to: externalsDir.appendingPathComponent("node"))

        // Pollute shared binary directory with residual runtime state files & dirs
        let pollutedItems = [
            ".runner",
            ".credentials",
            ".credentials_rsaparams",
            ".env",
            ".path",
            ".service",
            ".runner_migrated",
            "extra.rsaparams"
        ]
        for item in pollutedItems {
            try Data("polluted".utf8).write(to: fakeBinaryDir.appendingPathComponent(item))
        }
        try fm.createDirectory(at: fakeBinaryDir.appendingPathComponent("_diag"), withIntermediateDirectories: true)
        try Data("diag".utf8).write(to: fakeBinaryDir.appendingPathComponent("_diag/Runner.log"))
        try fm.createDirectory(at: fakeBinaryDir.appendingPathComponent("_work"), withIntermediateDirectories: true)
        try Data("work".utf8).write(to: fakeBinaryDir.appendingPathComponent("_work/repo.txt"))

        let targetDir = paths.sandboxesURL.appendingPathComponent("run-stage-test/runner", isDirectory: true)
        let coordinator = RunnerCoordinator(
            apiClient: FakeGitHubAPIClient(),
            binaryManager: StubBinaryManager(
                binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)
            ),
            processRunner: MockLifecycleProcessRunner(),
            storageManager: StorageManager(paths: paths),
            architecture: .arm64
        )

        try await coordinator.stageRunnerDirectory(from: fakeBinaryDir, to: targetDir)

        // Verify staged runner files exist as real copies (NOT symlinks pointing back to fakeBinaryDir)
        let expectedStagedRelativePaths = [
            "config.sh",
            "run.sh",
            "env.sh",
            "bin",
            "bin/Runner.Listener",
            "externals/node20/bin/node"
        ]
        let resolvedTargetRoot = targetDir.resolvingSymlinksInPath().path
        let resolvedBinaryRoot = fakeBinaryDir.resolvingSymlinksInPath().path

        for relativePath in expectedStagedRelativePaths {
            let stagedURL = targetDir.appendingPathComponent(relativePath)
            XCTAssertTrue(fm.fileExists(atPath: stagedURL.path), "Missing staged item: \(relativePath)")
            XCTAssertThrowsError(
                try fm.destinationOfSymbolicLink(atPath: stagedURL.path),
                "Staged item '\(relativePath)' must be a real copied file/dir, not a symlink"
            )
            let resolvedPath = stagedURL.resolvingSymlinksInPath().path
            XCTAssertTrue(
                resolvedPath.hasPrefix(resolvedTargetRoot),
                "Expected '\(relativePath)' to resolve inside runnerWorkingURL (\(resolvedTargetRoot)), got \(resolvedPath)"
            )
            XCTAssertFalse(
                resolvedPath.hasPrefix(resolvedBinaryRoot),
                "Staged item '\(relativePath)' must not resolve back to shared binary cache"
            )
        }

        // Verify all polluted state files were skipped in targetDir AND cleaned from fakeBinaryDir
        for item in pollutedItems + ["_diag", "_work"] {
            XCTAssertFalse(
                fm.fileExists(atPath: targetDir.appendingPathComponent(item).path),
                "Polluted item '\(item)' must not be copied into staged runner directory"
            )
            XCTAssertFalse(
                fm.fileExists(atPath: fakeBinaryDir.appendingPathComponent(item).path),
                "Polluted item '\(item)' must be cleaned from shared binary cache"
            )
        }
    }

    func testSequentialAndMultiRepoEphemeralCyclesStayIsolatedAndAvoidAlreadyConfiguredError() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerIsolationTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()

        let fm = FileManager.default
        let fakeBinaryDir = paths.binariesURL.appendingPathComponent("actions-runner-2.321.0-arm64", isDirectory: true)
        let binDir = fakeBinaryDir.appendingPathComponent("bin", isDirectory: true)
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: fakeBinaryDir.appendingPathComponent("config.sh"))
        try Data("#!/bin/sh\n".utf8).write(to: fakeBinaryDir.appendingPathComponent("run.sh"))
        try Data("listener-bin".utf8).write(to: binDir.appendingPathComponent("Runner.Listener"))

        // Pre-pollute the shared binary cache (simulating an upgraded user's existing cache)
        try Data("{\"agentId\":1}".utf8).write(to: fakeBinaryDir.appendingPathComponent(".runner"))
        try Data("{\"scheme\":\"OAuth\"}".utf8).write(to: fakeBinaryDir.appendingPathComponent(".credentials"))
        try Data("rsa".utf8).write(to: fakeBinaryDir.appendingPathComponent(".credentials_rsaparams"))
        try Data("ENV=1".utf8).write(to: fakeBinaryDir.appendingPathComponent(".env"))
        try Data("/usr/bin".utf8).write(to: fakeBinaryDir.appendingPathComponent(".path"))
        try fm.createDirectory(at: fakeBinaryDir.appendingPathComponent("_diag"), withIntermediateDirectories: true)
        try fm.createDirectory(at: fakeBinaryDir.appendingPathComponent("_work"), withIntermediateDirectories: true)

        let api = ConfigurableGitHubAPIClient()
        let binaryManager = StubBinaryManager(
            binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)
        )
        let processRunner = RealisticSymlinkResolvingConfigProcessRunner()
        let storageManager = StorageManager(paths: paths)

        let repo1 = Repository(
            id: 101,
            name: "repo-one",
            fullName: "acme/repo-one",
            owner: RepositoryOwner(login: "acme"),
            isPrivate: false,
            defaultBranch: "main",
            htmlURL: URL(string: "https://github.com/acme/repo-one")!
        )
        let repo2 = Repository(
            id: 102,
            name: "repo-two",
            fullName: "acme/repo-two",
            owner: RepositoryOwner(login: "acme"),
            isPrivate: false,
            defaultBranch: "main",
            htmlURL: URL(string: "https://github.com/acme/repo-two")!
        )

        let coordinator = RunnerCoordinator(
            apiClient: api,
            binaryManager: binaryManager,
            processRunner: processRunner,
            storageManager: storageManager,
            settings: AppSettings(useSandboxExec: false, autoCleanupAfterJob: true),
            architecture: .arm64,
            maxCyclesPerRepo: 2,
            outputFlushIntervalNanoseconds: 0
        )

        try await coordinator.enableGlobalSwitch(managedRepositories: [repo1, repo2])

        // Wait up to 5 seconds for all 4 cycles (2 repos x 2 sequential cycles) to complete
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            if processRunner.totalConfigAttempts >= 4 {
                let snap = await coordinator.snapshot()
                if snap.activeSessions.isEmpty {
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        XCTAssertEqual(processRunner.configSuccessCount, 4, "All 4 ephemeral config.sh runs should succeed")
        XCTAssertEqual(processRunner.configFailureCount, 0, "No config.sh run should fail with already-configured error")

        let resolvedBinaryPath = fakeBinaryDir.resolvingSymlinksInPath().path
        let roots = processRunner.resolvedRunnerRoots
        XCTAssertEqual(roots.count, 4)
        XCTAssertEqual(Set(roots).count, 4, "Each ephemeral cycle must resolve to its own distinct runner directory")
        for root in roots {
            XCTAssertNotEqual(root, resolvedBinaryPath, "Runner.Listener must never resolve back to the shared binary cache")
        }

        // Verify shared binary cache remains completely clean after all cycles
        for stateItem in [".runner", ".credentials", ".credentials_rsaparams", ".env", ".path", "_diag", "_work"] {
            XCTAssertFalse(
                fm.fileExists(atPath: fakeBinaryDir.appendingPathComponent(stateItem).path),
                "Shared binary cache must not contain '\(stateItem)' after ephemeral cycles"
            )
        }

        let snap = await coordinator.snapshot()
        XCTAssertFalse(
            snap.logs.contains { $0.message.contains("Cannot configure the runner because it is already configured") },
            "Coordinator logs must not contain already-configured errors"
        )

        await coordinator.disableGlobalSwitch()
    }

    func testCoordinatorHandlesCustomPathsWithSpacesSafelyForConfigAndSandboxExec() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerSpacedCoordTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let spacedBase = tempBase
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("GithubRunner", isDirectory: true)
        let paths = AppStoragePaths(baseURL: spacedBase)
        try paths.ensureDirectoriesExist()

        let fm = FileManager.default
        let fakeBinaryDir = paths.binariesURL.appendingPathComponent("actions-runner-2.321.0-arm64", isDirectory: true)
        try fm.createDirectory(at: fakeBinaryDir, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: fakeBinaryDir.appendingPathComponent("config.sh"))
        try Data("#!/bin/sh\n".utf8).write(to: fakeBinaryDir.appendingPathComponent("run.sh"))

        // Create a stub executable file for sandbox-exec so the coordinator exercises the sandbox-exec launch path
        let fakeSandboxExec = tempBase.appendingPathComponent("fake-sandbox-exec")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeSandboxExec)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSandboxExec.path)

        let api = FakeGitHubAPIClient()
        let binaryManager = StubBinaryManager(
            binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)
        )
        let processRunner = RecordingProcessRunner()
        let storageManager = StorageManager(paths: paths)

        let repo = Repository(
            id: 202,
            name: "spaced-repo",
            fullName: "acme/spaced-repo",
            owner: RepositoryOwner(login: "acme"),
            isPrivate: false,
            defaultBranch: "main",
            htmlURL: URL(string: "https://github.com/acme/spaced-repo")!
        )

        let coordinator = RunnerCoordinator(
            apiClient: api,
            binaryManager: binaryManager,
            processRunner: processRunner,
            storageManager: storageManager,
            settings: AppSettings(useSandboxExec: true, autoCleanupAfterJob: true),
            architecture: .arm64,
            sandboxExecPath: fakeSandboxExec.path,
            maxCyclesPerRepo: 1,
            outputFlushIntervalNanoseconds: 0
        )

        try await coordinator.enableGlobalSwitch(managedRepositories: [repo])

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if processRunner.spawnInvocation != nil {
                let snap = await coordinator.snapshot()
                if snap.activeSessions.isEmpty {
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(40))
        }

        let configCall = try XCTUnwrap(processRunner.configInvocation, "Expected config.sh to be invoked")
        XCTAssertTrue(configCall.executablePath.contains("Application Support"))
        XCTAssertTrue(configCall.executablePath.hasSuffix("/runner/config.sh"))
        XCTAssertEqual(configCall.workingDirectory?.path.contains("Application Support"), true)

        let workFlagIdx = try XCTUnwrap(configCall.arguments.firstIndex(of: "--work"))
        let workArg = configCall.arguments[workFlagIdx + 1]
        XCTAssertTrue(workArg.contains("Application Support"), "--work argument must not be split or truncated")
        XCTAssertTrue(workArg.hasSuffix("/work"))

        let env = try XCTUnwrap(configCall.environment)
        XCTAssertEqual(env["RUNNER_TEMP"]?.contains("Application Support"), true)
        XCTAssertEqual(env["TMPDIR"]?.contains("Application Support"), true)
        XCTAssertEqual(env["HOME"]?.contains("Application Support"), true)

        let spawnCall = try XCTUnwrap(processRunner.spawnInvocation, "Expected sandbox-exec spawn to be invoked")
        XCTAssertEqual(spawnCall.executablePath, fakeSandboxExec.path)
        XCTAssertEqual(spawnCall.arguments.count, 3, "sandbox-exec arguments must be passed as exact argv entries without shell splitting")
        XCTAssertEqual(spawnCall.arguments[0], "-f")
        XCTAssertTrue(spawnCall.arguments[1].contains("Application Support"))
        XCTAssertTrue(spawnCall.arguments[1].hasSuffix("/profile.sb"))
        XCTAssertTrue(spawnCall.arguments[2].contains("Application Support"))
        XCTAssertTrue(spawnCall.arguments[2].hasSuffix("/runner/run.sh"))

        let profileContent = try XCTUnwrap(processRunner.capturedProfileContent, "Expected profile.sb to exist at spawn time")
        XCTAssertTrue(profileContent.contains("Application Support"))
        XCTAssertFalse(profileContent.contains("\\ "))

        await coordinator.disableGlobalSwitch()
    }

    func testAppSettingsDefaultsUseSandboxExecToFalse() {
        let settings = AppSettings()
        XCTAssertFalse(settings.useSandboxExec, "AppSettings() must default useSandboxExec to false")
        XCTAssertTrue(settings.sandboxExecDefaultMigrated, "Fresh AppSettings() must already be marked migrated")
        XCTAssertTrue(settings.autoCleanupAfterJob)

        let session = ActiveRunnerSession(
            id: "run-1",
            repositoryFullName: "acme/app",
            runnerName: "mac-local-app-1",
            sandboxURL: URL(fileURLWithPath: "/tmp/run-1", isDirectory: true)
        )
        XCTAssertFalse(session.usingSandboxExec, "ActiveRunnerSession default usingSandboxExec must be false")
    }

    func testAppSettingsMigratesLegacyPersistedUseSandboxExecOnceAndPreservesOptIn() throws {
        // 1. Legacy persisted JSON from an earlier build (useSandboxExec: true, no migration marker)
        let legacyJSON = """
        {
            "runnerLabel": "custom-mac-runner",
            "useSandboxExec": true,
            "autoCleanupAfterJob": false,
            "extraReadPaths": ["/opt/custom"],
            "extraWritePaths": ["/tmp/custom"]
        }
        """
        let legacyData = Data(legacyJSON.utf8)

        let migratedResult = try AppSettings.decodeWithMigration(from: legacyData)
        XCTAssertTrue(migratedResult.didMigrate, "Legacy settings without migration marker must trigger one-time migration")
        XCTAssertFalse(migratedResult.settings.useSandboxExec, "Legacy useSandboxExec: true must migrate once to false")
        XCTAssertTrue(migratedResult.settings.sandboxExecDefaultMigrated)
        XCTAssertEqual(migratedResult.settings.runnerLabel, "custom-mac-runner")
        XCTAssertFalse(migratedResult.settings.autoCleanupAfterJob)
        XCTAssertEqual(migratedResult.settings.extraReadPaths, ["/opt/custom"])
        XCTAssertEqual(migratedResult.settings.extraWritePaths, ["/tmp/custom"])

        // Direct JSONDecoder decoding must also perform the migration
        let directDecoded = try JSONDecoder().decode(AppSettings.self, from: legacyData)
        XCTAssertFalse(directDecoded.useSandboxExec)
        XCTAssertTrue(directDecoded.sandboxExecDefaultMigrated)

        // 2. Already-migrated settings where the user explicitly opted back into useSandboxExec: true
        let optedInSettings = AppSettings(
            runnerLabel: "custom-mac-runner",
            useSandboxExec: true,
            autoCleanupAfterJob: true,
            sandboxExecDefaultMigrated: true
        )
        let optedInData = try JSONEncoder().encode(optedInSettings)
        let optedInResult = try AppSettings.decodeWithMigration(from: optedInData)
        XCTAssertFalse(optedInResult.didMigrate, "Already-migrated settings must not migrate again")
        XCTAssertTrue(optedInResult.settings.useSandboxExec, "Explicit user opt-in to useSandboxExec: true must be preserved")

        // 3. End-to-end UserDefaults upgrade + subsequent opt-in persistence round-trip
        let suiteName = "com.amintacccp.github-runner.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let key = AppSettings.userDefaultsKey

        defaults.set(legacyData, forKey: key)

        // First load on upgrade migrates useSandboxExec -> false and re-persists migration marker
        var loaded = AppSettings.load(from: defaults, key: key)
        XCTAssertFalse(loaded.useSandboxExec)
        XCTAssertTrue(loaded.sandboxExecDefaultMigrated)

        // Verify persisted data in UserDefaults now has the migration marker
        let persistedAfterMigration = try XCTUnwrap(defaults.data(forKey: key))
        let secondCheck = try AppSettings.decodeWithMigration(from: persistedAfterMigration)
        XCTAssertFalse(secondCheck.didMigrate)
        XCTAssertFalse(secondCheck.settings.useSandboxExec)

        // User explicitly opts in to sandbox-exec later and saves
        loaded.useSandboxExec = true
        loaded.save(to: defaults, key: key)

        // Subsequent app launch preserves the explicit opt-in
        let reloadedAfterOptIn = AppSettings.load(from: defaults, key: key)
        XCTAssertTrue(reloadedAfterOptIn.useSandboxExec)
        XCTAssertTrue(reloadedAfterOptIn.sandboxExecDefaultMigrated)
    }

    func testCoordinatorDirectLaunchWithoutSandboxExecPreservesFullSandboxEnvironmentIsolation() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerDirectLaunchTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()

        let fm = FileManager.default
        let fakeBinaryDir = paths.binariesURL.appendingPathComponent("actions-runner-2.321.0-arm64", isDirectory: true)
        try fm.createDirectory(at: fakeBinaryDir, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: fakeBinaryDir.appendingPathComponent("config.sh"))
        try Data("#!/bin/sh\n".utf8).write(to: fakeBinaryDir.appendingPathComponent("run.sh"))

        // Provide a valid executable sandbox-exec stub to prove useSandboxExec == false skips it
        let fakeSandboxExec = tempBase.appendingPathComponent("fake-sandbox-exec")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeSandboxExec)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSandboxExec.path)

        let api = FakeGitHubAPIClient()
        let binaryManager = StubBinaryManager(
            binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)
        )
        let processRunner = RecordingProcessRunner()
        let storageManager = StorageManager(paths: paths)

        let repo = Repository(
            id: 303,
            name: "papr",
            fullName: "acme/papr",
            owner: RepositoryOwner(login: "acme"),
            isPrivate: false,
            defaultBranch: "main",
            htmlURL: URL(string: "https://github.com/acme/papr")!
        )

        // Use default AppSettings() where useSandboxExec == false
        let defaultSettings = AppSettings()
        XCTAssertFalse(defaultSettings.useSandboxExec)

        let coordinator = RunnerCoordinator(
            apiClient: api,
            binaryManager: binaryManager,
            processRunner: processRunner,
            storageManager: storageManager,
            settings: defaultSettings,
            architecture: .arm64,
            sandboxExecPath: fakeSandboxExec.path,
            maxCyclesPerRepo: 1,
            outputFlushIntervalNanoseconds: 0
        )

        try await coordinator.enableGlobalSwitch(managedRepositories: [repo])

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if processRunner.spawnInvocation != nil {
                let snap = await coordinator.snapshot()
                if snap.activeSessions.isEmpty {
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(40))
        }

        let spawnCall = try XCTUnwrap(processRunner.spawnInvocation, "Expected direct run.sh spawn to be invoked")
        XCTAssertNotEqual(spawnCall.executablePath, fakeSandboxExec.path, "Must not invoke sandbox-exec when useSandboxExec == false")
        XCTAssertFalse(spawnCall.executablePath.contains("sandbox-exec"))
        XCTAssertTrue(spawnCall.executablePath.hasSuffix("/runner/run.sh"), "Expected direct run.sh invocation, got \(spawnCall.executablePath)")
        XCTAssertEqual(spawnCall.arguments, [], "Direct run.sh launch must pass empty arguments")

        // Verify full SandboxEnvironmentBuilder isolation is still applied to run.sh
        let env = try XCTUnwrap(spawnCall.environment, "Expected isolated environment on direct run.sh launch")
        let sandboxRoot = try XCTUnwrap(env["ACTIONS_RUNNER_EPHEMERAL_SANDBOX"])
        XCTAssertTrue(sandboxRoot.hasPrefix(paths.sandboxesURL.path))
        XCTAssertEqual(env["HOME"], "\(sandboxRoot)/home")
        XCTAssertEqual(env["TMPDIR"], "\(sandboxRoot)/tmp")
        XCTAssertEqual(env["TEMP"], "\(sandboxRoot)/tmp")
        XCTAssertEqual(env["TMP"], "\(sandboxRoot)/tmp")
        XCTAssertEqual(env["RUNNER_TEMP"], "\(sandboxRoot)/tmp")
        XCTAssertEqual(env["RUNNER_TOOL_CACHE"], "\(sandboxRoot)/tool-cache")
        XCTAssertEqual(env["AGENT_TOOLSDIRECTORY"], "\(sandboxRoot)/tool-cache")
        XCTAssertEqual(env["CARGO_HOME"], "\(sandboxRoot)/home/.cargo")
        XCTAssertEqual(env["RUSTUP_HOME"], "\(sandboxRoot)/home/.rustup")
        XCTAssertEqual(env["PNPM_HOME"], "\(sandboxRoot)/home/.local/share/pnpm")
        XCTAssertEqual(env["npm_config_cache"], "\(sandboxRoot)/home/.npm")
        XCTAssertEqual(env["XDG_CACHE_HOME"], "\(sandboxRoot)/home/.cache")
        XCTAssertEqual(env["XDG_DATA_HOME"], "\(sandboxRoot)/home/.local/share")
        XCTAssertEqual(env["XDG_CONFIG_HOME"], "\(sandboxRoot)/home/.config")
        XCTAssertEqual(env["SWIFTPM_CACHE_PATH"], "\(sandboxRoot)/caches/swiftpm")
        XCTAssertEqual(env["CLANG_MODULE_CACHE_PATH"], "\(sandboxRoot)/caches/clang")
        XCTAssertEqual(env["DERIVED_DATA_PATH"], "\(sandboxRoot)/caches/derived-data")

        let configCall = try XCTUnwrap(processRunner.configInvocation)
        let workFlagIdx = try XCTUnwrap(configCall.arguments.firstIndex(of: "--work"))
        XCTAssertEqual(configCall.arguments[workFlagIdx + 1], "\(sandboxRoot)/work")

        let snap = await coordinator.snapshot()
        XCTAssertTrue(snap.logs.contains { $0.message.contains("sandbox-exec: OFF") })
        XCTAssertFalse(snap.logs.contains { $0.message.contains("falling back to directory-isolated execution") })

        await coordinator.disableGlobalSwitch()
    }

    func testRegistrationTokenPassedViaEnvAndStdinNeverInCLIArgsAndRedactedFromLogs() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerTokenSafetyTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fakeBinaryDir = try makeFakeBinaryDir(under: paths)

        let secretToken = "SUPER_SECRET_REG_TOKEN_XYZ"
        let api = ConfigurableGitHubAPIClient()
        api.registrationTokenOverride = { _, _ in .success(RunnerTokenResponse(token: secretToken)) }

        let processRunner = TokenCapturingProcessRunner(failWithStderr: "config error with \(secretToken) leaked")
        let repo = makeRepo(id: 401, name: "token-repo")

        let coordinator = RunnerCoordinator(
            apiClient: api,
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: processRunner,
            storageManager: StorageManager(paths: paths, volumeAvailableBytesProvider: { 50 * StorageManager.bytesPerGiB }),
            settings: AppSettings(autoCleanupAfterJob: true),
            architecture: .arm64,
            maxCyclesPerRepo: 1,
            outputFlushIntervalNanoseconds: 0,
            sleepNanoseconds: { _ in }
        )

        try await coordinator.enableGlobalSwitch(managedRepositories: [repo])

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if !processRunner.invocations.isEmpty {
                let snap = await coordinator.snapshot()
                if !snap.completedJobs.isEmpty { break }
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let call = try XCTUnwrap(processRunner.invocations.first)
        XCTAssertFalse(call.arguments.contains("--token"), "Must never pass --token on command line")
        XCTAssertFalse(call.arguments.contains(secretToken), "Secret registration token must not appear in argv")
        XCTAssertEqual(call.environment?["ACTIONS_RUNNER_INPUT_TOKEN"], secretToken)
        XCTAssertEqual(call.standardInput.flatMap { String(data: $0, encoding: .utf8) }, "\(secretToken)\n")

        let snap = await coordinator.snapshot()
        XCTAssertFalse(snap.logs.contains { $0.message.contains(secretToken) }, "Secret token must be redacted from logs")
        XCTAssertTrue(snap.logs.contains { $0.message.contains("***") })
        let failedJob = try XCTUnwrap(snap.completedJobs.first)
        XCTAssertEqual(failedJob.status, .failed)
        XCTAssertFalse((failedJob.errorMessage ?? "").contains(secretToken))

        await coordinator.disableGlobalSwitch()
    }

    func testDeregistrationUsesGitHubAPIOnlyAndNeverRunsSandboxConfigRemove() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerDeregAPITests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fakeBinaryDir = try makeFakeBinaryDir(under: paths)

        let api = ConfigurableGitHubAPIClient()
        let handle = ControllableRunningHandle()
        let processRunner = ControllableProcessRunner(handleFactory: { _, _, _ in handle })
        let repo = makeRepo(id: 402, name: "dereg-repo")

        let coordinator = RunnerCoordinator(
            apiClient: api,
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: processRunner,
            storageManager: StorageManager(paths: paths, volumeAvailableBytesProvider: { 50 * StorageManager.bytesPerGiB }),
            settings: AppSettings(autoCleanupAfterJob: true),
            architecture: .arm64,
            maxCyclesPerRepo: 1,
            outputFlushIntervalNanoseconds: 0
        )

        try await coordinator.enableGlobalSwitch(managedRepositories: [repo])

        let deadline = Date().addingTimeInterval(3.0)
        var runnerName: String?
        while Date() < deadline {
            let snap = await coordinator.snapshot()
            if let session = snap.activeSessions.first, session.state == .listening {
                runnerName = session.runnerName
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let activeRunnerName = try XCTUnwrap(runnerName)
        api.setRunners([SelfHostedRunner(id: 777, name: activeRunnerName, os: "macos", status: "online", busy: false, labels: [])])

        await coordinator.disableGlobalSwitch()

        XCTAssertEqual(api.deletedRunnerIDs, [777], "Expected GitHub REST API runner deletion")
        XCTAssertEqual(processRunner.removeInvocations, 0, "Must never run sandbox config.sh remove on host")
    }

    func testPartialEnableFailureRollsBackPreviouslySucceededRepositories() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerRollbackTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fakeBinaryDir = try makeFakeBinaryDir(under: paths)

        let api = ConfigurableGitHubAPIClient()
        api.upsertVariableOverride = { _, repo, _, value in
            if repo == "repo-3" && value == "true" {
                throw GitHubAPIError.httpError(statusCode: 403, message: "Resource not accessible")
            }
        }

        let repos = [makeRepo(id: 1, name: "repo-1"), makeRepo(id: 2, name: "repo-2"), makeRepo(id: 3, name: "repo-3")]
        let coordinator = RunnerCoordinator(
            apiClient: api,
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: MockLifecycleProcessRunner(),
            storageManager: StorageManager(paths: paths, volumeAvailableBytesProvider: { 50 * StorageManager.bytesPerGiB }),
            settings: AppSettings(),
            architecture: .arm64,
            maxCyclesPerRepo: 1,
            outputFlushIntervalNanoseconds: 0,
            maxAPIConcurrency: 1
        )

        do {
            try await coordinator.enableGlobalSwitch(managedRepositories: repos)
            XCTFail("Expected partial enable to throw")
        } catch {
            // Expected
        }

        let snap = await coordinator.snapshot()
        XCTAssertFalse(snap.isGlobalSwitchEnabled)
        XCTAssertEqual(api.variableValue(for: "acme/repo-1"), "false")
        XCTAssertEqual(api.variableValue(for: "acme/repo-2"), "false")
    }

    func testPerRepoCircuitBreaker404IsolatesFailingRepoAndBackoffResetsOnSuccess() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerCircuitBreakerTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fakeBinaryDir = try makeFakeBinaryDir(under: paths)

        // Part A: 404 仅熔断失败仓库，健康仓库继续完成作业
        let apiA = ConfigurableGitHubAPIClient()
        apiA.registrationTokenOverride = { _, repo in
            if repo == "missing-repo" {
                return .failure(GitHubAPIError.notFound("acme/missing-repo"))
            }
            return .success(RunnerTokenResponse(token: "OK_TOKEN"))
        }

        let healthyRepo = makeRepo(id: 501, name: "healthy-repo")
        let missingRepo = makeRepo(id: 502, name: "missing-repo")
        let coordinatorA = RunnerCoordinator(
            apiClient: apiA,
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: MockLifecycleProcessRunner(),
            storageManager: StorageManager(paths: paths, volumeAvailableBytesProvider: { 50 * StorageManager.bytesPerGiB }),
            settings: AppSettings(autoCleanupAfterJob: true),
            architecture: .arm64,
            maxCyclesPerRepo: 1,
            outputFlushIntervalNanoseconds: 0,
            sleepNanoseconds: { _ in }
        )

        try await coordinatorA.enableGlobalSwitch(managedRepositories: [healthyRepo, missingRepo])
        let deadlineA = Date().addingTimeInterval(3.0)
        while Date() < deadlineA {
            let snap = await coordinatorA.snapshot()
            let missingPaused = snap.repositoryStatuses[missingRepo.fullName]?.lifecycleState == .paused
            let healthyDone = snap.completedJobs.contains { $0.repositoryFullName == healthyRepo.fullName && $0.status == .succeeded }
            if missingPaused && healthyDone { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        let snapA = await coordinatorA.snapshot()
        XCTAssertEqual(snapA.repositoryStatuses[missingRepo.fullName]?.lifecycleState, .paused)
        XCTAssertEqual(snapA.repositoryStatuses[missingRepo.fullName]?.lastFailureKind, .repositoryPermissionOrNotFound)
        XCTAssertEqual(apiA.variableValue(for: missingRepo.fullName), "false")
        XCTAssertTrue(snapA.completedJobs.contains { $0.repositoryFullName == healthyRepo.fullName && $0.status == .succeeded })
        await coordinatorA.disableGlobalSwitch()

        // Part B: 瞬时 500 指数退避（1s, 2s, 4s），第 4 次成功后重置连续失败计数
        let sleepRecorder = SleepRecorder()
        let attemptCounter = AttemptCounter()
        let apiB = ConfigurableGitHubAPIClient()
        apiB.registrationTokenOverride = { _, _ in
            let attempt = attemptCounter.increment()
            if attempt <= 3 {
                return .failure(GitHubAPIError.httpError(statusCode: 500, message: "Internal Server Error"))
            }
            return .success(RunnerTokenResponse(token: "RECOVERED_TOKEN"))
        }

        let flakyRepo = makeRepo(id: 503, name: "flaky-repo")
        let coordinatorB = RunnerCoordinator(
            apiClient: apiB,
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: MockLifecycleProcessRunner(),
            storageManager: StorageManager(paths: paths, volumeAvailableBytesProvider: { 50 * StorageManager.bytesPerGiB }),
            settings: AppSettings(autoCleanupAfterJob: true),
            architecture: .arm64,
            maxCyclesPerRepo: 4,
            outputFlushIntervalNanoseconds: 0,
            maxConsecutiveFailures: 5,
            sleepNanoseconds: { ns in sleepRecorder.record(ns) },
            jitterFactor: { 1.0 }
        )

        try await coordinatorB.enableGlobalSwitch(managedRepositories: [flakyRepo])
        let deadlineB = Date().addingTimeInterval(3.0)
        while Date() < deadlineB {
            let snap = await coordinatorB.snapshot()
            let flakySucceeded = snap.completedJobs.contains {
                $0.repositoryFullName == flakyRepo.fullName && $0.status == .succeeded
            }
            let flakyReset = snap.repositoryStatuses[flakyRepo.fullName]?.lifecycleState == .active
                && snap.repositoryStatuses[flakyRepo.fullName]?.consecutiveFailures == 0
            if flakySucceeded && flakyReset { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        let snapB = await coordinatorB.snapshot()
        XCTAssertEqual(snapB.repositoryStatuses[flakyRepo.fullName]?.lifecycleState, .active)
        XCTAssertEqual(snapB.repositoryStatuses[flakyRepo.fullName]?.consecutiveFailures, 0)
        let backoffSleeps = sleepRecorder.recorded.filter { $0 >= 1_000_000_000 }
        XCTAssertEqual(backoffSleeps, [1_000_000_000, 2_000_000_000, 4_000_000_000])
        await coordinatorB.disableGlobalSwitch()

        // Part C: 401 鉴权失效暂停全部仓库并设置全局告警
        let apiC = ConfigurableGitHubAPIClient()
        apiC.registrationTokenOverride = { _, _ in .failure(GitHubAPIError.unauthorized) }
        let coordinatorC = RunnerCoordinator(
            apiClient: apiC,
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: MockLifecycleProcessRunner(),
            storageManager: StorageManager(paths: paths, volumeAvailableBytesProvider: { 50 * StorageManager.bytesPerGiB }),
            settings: AppSettings(),
            architecture: .arm64,
            maxCyclesPerRepo: 2,
            outputFlushIntervalNanoseconds: 0,
            sleepNanoseconds: { _ in }
        )
        try await coordinatorC.enableGlobalSwitch(managedRepositories: [healthyRepo, missingRepo])
        let deadlineC = Date().addingTimeInterval(3.0)
        while Date() < deadlineC {
            let snap = await coordinatorC.snapshot()
            if snap.globalAlertMessage != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let snapC = await coordinatorC.snapshot()
        XCTAssertNotNil(snapC.globalAlertMessage)
        XCTAssertEqual(snapC.repositoryStatuses[healthyRepo.fullName]?.lastFailureKind, .authExpired)
        XCTAssertEqual(snapC.repositoryStatuses[missingRepo.fullName]?.lastFailureKind, .authExpired)
        await coordinatorC.disableGlobalSwitch()
    }

    func testMissingRequiredScopesTriggersGlobalAuthCircuitBreakerWithoutRetry() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerMissingScopesTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fakeBinaryDir = try makeFakeBinaryDir(under: paths)

        // 模拟 PAT 缺少必需的 workflow 权限范围，应立即触发全局鉴权熔断且不进入无意义重试退避
        let sleepRecorder = SleepRecorder()
        let api = ConfigurableGitHubAPIClient()
        api.registrationTokenOverride = { _, _ in
            .failure(GitHubAPIError.missingRequiredScopes(["workflow"]))
        }

        let repoA = makeRepo(id: 511, name: "scope-repo-a")
        let repoB = makeRepo(id: 512, name: "scope-repo-b")
        let coordinator = RunnerCoordinator(
            apiClient: api,
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: MockLifecycleProcessRunner(),
            storageManager: StorageManager(paths: paths, volumeAvailableBytesProvider: { 50 * StorageManager.bytesPerGiB }),
            settings: AppSettings(),
            architecture: .arm64,
            maxCyclesPerRepo: 3,
            outputFlushIntervalNanoseconds: 0,
            sleepNanoseconds: { ns in sleepRecorder.record(ns) }
        )

        try await coordinator.enableGlobalSwitch(managedRepositories: [repoA, repoB])
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            let snap = await coordinator.snapshot()
            let allPaused = snap.repositoryStatuses[repoA.fullName]?.lifecycleState == .paused
                && snap.repositoryStatuses[repoB.fullName]?.lifecycleState == .paused
            if snap.globalAlertMessage != nil && allPaused { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        let snap = await coordinator.snapshot()
        let alertMessage = try XCTUnwrap(snap.globalAlertMessage)
        XCTAssertTrue(alertMessage.contains("workflow"))
        XCTAssertEqual(snap.repositoryStatuses[repoA.fullName]?.lifecycleState, .paused)
        XCTAssertEqual(snap.repositoryStatuses[repoB.fullName]?.lifecycleState, .paused)
        XCTAssertEqual(snap.repositoryStatuses[repoA.fullName]?.lastFailureKind, .authExpired)
        XCTAssertEqual(snap.repositoryStatuses[repoB.fullName]?.lastFailureKind, .authExpired)
        XCTAssertNil(snap.repositoryStatuses[repoA.fullName]?.nextRetryAt)
        XCTAssertNil(snap.repositoryStatuses[repoB.fullName]?.nextRetryAt)
        XCTAssertLessThanOrEqual(api.registrationTokenCalls, 2)
        XCTAssertTrue(sleepRecorder.recorded.isEmpty)

        await coordinator.disableGlobalSwitch()
    }

    func testNetworkOfflinePausesPollingAndDiskPreflightBlocksSandboxCreation() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerNetDiskTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fakeBinaryDir = try makeFakeBinaryDir(under: paths)
        let repo = makeRepo(id: 601, name: "net-repo")

        // 1. 断网暂停 -> 恢复后继续执行
        let monitor = MockNetworkPathMonitor(initiallySatisfied: false)
        let apiNet = ConfigurableGitHubAPIClient()
        let coordinatorNet = RunnerCoordinator(
            apiClient: apiNet,
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: MockLifecycleProcessRunner(),
            storageManager: StorageManager(paths: paths, volumeAvailableBytesProvider: { 50 * StorageManager.bytesPerGiB }),
            settings: AppSettings(autoCleanupAfterJob: true),
            architecture: .arm64,
            maxCyclesPerRepo: 1,
            outputFlushIntervalNanoseconds: 0,
            sleepNanoseconds: { _ in },
            networkMonitor: monitor
        )

        try await coordinatorNet.enableGlobalSwitch(managedRepositories: [repo])
        let offlineDeadline = Date().addingTimeInterval(2.0)
        while Date() < offlineDeadline {
            if await coordinatorNet.snapshot().isNetworkOffline { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let offlineSnap = await coordinatorNet.snapshot()
        XCTAssertTrue(offlineSnap.isNetworkOffline)
        XCTAssertEqual(apiNet.registrationTokenCalls, 0)

        monitor.setSatisfied(true)
        let onlineDeadline = Date().addingTimeInterval(3.0)
        while Date() < onlineDeadline {
            let snap = await coordinatorNet.snapshot()
            if !snap.isNetworkOffline && snap.completedJobs.contains(where: { $0.status == .succeeded }) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let onlineSnap = await coordinatorNet.snapshot()
        XCTAssertFalse(onlineSnap.isNetworkOffline)
        XCTAssertGreaterThanOrEqual(apiNet.registrationTokenCalls, 1)
        await coordinatorNet.disableGlobalSwitch()

        // 2. 磁盘空间低于阈值时预检阻止创建沙箱并暂停仓库
        let apiDisk = ConfigurableGitHubAPIClient()
        let coordinatorDisk = RunnerCoordinator(
            apiClient: apiDisk,
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: MockLifecycleProcessRunner(),
            storageManager: StorageManager(paths: paths, volumeAvailableBytesProvider: { 100 * 1_048_576 }),
            settings: AppSettings(minFreeDiskSpaceGB: 5.0),
            architecture: .arm64,
            maxCyclesPerRepo: 1,
            outputFlushIntervalNanoseconds: 0
        )

        try await coordinatorDisk.enableGlobalSwitch(managedRepositories: [repo])
        let diskDeadline = Date().addingTimeInterval(3.0)
        while Date() < diskDeadline {
            if await coordinatorDisk.snapshot().repositoryStatuses[repo.fullName]?.lastFailureKind == .diskSpaceLow { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let diskSnap = await coordinatorDisk.snapshot()
        XCTAssertEqual(diskSnap.repositoryStatuses[repo.fullName]?.lifecycleState, .paused)
        XCTAssertEqual(diskSnap.repositoryStatuses[repo.fullName]?.lastFailureKind, .diskSpaceLow)
        XCTAssertEqual(apiDisk.registrationTokenCalls, 0, "Should abort before requesting registration token when disk is low")
        await coordinatorDisk.disableGlobalSwitch()
    }

    func testConcurrencySlotPoolCapsSimultaneousRunnersAndDrainModeWaitsForRunningJob() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerConcurrencyDrainTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fakeBinaryDir = try makeFakeBinaryDir(under: paths)

        // 1. 并发槽位限制：4 个仓库，上限为 2
        let concurrencyRunner = ConcurrencyTrackingProcessRunner(holdNanoseconds: 80_000_000)
        let repos4 = (1...4).map { makeRepo(id: 700 + $0, name: "slot-\($0)") }
        let coordinatorCap = RunnerCoordinator(
            apiClient: ConfigurableGitHubAPIClient(),
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: concurrencyRunner,
            storageManager: StorageManager(paths: paths, volumeAvailableBytesProvider: { 50 * StorageManager.bytesPerGiB }),
            settings: AppSettings(autoCleanupAfterJob: true, maxConcurrentRunners: 2),
            architecture: .arm64,
            maxCyclesPerRepo: 1,
            outputFlushIntervalNanoseconds: 0,
            sleepNanoseconds: { _ in }
        )

        try await coordinatorCap.enableGlobalSwitch(managedRepositories: repos4)
        let capDeadline = Date().addingTimeInterval(5.0)
        while Date() < capDeadline {
            if await coordinatorCap.snapshot().completedJobs.count >= 4 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let capSnap = await coordinatorCap.snapshot()
        XCTAssertEqual(capSnap.completedJobs.count, 4)
        XCTAssertLessThanOrEqual(concurrencyRunner.maxObservedConcurrency, 2)
        await coordinatorCap.disableGlobalSwitch()

        // 2. 优雅排空模式：立即停止空闲监听会话，等待 .runningJob 会话自然完成
        let idleHandle = ControllableRunningHandle()
        let busyHandle = ControllableRunningHandle()
        let drainAPI = ConfigurableGitHubAPIClient()
        let drainRunner = ControllableProcessRunner { _, _, onOutput in
            if idleHandle.claimIfUnassigned() {
                onOutput("Listening for Jobs")
                return idleHandle
            }
            _ = busyHandle.claimIfUnassigned()
            onOutput("Listening for Jobs")
            onOutput("Running job: macos-dmg-build")
            return busyHandle
        }

        let idleRepo = makeRepo(id: 801, name: "idle-repo")
        let busyRepo = makeRepo(id: 802, name: "busy-repo")
        let coordinatorDrain = RunnerCoordinator(
            apiClient: drainAPI,
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: drainRunner,
            storageManager: StorageManager(paths: paths, volumeAvailableBytesProvider: { 50 * StorageManager.bytesPerGiB }),
            settings: AppSettings(autoCleanupAfterJob: true, maxConcurrentRunners: 2),
            architecture: .arm64,
            maxCyclesPerRepo: 1,
            outputFlushIntervalNanoseconds: 0
        )

        try await coordinatorDrain.enableGlobalSwitch(managedRepositories: [idleRepo, busyRepo])
        let readyDeadline = Date().addingTimeInterval(3.0)
        while Date() < readyDeadline {
            let snap = await coordinatorDrain.snapshot()
            let hasListening = snap.activeSessions.contains { $0.state == .listening }
            let hasRunning = snap.activeSessions.contains { $0.state == .runningJob }
            if hasListening && hasRunning { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        let drainTask = Task { await coordinatorDrain.drainAndStop() }
        let drainStartDeadline = Date().addingTimeInterval(2.0)
        while Date() < drainStartDeadline {
            if idleHandle.wasTerminated { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(idleHandle.wasTerminated, "Idle listening session must be terminated immediately during drain")
        XCTAssertFalse(busyHandle.wasTerminated, "In-flight runningJob session must not be terminated during drain")

        // 让在途作业自然完成
        busyHandle.finish(exitCode: 0)
        await drainTask.value

        let afterDrain = await coordinatorDrain.snapshot()
        XCTAssertFalse(afterDrain.isDraining)
        XCTAssertFalse(afterDrain.isGlobalSwitchEnabled)
        XCTAssertEqual(drainAPI.variableValue(for: idleRepo.fullName), "false")
        XCTAssertEqual(drainAPI.variableValue(for: busyRepo.fullName), "false")
    }

    func testStartupReconciliationAndPersistentLogsAndHistory() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerReconcileLogTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fakeBinaryDir = try makeFakeBinaryDir(under: paths)
        let storageManager = StorageManager(paths: paths, volumeAvailableBytesProvider: { 50 * StorageManager.bytesPerGiB })
        let repo = makeRepo(id: 901, name: "reconcile-repo")

        // 1. 预置上次异常退出的清单与孤儿沙箱
        let orphanSandbox = paths.sandboxesURL.appendingPathComponent("run-orphan-1", isDirectory: true)
        try FileManager.default.createDirectory(at: orphanSandbox, withIntermediateDirectories: true)
        try Data("orphan".utf8).write(to: orphanSandbox.appendingPathComponent("leftover.txt"))

        storageManager.saveRunManifest(
            RunnerRunManifest(
                enabledRepositories: [repo.fullName],
                activeEntries: [
                    RunnerRunManifestEntry(
                        runID: "run-orphan-1",
                        repositoryFullName: repo.fullName,
                        runnerName: "mac-local-reconcile-orphan",
                        processGroupID: nil
                    )
                ]
            )
        )

        let api = ConfigurableGitHubAPIClient()
        api.setRunners([SelfHostedRunner(id: 555, name: "mac-local-reconcile-orphan", os: "macos", status: "offline", busy: false, labels: [])])

        let coordinator = RunnerCoordinator(
            apiClient: api,
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: MockLifecycleProcessRunner(),
            storageManager: storageManager,
            settings: AppSettings(autoCleanupAfterJob: true),
            architecture: .arm64,
            maxCyclesPerRepo: 1,
            outputFlushIntervalNanoseconds: 0
        )

        await coordinator.reconcileOnStartup(managedRepositories: [repo])
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanSandbox.path))
        XCTAssertEqual(api.deletedRunnerIDs, [555])
        XCTAssertEqual(api.variableValue(for: repo.fullName), "false")
        XCTAssertNil(storageManager.loadRunManifest())

        // 2. 运行 1 个周期，验证按 runID 落盘日志导出与作业历史持久化重载
        try await coordinator.enableGlobalSwitch(managedRepositories: [repo])
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if !((await coordinator.snapshot()).completedJobs.isEmpty) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let afterRunSnap = await coordinator.snapshot()
        let completed = try XCTUnwrap(afterRunSnap.completedJobs.first)
        XCTAssertEqual(completed.status, .succeeded)
        XCTAssertEqual(completed.jobName, "build-mac")

        let exported = try await coordinator.exportLogs(forRunID: completed.runID)
        XCTAssertTrue(exported.contains("Running job: build-mac"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try storageManager.logFileURL(for: completed.runID).path))

        // 等待后台历史落盘后，新建 Coordinator 验证重载
        let historyDeadline = Date().addingTimeInterval(2.0)
        while Date() < historyDeadline {
            if !storageManager.loadCompletedJobs().isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let reloadedCoordinator = RunnerCoordinator(
            apiClient: api,
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: MockLifecycleProcessRunner(),
            storageManager: storageManager
        )
        let reloadedSnap = await reloadedCoordinator.snapshot()
        XCTAssertEqual(reloadedSnap.completedJobs.first?.runID, completed.runID)

        await coordinator.disableGlobalSwitch()
    }

    func testStartupReconciliationBlocksInvalidRunIDsAndUnverifiedProcessGroups() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerReconcileSecurityTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fm = FileManager.default
        let fakeBinaryDir = try makeFakeBinaryDir(under: paths)
        let storageManager = StorageManager(paths: paths, volumeAvailableBytesProvider: { 50 * StorageManager.bytesPerGiB })
        let repo = makeRepo(id: 902, name: "secure-reconcile-repo")

        // 1. 创建位于 Sandboxes 之外的哨兵目录，以及 Sandboxes 内指向它的符号链接
        let sentinelDir = tempBase.appendingPathComponent("sentinel-outside", isDirectory: true)
        try fm.createDirectory(at: sentinelDir, withIntermediateDirectories: true)
        let sentinelFile = sentinelDir.appendingPathComponent("protected.txt")
        try Data("protected".utf8).write(to: sentinelFile)

        let symlinkSandbox = paths.sandboxesURL.appendingPathComponent("run-symlink-victim", isDirectory: true)
        try fm.createSymbolicLink(at: symlinkSandbox, withDestinationURL: sentinelDir)

        // 2. 创建两个合法孤儿沙箱：一个归属校验失败（模拟 PID 复用），一个归属校验通过
        let foreignSandbox = paths.sandboxesURL.appendingPathComponent("run-foreign-pgid", isDirectory: true)
        let ownedSandbox = paths.sandboxesURL.appendingPathComponent("run-owned-pgid", isDirectory: true)
        try fm.createDirectory(at: foreignSandbox, withIntermediateDirectories: true)
        try fm.createDirectory(at: ownedSandbox, withIntermediateDirectories: true)

        let invalidEntryPGID: Int32 = 42_424
        let foreignPGID: Int32 = 43_434
        let ownedPGID: Int32 = 44_444

        storageManager.saveRunManifest(
            RunnerRunManifest(
                enabledRepositories: [repo.fullName],
                activeEntries: [
                    RunnerRunManifestEntry(
                        runID: "../sentinel-outside",
                        repositoryFullName: repo.fullName,
                        runnerName: "mac-local-evil",
                        processGroupID: invalidEntryPGID
                    ),
                    RunnerRunManifestEntry(
                        runID: "run-foreign-pgid",
                        repositoryFullName: repo.fullName,
                        runnerName: "mac-local-foreign",
                        processGroupID: foreignPGID
                    ),
                    RunnerRunManifestEntry(
                        runID: "run-owned-pgid",
                        repositoryFullName: repo.fullName,
                        runnerName: "mac-local-owned",
                        processGroupID: ownedPGID
                    ),
                    RunnerRunManifestEntry(
                        runID: "run-symlink-victim",
                        repositoryFullName: repo.fullName,
                        runnerName: "mac-local-symlink",
                        processGroupID: nil
                    )
                ]
            )
        )

        final class RecordedSignalBox: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [(pgid: Int32, signal: Int32)] = []

            func append(pgid: Int32, signal: Int32) {
                lock.withLock {
                    storage.append((pgid: pgid, signal: signal))
                }
            }

            func snapshot() -> [(pgid: Int32, signal: Int32)] {
                lock.withLock { storage }
            }
        }

        let signalBox = RecordedSignalBox()
        let api = ConfigurableGitHubAPIClient()

        let coordinator = RunnerCoordinator(
            apiClient: api,
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: MockLifecycleProcessRunner(),
            storageManager: storageManager,
            settings: AppSettings(autoCleanupAfterJob: true),
            architecture: .arm64,
            maxCyclesPerRepo: 1,
            outputFlushIntervalNanoseconds: 0,
            processGroupOwnershipVerifier: { pgid, entry in
                pgid == ownedPGID && entry.runID == "run-owned-pgid"
            },
            processGroupSignalSender: { pgid, sig in
                signalBox.append(pgid: pgid, signal: sig)
                return 0
            }
        )

        await coordinator.reconcileOnStartup(managedRepositories: [repo])

        let recordedSignals = signalBox.snapshot()
        // 仅已通过归属验证的 ownedPGID 会收到探测与 SIGTERM，非 runner 与非法 runID 进程组绝不收到 SIGTERM
        XCTAssertFalse(recordedSignals.contains { $0.pgid == invalidEntryPGID }, "非法 runID 条目不应触发任何进程信号")
        XCTAssertFalse(recordedSignals.contains { $0.pgid == foreignPGID }, "未通过进程归属校验的非 runner 进程组不应收到 SIGTERM")
        XCTAssertTrue(recordedSignals.contains { $0.pgid == ownedPGID && $0.signal == SIGTERM }, "已通过归属校验的孤儿 runner 进程组应收到 SIGTERM")

        // 外部哨兵目录必须完好无损；合法孤儿沙箱已被清理
        XCTAssertTrue(fm.fileExists(atPath: sentinelFile.path), "外部哨兵目录绝不能被路径穿越或符号链接删除")
        XCTAssertFalse(fm.fileExists(atPath: foreignSandbox.path))
        XCTAssertFalse(fm.fileExists(atPath: ownedSandbox.path))

        // 校验警告日志均已记录
        let snap = await coordinator.snapshot()
        XCTAssertTrue(
            snap.logs.contains { $0.level == .warning && $0.message.contains("../sentinel-outside") },
            "应记录被丢弃的非法 runID 警告日志"
        )
        XCTAssertTrue(
            snap.logs.contains { $0.level == .warning && $0.message.contains("\(foreignPGID)") },
            "应记录拒绝向未验证进程组发送 SIGTERM 的警告日志"
        )

        // 校验进程归属路径匹配逻辑
        let expectedSandbox = paths.sandboxesURL.appendingPathComponent("run-check-1", isDirectory: true).path
        XCTAssertTrue(
            RunnerCoordinator.matchesRunnerProcess(
                executablePath: "\(expectedSandbox)/runner/bin/Runner.Listener",
                arguments: ["\(expectedSandbox)/runner/bin/Runner.Listener", "run"],
                expectedSandboxPath: expectedSandbox
            )
        )
        XCTAssertTrue(
            RunnerCoordinator.matchesRunnerProcess(
                executablePath: "/usr/bin/sandbox-exec",
                arguments: ["sandbox-exec", "-f", "\(expectedSandbox)/profile.sb", "\(expectedSandbox)/runner/run.sh"],
                expectedSandboxPath: expectedSandbox
            )
        )
        XCTAssertFalse(
            RunnerCoordinator.matchesRunnerProcess(
                executablePath: "/Applications/Safari.app/Contents/MacOS/Safari",
                arguments: ["/Applications/Safari.app/Contents/MacOS/Safari"],
                expectedSandboxPath: expectedSandbox
            )
        )
        XCTAssertFalse(
            RunnerCoordinator.matchesRunnerProcess(
                executablePath: "/bin/sh",
                arguments: ["/bin/sh", "\(paths.sandboxesURL.path)/run-other/runner/run.sh"],
                expectedSandboxPath: expectedSandbox
            )
        )
    }

    func testGlobalAuthFailureResetsSwitchSessionsAndRunManifest() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerAuthResetTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fakeBinaryDir = try makeFakeBinaryDir(under: paths)
        let storageManager = StorageManager(paths: paths, volumeAvailableBytesProvider: { 50 * StorageManager.bytesPerGiB })

        let api = ConfigurableGitHubAPIClient()
        api.registrationTokenOverride = { _, _ in
            .failure(GitHubAPIError.unauthorized)
        }

        let repo = makeRepo(id: 901, name: "auth-reset-repo")
        let coordinator = RunnerCoordinator(
            apiClient: api,
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: MockLifecycleProcessRunner(),
            storageManager: storageManager,
            settings: AppSettings(),
            architecture: .arm64,
            maxCyclesPerRepo: 2,
            outputFlushIntervalNanoseconds: 0,
            sleepNanoseconds: { _ in }
        )

        try await coordinator.enableGlobalSwitch(managedRepositories: [repo])
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            let snap = await coordinator.snapshot()
            if snap.globalAlertMessage != nil && !snap.isGlobalSwitchEnabled { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        let snap = await coordinator.snapshot()
        XCTAssertFalse(snap.isGlobalSwitchEnabled, "401 熔断后必须复位全局开关")
        XCTAssertFalse(snap.isDraining)
        XCTAssertEqual(snap.activeConcurrencyCount, 0)
        XCTAssertTrue(snap.activeSessions.isEmpty)
        XCTAssertNotNil(snap.globalAlertMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storageManager.runManifestFileURL.path))
    }

    func testRateLimitedBackoffClampsDelayAndDoesNotTripCircuitBreaker() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerRateLimitTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fakeBinaryDir = try makeFakeBinaryDir(under: paths)
        let sleepRecorder = SleepRecorder()
        let attemptCounter = AttemptCounter()

        let api = ConfigurableGitHubAPIClient()
        api.registrationTokenOverride = { _, _ in
            let attempt = attemptCounter.increment()
            if attempt <= 6 {
                return .failure(GitHubAPIError.rateLimited(statusCode: 429, message: "Rate limit", retryAfterSeconds: 2, resetAt: nil))
            }
            return .success(RunnerTokenResponse(token: "RECOVERED_TOKEN"))
        }

        let repo = makeRepo(id: 902, name: "rate-limit-repo")
        let coordinator = RunnerCoordinator(
            apiClient: api,
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: MockLifecycleProcessRunner(),
            storageManager: StorageManager(paths: paths, volumeAvailableBytesProvider: { 50 * StorageManager.bytesPerGiB }),
            settings: AppSettings(autoCleanupAfterJob: true),
            architecture: .arm64,
            maxCyclesPerRepo: 7,
            outputFlushIntervalNanoseconds: 0,
            sleepNanoseconds: { ns in sleepRecorder.record(ns) }
        )

        try await coordinator.enableGlobalSwitch(managedRepositories: [repo])
        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if await coordinator.snapshot().completedJobs.contains(where: { $0.status == .succeeded }) { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        let snap = await coordinator.snapshot()
        XCTAssertTrue(snap.completedJobs.contains(where: { $0.status == .succeeded }))
        XCTAssertNotEqual(snap.repositoryStatuses[repo.fullName]?.lifecycleState, .paused)
        // 限流重试至少经历 6 次且每次限流退避延迟被钳位至 >= 5s
        XCTAssertGreaterThanOrEqual(sleepRecorder.recorded.count, 6)
        XCTAssertTrue(sleepRecorder.recorded.prefix(6).allSatisfy { $0 >= 5_000_000_000 })
        await coordinator.disableGlobalSwitch()
    }

    func testOnDemandPollingStaysIdleUntilQueuedJobAppearsAndDeduplicatesJobID() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerOnDemandTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fakeBinaryDir = try makeFakeBinaryDir(under: paths)

        let pollCounter = AttemptCounter()
        let api = ConfigurableGitHubAPIClient()
        api.listQueuedWorkflowJobsOverride = { owner, repo, _ in
            let poll = pollCounter.increment()
            if poll == 1 {
                return .success(QueuedActionsJobsPollResult(jobs: [], etag: "\"e1\"", notModified: false))
            }
            let job = QueuedActionsJob(
                id: 7777,
                runID: 1001,
                name: "build-macos",
                labels: ["self-hosted", "macOS", "local-mac-runner"]
            )
            return .success(QueuedActionsJobsPollResult(jobs: [job], etag: "\"e2\"", notModified: false))
        }

        let repo = makeRepo(id: 903, name: "ondemand-repo")
        let coordinator = RunnerCoordinator(
            apiClient: api,
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: MockLifecycleProcessRunner(),
            storageManager: StorageManager(paths: paths, volumeAvailableBytesProvider: { 50 * StorageManager.bytesPerGiB }),
            settings: AppSettings(autoCleanupAfterJob: true),
            architecture: .arm64,
            maxCyclesPerRepo: 1,
            outputFlushIntervalNanoseconds: 0,
            sleepNanoseconds: { _ in
                try? await Task.sleep(for: .milliseconds(15))
            },
            onDemandPollingEnabled: true
        )

        try await coordinator.enableGlobalSwitch(managedRepositories: [repo])
        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if await coordinator.snapshot().completedJobs.contains(where: { $0.status == .succeeded }) { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        let snap = await coordinator.snapshot()
        XCTAssertTrue(snap.completedJobs.contains(where: { $0.status == .succeeded }))
        // 同一个 jobID=7777 只会被派发一次
        XCTAssertEqual(api.registrationTokenCalls, 1)
        await coordinator.disableGlobalSwitch()
    }

    func testAccessibilityCopyFormatterProducesExpectedChineseSummaries() {
        let idle = AccessibilityCopyFormatter.menuBarStatusValue(
            isAuthenticated: true,
            isGlobalSwitchEnabled: false,
            isDraining: false,
            isNetworkOffline: false,
            activeSessionCount: 0,
            runningJobCount: 0
        )
        XCTAssertTrue(idle.contains("已关闭"))

        let running = AccessibilityCopyFormatter.menuBarStatusValue(
            isAuthenticated: true,
            isGlobalSwitchEnabled: true,
            isDraining: false,
            isNetworkOffline: false,
            activeSessionCount: 3,
            runningJobCount: 2
        )
        XCTAssertTrue(running.contains("2"))

        let breakdown = StorageBreakdown(
            runnerBinariesBytes: 100 * 1_048_576,
            activeSandboxesBytes: 50 * 1_048_576,
            reclaimableSandboxesBytes: 200 * 1_048_576,
            logsBytes: 10 * 1_048_576,
            sandboxes: [],
            volumeAvailableBytes: 20 * StorageManager.bytesPerGiB
        )
        let summary = AccessibilityCopyFormatter.storageDistributionSummary(breakdown: breakdown)
        XCTAssertTrue(summary.contains("总占用"))
        XCTAssertTrue(summary.contains("可回收沙箱"))
    }

    func testHighVolumeRunnerOutputPreservesFIFOOrderRingBufferAndIncrementalDeltas() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerLogPipelineTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fakeBinaryDir = try makeFakeBinaryDir(under: paths)
        let storageManager = StorageManager(paths: paths, volumeAvailableBytesProvider: { 50 * StorageManager.bytesPerGiB })
        let repo = makeRepo(id: 950, name: "log-stress-repo")

        final class LogDeltaCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var _deltas: [RunnerLogDelta] = []
            private var _entries: [RunnerLogEntry] = []

            func append(_ delta: RunnerLogDelta) {
                lock.withLock {
                    _deltas.append(delta)
                    if delta.wasCleared {
                        _entries = delta.appendedEntries
                    } else {
                        _entries.append(contentsOf: delta.appendedEntries)
                    }
                }
            }

            func snapshot() -> (deltas: [RunnerLogDelta], entries: [RunnerLogEntry]) {
                lock.withLock { (_deltas, _entries) }
            }
        }

        let handle = ControllableRunningHandle()
        let totalLines = 10_000
        let stressRunner = ControllableProcessRunner { _, _, onOutput in
            _ = handle.claimIfUnassigned()
            Task.detached(priority: .userInitiated) {
                onOutput("Running job: stress-build")
                for idx in 0..<totalLines {
                    onOutput("line-\(idx)")
                }
                handle.finish(exitCode: 0)
            }
            return handle
        }

        let collector = LogDeltaCollector()
        let coordinator = RunnerCoordinator(
            apiClient: ConfigurableGitHubAPIClient(),
            binaryManager: StubBinaryManager(binary: InstalledRunnerBinary(version: "2.321.0", architecture: .arm64, directoryURL: fakeBinaryDir)),
            processRunner: stressRunner,
            storageManager: storageManager,
            settings: AppSettings(autoCleanupAfterJob: true),
            architecture: .arm64,
            maxLogEntries: 500,
            maxCyclesPerRepo: 1,
            outputFlushIntervalNanoseconds: 0
        )

        await coordinator.setLogUpdateHandler { delta in
            collector.append(delta)
        }

        try await coordinator.enableGlobalSwitch(managedRepositories: [repo])
        let deadline = Date().addingTimeInterval(10.0)
        while Date() < deadline {
            if !((await coordinator.snapshot()).completedJobs.isEmpty) { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        let finalSnap = await coordinator.snapshot()
        XCTAssertEqual(finalSnap.completedJobs.count, 1)
        XCTAssertEqual(finalSnap.completedJobs.first?.jobName, "stress-build")
        XCTAssertEqual(finalSnap.logs.count, 500, "环形缓冲区必须严格限制容量为 maxLogEntries")

        // 验证末尾 100 条 runner 输出严格保序且包含最后一行 line-9999（退出前无丢尾行）
        let runnerMessages = finalSnap.logs.filter { $0.level == .runner }.map(\.message)
        XCTAssertEqual(runnerMessages.last, "line-\(totalLines - 1)")
        if runnerMessages.count >= 2 {
            XCTAssertEqual(runnerMessages[runnerMessages.count - 2], "line-\(totalLines - 2)")
        }

        // 验证增量回调收到单调递增版本号并包含末尾行
        let collectedBeforeClear = collector.snapshot()
        XCTAssertFalse(collectedBeforeClear.deltas.isEmpty)
        XCTAssertTrue(collectedBeforeClear.entries.contains { $0.message == "line-\(totalLines - 1)" })
        let revisions = collectedBeforeClear.deltas.map(\.revision)
        for idx in 1..<revisions.count {
            XCTAssertGreaterThanOrEqual(revisions[idx], revisions[idx - 1])
        }

        // 验证 clearLogs() 同步发出 wasCleared 增量事件
        await coordinator.clearLogs()
        let afterClearSnap = await coordinator.snapshot()
        XCTAssertTrue(afterClearSnap.logs.isEmpty)
        let collectedAfterClear = collector.snapshot()
        XCTAssertEqual(collectedAfterClear.deltas.last?.wasCleared, true)
        XCTAssertTrue(collectedAfterClear.entries.isEmpty)

        await coordinator.disableGlobalSwitch()
    }

    private func makeFakeBinaryDir(under paths: AppStoragePaths) throws -> URL {
        let fm = FileManager.default
        let dir = paths.binariesURL.appendingPathComponent("actions-runner-2.321.0-arm64", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: dir.appendingPathComponent("config.sh"))
        try Data("#!/bin/sh\n".utf8).write(to: dir.appendingPathComponent("run.sh"))
        return dir
    }

    private func makeRepo(id: Int, name: String) -> Repository {
        TestFixtures.makeRepository(id: id, owner: "acme", name: name)
    }
}

private final class ConfigurableGitHubAPIClient: ForwardingGitHubAPIClient, @unchecked Sendable {
    let baseClient = FakeGitHubAPIClient()
    private let lock = NSLock()
    private var _variables: [String: String] = [:]
    private var _runners: [SelfHostedRunner] = []
    private var _deletedRunnerIDs: [Int] = []
    private var _registrationTokenCalls = 0

    var upsertVariableOverride: (@Sendable (String, String, String, String) throws -> Void)?
    var registrationTokenOverride: (@Sendable (String, String) -> Result<RunnerTokenResponse, Error>)?
    var listQueuedWorkflowJobsOverride: (@Sendable (String, String, String?) -> Result<QueuedActionsJobsPollResult, Error>)?

    var deletedRunnerIDs: [Int] { lock.withLock { _deletedRunnerIDs } }
    var registrationTokenCalls: Int { lock.withLock { _registrationTokenCalls } }

    func setRunners(_ runners: [SelfHostedRunner]) {
        lock.withLock { _runners = runners }
    }

    func variableValue(for fullName: String, name: String = AppSettings.actionsVariableName) -> String? {
        lock.withLock { _variables["\(fullName):\(name)"] }
    }

    func upsertActionsVariable(owner: String, repo: String, name: String, value: String) async throws {
        if let override = upsertVariableOverride {
            try override(owner, repo, name, value)
        }
        lock.withLock { _variables["\(owner)/\(repo):\(name)"] = value }
    }

    func createRegistrationToken(owner: String, repo: String) async throws -> RunnerTokenResponse {
        let count = lock.withLock { () -> Int in
            _registrationTokenCalls += 1
            return _registrationTokenCalls
        }
        if let override = registrationTokenOverride {
            return try override(owner, repo).get()
        }
        return RunnerTokenResponse(token: "REG_TOKEN_\(count)")
    }

    func listSelfHostedRunners(owner: String, repo: String) async throws -> [SelfHostedRunner] {
        lock.withLock { _runners }
    }

    func listQueuedWorkflowJobs(owner: String, repo: String, ifNoneMatch: String?) async throws -> QueuedActionsJobsPollResult {
        if let override = listQueuedWorkflowJobsOverride {
            return try override(owner, repo, ifNoneMatch).get()
        }
        return QueuedActionsJobsPollResult(jobs: [], etag: nil, notModified: false)
    }

    func deleteSelfHostedRunner(owner: String, repo: String, runnerID: Int) async throws {
        lock.withLock { _deletedRunnerIDs.append(runnerID) }
    }
}

private struct TokenCapturedCall: Sendable {
    let arguments: [String]
    let environment: [String: String]?
    let standardInput: Data?
}

private final class TokenCapturingProcessRunner: ProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private let failWithStderr: String?
    private var _invocations: [TokenCapturedCall] = []

    var invocations: [TokenCapturedCall] { lock.withLock { _invocations } }

    init(failWithStderr: String? = nil) {
        self.failWithStderr = failWithStderr
    }

    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?
    ) async throws -> ProcessExecutionResult {
        try await run(
            executablePath: executablePath,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment,
            standardInput: nil
        )
    }

    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?,
        standardInput: Data?
    ) async throws -> ProcessExecutionResult {
        lock.withLock {
            _invocations.append(TokenCapturedCall(arguments: arguments, environment: environment, standardInput: standardInput))
        }
        if let failWithStderr {
            return ProcessExecutionResult(exitCode: 1, stdout: "", stderr: failWithStderr)
        }
        return ProcessExecutionResult(exitCode: 0, stdout: "ok", stderr: "")
    }

    func spawn(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?,
        onOutput: @escaping @Sendable (String) -> Void
    ) throws -> any RunningProcessHandle {
        MockRunningHandle()
    }
}

private final class ControllableRunningHandle: RunningProcessHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var _assigned = false
    private var _terminated = false
    private var _exitCode: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []

    func claimIfUnassigned() -> Bool {
        lock.withLock {
            guard !_assigned else { return false }
            _assigned = true
            return true
        }
    }

    var wasTerminated: Bool { lock.withLock { _terminated } }

    func terminate() {
        lock.withLock { _terminated = true }
        finish(exitCode: 15)
    }

    func finish(exitCode: Int32) {
        let pending: [CheckedContinuation<Int32, Never>] = lock.withLock {
            guard _exitCode == nil else { return [] }
            _exitCode = exitCode
            let copy = waiters
            waiters.removeAll()
            return copy
        }
        for waiter in pending {
            waiter.resume(returning: exitCode)
        }
    }

    func waitUntilExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            let immediateCode = registerExitWaiterSync(continuation)
            if let immediateCode {
                continuation.resume(returning: immediateCode)
            }
        }
    }

    private func registerExitWaiterSync(_ continuation: CheckedContinuation<Int32, Never>) -> Int32? {
        lock.withLock {
            if let code = _exitCode {
                return code
            }
            waiters.append(continuation)
            return nil
        }
    }
}

private final class ControllableProcessRunner: ProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _removeInvocations = 0
    private let handleFactory: @Sendable (String, URL?, @escaping @Sendable (String) -> Void) -> any RunningProcessHandle

    var removeInvocations: Int { lock.withLock { _removeInvocations } }

    init(handleFactory: @escaping @Sendable (String, URL?, @escaping @Sendable (String) -> Void) -> any RunningProcessHandle) {
        self.handleFactory = handleFactory
    }

    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?
    ) async throws -> ProcessExecutionResult {
        if arguments.contains("remove") {
            lock.withLock { _removeInvocations += 1 }
        }
        return ProcessExecutionResult(exitCode: 0, stdout: "ok", stderr: "")
    }

    func spawn(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?,
        onOutput: @escaping @Sendable (String) -> Void
    ) throws -> any RunningProcessHandle {
        handleFactory(executablePath, workingDirectory, onOutput)
    }
}

private final class ConcurrencyTrackingProcessRunner: ProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private let holdNanoseconds: UInt64
    private var current = 0
    private var _maxObserved = 0

    var maxObservedConcurrency: Int { lock.withLock { _maxObserved } }

    init(holdNanoseconds: UInt64) {
        self.holdNanoseconds = holdNanoseconds
    }

    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?
    ) async throws -> ProcessExecutionResult {
        ProcessExecutionResult(exitCode: 0, stdout: "ok", stderr: "")
    }

    func spawn(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?,
        onOutput: @escaping @Sendable (String) -> Void
    ) throws -> any RunningProcessHandle {
        lock.withLock {
            current += 1
            if current > _maxObserved { _maxObserved = current }
        }
        onOutput("Listening for Jobs")
        let hold = holdNanoseconds
        return DelayedReleaseHandle(holdNanoseconds: hold) { [weak self] in
            self?.lock.withLock { self?.current -= 1 }
        }
    }
}

private final class DelayedReleaseHandle: RunningProcessHandle, @unchecked Sendable {
    private let holdNanoseconds: UInt64
    private let onExit: @Sendable () -> Void

    init(holdNanoseconds: UInt64, onExit: @escaping @Sendable () -> Void) {
        self.holdNanoseconds = holdNanoseconds
        self.onExit = onExit
    }

    func terminate() {}

    func waitUntilExit() async -> Int32 {
        try? await Task.sleep(for: .nanoseconds(holdNanoseconds))
        onExit()
        return 0
    }
}

private final class MockNetworkPathMonitor: NetworkPathMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var _isSatisfied: Bool
    private var waiters: [CheckedContinuation<Void, Error>] = []

    init(initiallySatisfied: Bool) {
        self._isSatisfied = initiallySatisfied
    }

    var isSatisfied: Bool { lock.withLock { _isSatisfied } }

    func setSatisfied(_ satisfied: Bool) {
        let pending: [CheckedContinuation<Void, Error>] = lock.withLock {
            _isSatisfied = satisfied
            guard satisfied else { return [] }
            let copy = waiters
            waiters.removeAll()
            return copy
        }
        for waiter in pending {
            waiter.resume()
        }
    }

    func waitUntilSatisfied() async throws {
        try await withCheckedThrowingContinuation { continuation in
            let alreadySatisfied = registerSatisfiedWaiterSync(continuation)
            if alreadySatisfied {
                continuation.resume()
            }
        }
    }

    private func registerSatisfiedWaiterSync(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
        lock.withLock {
            if _isSatisfied {
                return true
            }
            waiters.append(continuation)
            return false
        }
    }
}

private final class SleepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _recorded: [UInt64] = []

    var recorded: [UInt64] { lock.withLock { _recorded } }

    func record(_ ns: UInt64) {
        lock.withLock { _recorded.append(ns) }
    }
}

private final class AttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

private struct RecordedInvocation: Sendable {
    let executablePath: String
    let arguments: [String]
    let workingDirectory: URL?
    let environment: [String: String]?
}

private final class RecordingProcessRunner: ProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _configInvocation: RecordedInvocation?
    private var _spawnInvocation: RecordedInvocation?
    private var _capturedProfileContent: String?

    var configInvocation: RecordedInvocation? { lock.withLock { _configInvocation } }
    var spawnInvocation: RecordedInvocation? { lock.withLock { _spawnInvocation } }
    var capturedProfileContent: String? { lock.withLock { _capturedProfileContent } }

    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?
    ) async throws -> ProcessExecutionResult {
        if executablePath.hasSuffix("config.sh"), !arguments.contains("remove") {
            let record = RecordedInvocation(
                executablePath: executablePath,
                arguments: arguments,
                workingDirectory: workingDirectory,
                environment: environment
            )
            lock.withLock { _configInvocation = record }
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
        let record = RecordedInvocation(
            executablePath: executablePath,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment
        )
        let profileContent: String? = (arguments.count >= 2 && arguments[0] == "-f")
            ? (try? String(contentsOfFile: arguments[1], encoding: .utf8))
            : nil
        lock.withLock {
            _spawnInvocation = record
            _capturedProfileContent = profileContent
        }
        onOutput("Listening for Jobs")
        return MockRunningHandle()
    }
}

/// Simulates real `actions/runner` `config.sh` + `bin/Runner.Listener` behavior:
/// resolves symlinks on `bin/Runner.Listener` to compute its runner root (just like
/// `AppContext.BaseDirectory`), fails if `.runner` already exists in that root, and
/// writes `.runner`, `.credentials*`, `.env`, `.path`, `_diag` into that root.
private final class RealisticSymlinkResolvingConfigProcessRunner: ProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _configSuccessCount = 0
    private var _configFailureCount = 0
    private var _resolvedRunnerRoots: [String] = []

    var configSuccessCount: Int { lock.withLock { _configSuccessCount } }
    var configFailureCount: Int { lock.withLock { _configFailureCount } }
    var totalConfigAttempts: Int { lock.withLock { _configSuccessCount + _configFailureCount } }
    var resolvedRunnerRoots: [String] { lock.withLock { _resolvedRunnerRoots } }

    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?
    ) async throws -> ProcessExecutionResult {
        guard executablePath.hasSuffix("config.sh"), !arguments.contains("remove"), let workDir = workingDirectory else {
            return ProcessExecutionResult(exitCode: 0, stdout: "", stderr: "")
        }

        let listenerURL = workDir.appendingPathComponent("bin/Runner.Listener")
        let resolvedListener = listenerURL.resolvingSymlinksInPath()
        let resolvedRoot = resolvedListener
            .deletingLastPathComponent() // bin/
            .deletingLastPathComponent() // runner root

        let fm = FileManager.default
        let runnerConfigURL = resolvedRoot.appendingPathComponent(".runner")

        if fm.fileExists(atPath: runnerConfigURL.path) {
            lock.withLock {
                _configFailureCount += 1
                _resolvedRunnerRoots.append(resolvedRoot.path)
            }
            return ProcessExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "Cannot configure the runner because it is already configured. To reconfigure the runner, run 'config.cmd remove' or './config.sh remove' first."
            )
        }

        try Data("{\"configured\":true}".utf8).write(to: runnerConfigURL)
        try Data("{\"token\":\"secret\"}".utf8).write(to: resolvedRoot.appendingPathComponent(".credentials"))
        try Data("rsa".utf8).write(to: resolvedRoot.appendingPathComponent(".credentials_rsaparams"))
        try Data("PATH=/usr/bin".utf8).write(to: resolvedRoot.appendingPathComponent(".env"))
        try Data("/usr/bin".utf8).write(to: resolvedRoot.appendingPathComponent(".path"))
        let diagDir = resolvedRoot.appendingPathComponent("_diag", isDirectory: true)
        try fm.createDirectory(at: diagDir, withIntermediateDirectories: true)
        try Data("configured".utf8).write(to: diagDir.appendingPathComponent("Runner.log"))

        lock.withLock {
            _configSuccessCount += 1
            _resolvedRunnerRoots.append(resolvedRoot.path)
        }
        return ProcessExecutionResult(exitCode: 0, stdout: "Runner successfully added", stderr: "")
    }

    func spawn(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?,
        onOutput: @escaping @Sendable (String) -> Void
    ) throws -> any RunningProcessHandle {
        onOutput("Listening for Jobs")
        return MockRunningHandle()
    }
}

private final class EmissionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0

    var count: Int {
        lock.withLock { _count }
    }

    func record(_ snapshot: RunnerCoordinatorSnapshot) {
        lock.withLock { _count += 1 }
    }
}

private final class BurstOutputProcessRunner: ProcessRunner, @unchecked Sendable {
    let lineCount: Int
    init(lineCount: Int) { self.lineCount = lineCount }

    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?
    ) async throws -> ProcessExecutionResult {
        ProcessExecutionResult(exitCode: 0, stdout: "configured", stderr: "")
    }

    func spawn(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?,
        onOutput: @escaping @Sendable (String) -> Void
    ) throws -> any RunningProcessHandle {
        onOutput("Listening for Jobs")
        onOutput("Running job: swift-build")
        for i in 1...lineCount {
            onOutput("Compiling file \(i).swift")
        }
        return MockRunningHandle()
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
        try? await Task.sleep(for: .milliseconds(30))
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
        lock.withLock {
            if executablePath.hasSuffix("run.sh") {
                spawnedRunScript = true
            }
        }
        onOutput("Listening for Jobs")
        onOutput("Running job: build-mac")
        return MockRunningHandle()
    }
}
