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
        try await Task.sleep(nanoseconds: 350_000_000)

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

        let api = FakeGitHubAPIClient()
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
            try await Task.sleep(nanoseconds: 50_000_000)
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
            try await Task.sleep(nanoseconds: 40_000_000)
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
            try await Task.sleep(nanoseconds: 40_000_000)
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
