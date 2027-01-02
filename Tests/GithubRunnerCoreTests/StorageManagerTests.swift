import XCTest
@testable import GithubRunnerCore

final class StorageManagerTests: XCTestCase {
    func testStorageBreakdownAndSafeCleanupProtectsActiveSandboxes() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerStorageTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()

        // Create fake runner binary file (200 bytes)
        let binaryFile = paths.binariesURL.appendingPathComponent("runner.bin")
        try Data(repeating: 0xAA, count: 200).write(to: binaryFile)

        // Create active sandbox (300 bytes)
        let activeSandbox = paths.sandboxesURL.appendingPathComponent("run-active-1", isDirectory: true)
        try FileManager.default.createDirectory(at: activeSandbox, withIntermediateDirectories: true)
        try Data(repeating: 0xBB, count: 300).write(to: activeSandbox.appendingPathComponent("artifact.dat"))

        // Create reclaimable sandbox (500 bytes)
        let oldSandbox = paths.sandboxesURL.appendingPathComponent("run-old-2", isDirectory: true)
        try FileManager.default.createDirectory(at: oldSandbox, withIntermediateDirectories: true)
        try Data(repeating: 0xCC, count: 500).write(to: oldSandbox.appendingPathComponent("derived.dat"))

        // Create log file (100 bytes)
        try Data(repeating: 0xDD, count: 100).write(to: paths.logsURL.appendingPathComponent("runner.log"))

        let manager = StorageManager(paths: paths)
        let activeIDs: Set<String> = ["run-active-1"]

        let before = manager.computeStorageBreakdown(activeRunIDs: activeIDs)
        let expectedBinaryBytes = manager.directorySize(at: paths.binariesURL)
        let expectedActiveBytes = manager.directorySize(at: activeSandbox)
        let expectedOldBytes = manager.directorySize(at: oldSandbox)
        let expectedLogBytes = manager.directorySize(at: paths.logsURL)

        XCTAssertGreaterThanOrEqual(before.runnerBinariesBytes, 200)
        XCTAssertGreaterThanOrEqual(before.activeSandboxesBytes, 300)
        XCTAssertGreaterThanOrEqual(before.reclaimableSandboxesBytes, 500)
        XCTAssertGreaterThanOrEqual(before.logsBytes, 100)
        XCTAssertEqual(before.runnerBinariesBytes, expectedBinaryBytes)
        XCTAssertEqual(before.activeSandboxesBytes, expectedActiveBytes)
        XCTAssertEqual(before.reclaimableSandboxesBytes, expectedOldBytes)
        XCTAssertEqual(before.logsBytes, expectedLogBytes)
        XCTAssertEqual(
            before.totalBytes,
            expectedBinaryBytes + expectedActiveBytes + expectedOldBytes + expectedLogBytes
        )

        let cleanup = manager.cleanupInactiveSandboxes(activeRunIDs: activeIDs, clearLogs: false)
        XCTAssertEqual(cleanup.removedSandboxIDs, ["run-old-2"])
        XCTAssertEqual(cleanup.skippedActiveSandboxIDs, ["run-active-1"])
        XCTAssertEqual(cleanup.reclaimedBytes, expectedOldBytes)
        XCTAssertTrue(cleanup.errors.isEmpty)

        // Active sandbox still exists; old sandbox is gone
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeSandbox.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldSandbox.path))

        let after = manager.computeStorageBreakdown(activeRunIDs: activeIDs)
        XCTAssertEqual(after.reclaimableSandboxesBytes, 0)
        XCTAssertEqual(after.activeSandboxesBytes, expectedActiveBytes)
        XCTAssertEqual(after.runnerBinariesBytes, expectedBinaryBytes)
    }

    func testAPFSAllocatedSizeAccountingIgnoresSymlinks() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerStorageAPFSTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()

        let dir = paths.sandboxesURL.appendingPathComponent("run-apfs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let dataFile = dir.appendingPathComponent("payload.bin")
        try Data(repeating: 0x11, count: 8192).write(to: dataFile)

        // 创建指向同一文件的符号链接，不应被重复统计
        let symlink = dir.appendingPathComponent("payload-link.bin")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: dataFile)

        let manager = StorageManager(paths: paths)
        let singleFileSize = manager.directorySize(at: dataFile)
        let dirSize = manager.directorySize(at: dir)
        XCTAssertGreaterThanOrEqual(singleFileSize, 8192)
        XCTAssertEqual(dirSize, singleFileSize)
    }

    func testPreflightDiskSpaceAutoReclaimsAndReportsResult() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerStoragePreflightTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()

        let inactiveSandbox = paths.sandboxesURL.appendingPathComponent("run-stale-1", isDirectory: true)
        try FileManager.default.createDirectory(at: inactiveSandbox, withIntermediateDirectories: true)
        try Data(repeating: 0xAB, count: 1024).write(to: inactiveSandbox.appendingPathComponent("data.bin"))

        let activeSandbox = paths.sandboxesURL.appendingPathComponent("run-active-1", isDirectory: true)
        try FileManager.default.createDirectory(at: activeSandbox, withIntermediateDirectories: true)
        try Data(repeating: 0xCD, count: 1024).write(to: activeSandbox.appendingPathComponent("data.bin"))

        // 模拟初始空间不足，回收后仍不足
        let lowManager = StorageManager(paths: paths, volumeAvailableBytesProvider: { 100 * 1_048_576 })
        let lowResult = lowManager.preflightDiskSpace(
            minFreeBytes: StorageManager.defaultMinFreeDiskSpaceBytes,
            activeRunIDs: ["run-active-1"]
        )
        XCTAssertFalse(lowResult.isSufficient)
        XCTAssertEqual(lowResult.cleanupResult?.removedSandboxIDs, ["run-stale-1"])
        XCTAssertEqual(lowResult.cleanupResult?.skippedActiveSandboxIDs, ["run-active-1"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: inactiveSandbox.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeSandbox.path))

        // 模拟磁盘空间充足：不应触发回收
        let okManager = StorageManager(paths: paths, volumeAvailableBytesProvider: { 20 * StorageManager.bytesPerGiB })
        let okResult = okManager.preflightDiskSpace(
            minFreeBytes: StorageManager.defaultMinFreeDiskSpaceBytes,
            activeRunIDs: ["run-active-1"]
        )
        XCTAssertTrue(okResult.isSufficient)
        XCTAssertNil(okResult.cleanupResult)
    }

    func testReclaimByPolicyEvictsExpiredThenLRUWhileProtectingActiveSandboxes() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerStoragePolicyTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fm = FileManager.default
        let now = Date()

        func makeSandbox(_ id: String, bytes: Int, daysAgo: Double) throws -> URL {
            let url = paths.sandboxesURL.appendingPathComponent(id, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(repeating: 0xEE, count: bytes).write(to: url.appendingPathComponent("blob.bin"))
            let mtime = now.addingTimeInterval(-daysAgo * 86_400)
            try fm.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
            return url
        }

        let expiredURL = try makeSandbox("run-expired", bytes: 4096, daysAgo: 10)
        let olderURL = try makeSandbox("run-older", bytes: 16_384, daysAgo: 3)
        let newestURL = try makeSandbox("run-newest", bytes: 4096, daysAgo: 1)
        let activeURL = try makeSandbox("run-active", bytes: 4096, daysAgo: 20)

        let manager = StorageManager(paths: paths)
        let activeSize = manager.directorySize(at: activeURL)
        let newestSize = manager.directorySize(at: newestURL)

        // 配额仅容得下 active + newest，保留天数 7 天
        let result = manager.reclaimByPolicy(
            activeRunIDs: ["run-active"],
            maxBudgetBytes: activeSize + newestSize,
            retentionDays: 7,
            now: now
        )

        XCTAssertEqual(result.removedSandboxIDs, ["run-expired", "run-older"])
        XCTAssertEqual(result.skippedActiveSandboxIDs, ["run-active"])
        XCTAssertFalse(fm.fileExists(atPath: expiredURL.path))
        XCTAssertFalse(fm.fileExists(atPath: olderURL.path))
        XCTAssertTrue(fm.fileExists(atPath: newestURL.path))
        XCTAssertTrue(fm.fileExists(atPath: activeURL.path))
    }

    func testPruneOldBinaryDirectoriesKeepsLatestTwoPerArchitecture() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerStoragePruneTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fm = FileManager.default

        for version in ["2.318.0", "2.319.0", "2.320.0", "2.321.0"] {
            let dir = paths.binariesURL.appendingPathComponent("actions-runner-\(version)-arm64", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(repeating: 0x01, count: 512).write(to: dir.appendingPathComponent("config.sh"))
        }

        let manager = StorageManager(paths: paths)
        let result = manager.pruneOldBinaryDirectories(
            keepingDirectoryName: "actions-runner-2.321.0-arm64",
            maxRetainedPerArchitecture: 2
        )

        XCTAssertEqual(
            result.removedNames,
            ["actions-runner-2.318.0-arm64", "actions-runner-2.319.0-arm64"]
        )
        XCTAssertTrue(fm.fileExists(atPath: paths.binariesURL.appendingPathComponent("actions-runner-2.321.0-arm64").path))
        XCTAssertTrue(fm.fileExists(atPath: paths.binariesURL.appendingPathComponent("actions-runner-2.320.0-arm64").path))
    }

    func testRotateLogFilesAndAsyncCleanupHelpers() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerStorageAsyncTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fm = FileManager.default
        let now = Date()

        for index in 1...4 {
            let file = paths.logsURL.appendingPathComponent("run-\(index).log")
            try Data("log-\(index)\n".utf8).write(to: file)
            try fm.setAttributes(
                [.modificationDate: now.addingTimeInterval(Double(index) * 60)],
                ofItemAtPath: file.path
            )
        }

        let manager = StorageManager(paths: paths)
        let removedLogs = manager.rotateLogFiles(activeRunIDs: ["run-1"], maxFiles: 2, maxTotalBytes: 1_000_000)
        // run-1 活跃受保护，因此淘汰最旧的非活跃日志 run-2 和 run-3
        XCTAssertEqual(removedLogs, ["run-2.log", "run-3.log"])
        XCTAssertTrue(fm.fileExists(atPath: paths.logsURL.appendingPathComponent("run-1.log").path))
        XCTAssertTrue(fm.fileExists(atPath: paths.logsURL.appendingPathComponent("run-4.log").path))

        let sandbox = paths.sandboxesURL.appendingPathComponent("run-async-1", isDirectory: true)
        try fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
        try Data(repeating: 0xAA, count: 1024).write(to: sandbox.appendingPathComponent("file.dat"))

        let breakdown = await manager.computeStorageBreakdownAsync(activeRunIDs: [])
        XCTAssertGreaterThanOrEqual(breakdown.reclaimableSandboxesBytes, 1024)

        let cleanup = await manager.cleanupInactiveSandboxesAsync(activeRunIDs: [], clearLogs: false)
        XCTAssertEqual(cleanup.removedSandboxIDs, ["run-async-1"])
        XCTAssertFalse(fm.fileExists(atPath: sandbox.path))
    }

    func testDefaultMacOSPathsContainNoSpacesAndUseCachesDirectory() {
        let paths = AppStoragePaths.defaultMacOSPaths()

        for url in [paths.baseURL, paths.binariesURL, paths.sandboxesURL, paths.logsURL] {
            XCTAssertFalse(
                url.path.contains(" "),
                "Default storage path must not contain spaces (got: \(url.path))"
            )
            XCTAssertFalse(
                url.path.contains("Application Support"),
                "Default storage path must not live under Application Support (got: \(url.path))"
            )
        }

        XCTAssertEqual(paths.baseURL.lastPathComponent, "GithubRunner")
        XCTAssertEqual(paths.binariesURL.lastPathComponent, "Binaries")
        XCTAssertEqual(paths.sandboxesURL.lastPathComponent, "Sandboxes")
        XCTAssertEqual(paths.logsURL.lastPathComponent, "Logs")

        #if os(macOS)
        XCTAssertTrue(
            paths.baseURL.path.hasSuffix("/Library/Caches/GithubRunner"),
            "Expected macOS default baseURL under ~/Library/Caches/GithubRunner, got: \(paths.baseURL.path)"
        )
        #endif
    }

    func testRunIDValidationAndRemoveSandboxBlocksTraversalAndSymlinks() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerStorageSecurityTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let appBase = tempBase.appendingPathComponent("AppData", isDirectory: true)
        let paths = AppStoragePaths(baseURL: appBase)
        try paths.ensureDirectoriesExist()
        let fm = FileManager.default

        // 创建位于 Sandboxes 之外的哨兵目录，验证任何恶意 runID 与符号链接都不会将其删除
        let sentinelDir = appBase.appendingPathComponent("sentinel-outside", isDirectory: true)
        try fm.createDirectory(at: sentinelDir, withIntermediateDirectories: true)
        let sentinelFile = sentinelDir.appendingPathComponent("keep.txt")
        try Data("do-not-delete".utf8).write(to: sentinelFile)

        let manager = StorageManager(paths: paths)
        let logWriter = SessionLogWriter(logsDirectoryURL: paths.logsURL)

        // 1. 合法 runID 应通过校验
        for validID in ["run-1700000000-abcd1234", "A1.b_2-c", UUID().uuidString] {
            XCTAssertTrue(StorageManager.isValidRunID(validID), "合法 runID 应被接受: \(validID)")
            XCTAssertNoThrow(try StorageManager.validateRunID(validID))
            XCTAssertNoThrow(try manager.logFileURL(for: validID))
            XCTAssertNoThrow(try logWriter.logFileURL(for: validID))
        }

        // 2. 非法 runID（空串、.、..、路径穿越、斜杠、反斜杠、NUL、超长、前导点）均应被拒绝
        let overlongID = String(repeating: "a", count: StorageManager.maxRunIDLength + 1)
        let invalidIDs = [
            "",
            ".",
            "..",
            "../sentinel-outside",
            "../../etc",
            "a/b",
            "a\\b",
            "run\0evil",
            ".hidden",
            "-leading-dash",
            "has space",
            overlongID
        ]
        for badID in invalidIDs {
            XCTAssertFalse(StorageManager.isValidRunID(badID), "非法 runID 必须被拒绝: \(badID)")
            XCTAssertThrowsError(try manager.removeSandbox(runID: badID)) { error in
                guard case StorageSecurityError.invalidRunID = error else {
                    XCTFail("removeSandbox(\(badID)) 期望抛出 invalidRunID，实际得到: \(error)")
                    return
                }
            }
            XCTAssertThrowsError(try manager.logFileURL(for: badID)) { error in
                guard case StorageSecurityError.invalidRunID = error else {
                    XCTFail("logFileURL(\(badID)) 期望抛出 invalidRunID，实际得到: \(error)")
                    return
                }
            }
            XCTAssertThrowsError(try logWriter.logFileURL(for: badID)) { error in
                guard case StorageSecurityError.invalidRunID = error else {
                    XCTFail("SessionLogWriter.logFileURL(\(badID)) 期望抛出 invalidRunID，实际得到: \(error)")
                    return
                }
            }
        }

        // 验证 SessionLogWriter.append 对非法 runID 不落盘越界文件
        logWriter.append(runID: "../escaped-log", timestamp: Date(), level: .info, source: "Test", message: "blocked")
        await logWriter.flush()
        XCTAssertFalse(fm.fileExists(atPath: appBase.appendingPathComponent("escaped-log.log").path))
        XCTAssertTrue(fm.fileExists(atPath: sentinelFile.path), "外部哨兵目录绝不能被路径穿越删除")

        // 3. 在 Sandboxes/ 下放置指向外部哨兵目录的符号链接，removeSandbox 必须拒绝并保留外部目录
        let symlinkSandbox = paths.sandboxesURL.appendingPathComponent("run-symlink-escape", isDirectory: true)
        try fm.createSymbolicLink(at: symlinkSandbox, withDestinationURL: sentinelDir)
        XCTAssertTrue(StorageManager.isSymbolicLink(atPath: symlinkSandbox.path))
        XCTAssertThrowsError(try manager.removeSandbox(runID: "run-symlink-escape")) { error in
            guard case StorageSecurityError.symlinkTargetNotAllowed = error else {
                XCTFail("期望抛出 symlinkTargetNotAllowed，实际得到: \(error)")
                return
            }
        }
        XCTAssertTrue(fm.fileExists(atPath: sentinelFile.path), "符号链接指向的外部哨兵目录绝不能被删除")

        // 4. 合法沙箱目录仍可正常删除
        let validSandbox = paths.sandboxesURL.appendingPathComponent("run-valid-cleanup", isDirectory: true)
        try fm.createDirectory(at: validSandbox, withIntermediateDirectories: true)
        try Data("temp".utf8).write(to: validSandbox.appendingPathComponent("tmp.dat"))
        try manager.removeSandbox(runID: "run-valid-cleanup")
        XCTAssertFalse(fm.fileExists(atPath: validSandbox.path))
    }

    func testLoadRunManifestFiltersInvalidRunIDsAndReportsDroppedEntries() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerManifestFilterTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let manager = StorageManager(paths: paths)

        manager.saveRunManifest(
            RunnerRunManifest(
                enabledRepositories: ["acme/demo"],
                activeEntries: [
                    RunnerRunManifestEntry(runID: "run-valid-1", repositoryFullName: "acme/demo", runnerName: "r1", processGroupID: 1001),
                    RunnerRunManifestEntry(runID: "../outside", repositoryFullName: "acme/demo", runnerName: "r2", processGroupID: 1002),
                    RunnerRunManifestEntry(runID: "a/b", repositoryFullName: "acme/demo", runnerName: "r3", processGroupID: 1003),
                    RunnerRunManifestEntry(runID: "", repositoryFullName: "acme/demo", runnerName: "r4", processGroupID: 1004)
                ]
            )
        )

        let loaded = try XCTUnwrap(manager.loadRunManifestWithDroppedCount())
        XCTAssertEqual(loaded.manifest.activeEntries.map(\.runID), ["run-valid-1"])
        XCTAssertEqual(loaded.droppedInvalidRunIDs, ["../outside", "a/b", ""])

        let sanitized = try XCTUnwrap(manager.loadRunManifest())
        XCTAssertEqual(sanitized.activeEntries.map(\.runID), ["run-valid-1"])
    }

    func testDirectorySizeAndBreakdownSupportCooperativeCancellation() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerStorageCancelTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let sandbox = paths.sandboxesURL.appendingPathComponent("run-cancel-1", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        try Data(repeating: 0x55, count: 4096).write(to: sandbox.appendingPathComponent("a.bin"))

        let manager = StorageManager(paths: paths)
        XCTAssertEqual(manager.directorySize(at: sandbox, shouldCancel: { true }), 0)

        let cancelledBreakdown = manager.computeStorageBreakdown(activeRunIDs: [], shouldCancel: { true })
        XCTAssertEqual(cancelledBreakdown.totalBytes, 0)
        XCTAssertTrue(cancelledBreakdown.sandboxes.isEmpty)
    }

    func testReclaimByPolicyDoesNotDoubleSubtractPrunedBinaries() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerStorageDoubleSubTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fm = FileManager.default
        let now = Date()

        // 构造 3 个版本二进制目录，按保留 2 个版本会淘汰 2.319.0
        for version in ["2.319.0", "2.320.0", "2.321.0"] {
            let dir = paths.binariesURL.appendingPathComponent("actions-runner-\(version)-arm64", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(repeating: 0x01, count: 16_384).write(to: dir.appendingPathComponent("runner.bin"))
        }

        func makeSandbox(_ id: String, bytes: Int, daysAgo: Double) throws -> URL {
            let url = paths.sandboxesURL.appendingPathComponent(id, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(repeating: 0x02, count: bytes).write(to: url.appendingPathComponent("blob.bin"))
            try fm.setAttributes(
                [.modificationDate: now.addingTimeInterval(-daysAgo * 86_400)],
                ofItemAtPath: url.path
            )
            return url
        }

        let olderSandbox = try makeSandbox("run-older", bytes: 8192, daysAgo: 2)
        let newerSandbox = try makeSandbox("run-newer", bytes: 8192, daysAgo: 1)
        let activeSandbox = try makeSandbox("run-active", bytes: 4096, daysAgo: 3)

        let manager = StorageManager(paths: paths)
        let bin2320Size = manager.directorySize(at: paths.binariesURL.appendingPathComponent("actions-runner-2.320.0-arm64"))
        let bin2321Size = manager.directorySize(at: paths.binariesURL.appendingPathComponent("actions-runner-2.321.0-arm64"))
        let newerSize = manager.directorySize(at: newerSandbox)
        let activeSize = manager.directorySize(at: activeSandbox)

        // 预算刚好容纳 2 个保留二进制 + active + newer，淘汰旧二进制后仍需按 LRU 淘汰 older
        let budget = bin2320Size + bin2321Size + activeSize + newerSize
        let result = manager.reclaimByPolicy(
            activeRunIDs: ["run-active"],
            maxBudgetBytes: budget,
            retentionDays: 7,
            currentBinaryDirectoryName: "actions-runner-2.321.0-arm64",
            retainedBinaryVersions: 2,
            now: now
        )

        XCTAssertEqual(result.removedBinaryVersions, ["actions-runner-2.319.0-arm64"])
        XCTAssertEqual(result.removedSandboxIDs, ["run-older"])
        XCTAssertFalse(fm.fileExists(atPath: olderSandbox.path))
        XCTAssertTrue(fm.fileExists(atPath: newerSandbox.path))
        XCTAssertTrue(fm.fileExists(atPath: activeSandbox.path))
    }

    func testFormatBytesBoundaryConsistencyAndThreadSafety() async {
        let referenceFormatter = ByteCountFormatter()
        referenceFormatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        referenceFormatter.countStyle = .file
        let samples: [Int64] = [0, 1, 512, 1024, 1_048_576, 1_073_741_824]
        for value in samples {
            let expected = referenceFormatter.string(fromByteCount: value)
            XCTAssertEqual(StorageManager.formatBytes(value), expected)
        }

        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<16 {
                group.addTask {
                    for iter in 0..<100 {
                        let bytes = Int64((worker * 100 + iter) * 1024)
                        let formatted = StorageManager.formatBytes(bytes)
                        XCTAssertFalse(formatted.isEmpty)
                    }
                }
            }
        }
    }

    func testSessionLogWriterBatchFinishSessionAndSecurityGuards() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerLogWriterTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fm = FileManager.default
        let writer = SessionLogWriter(logsDirectoryURL: paths.logsURL)
        let now = Date()

        let batch: [(timestamp: Date, level: LogLevel, source: String, message: String)] = (1...5).map { idx in
            (timestamp: now, level: .runner, source: "acme/demo", message: "batch-line-\(idx)")
        }
        writer.appendBatch(runID: "run-batch-1", entries: batch)
        writer.finishSession(runID: "run-batch-1")
        await writer.flush()

        let logURL = try writer.logFileURL(for: "run-batch-1")
        let content = try String(contentsOf: logURL, encoding: .utf8)
        for idx in 1...5 {
            XCTAssertTrue(content.contains("batch-line-\(idx)"))
        }

        // 非法 runID 与符号链接日志文件不得越界写入
        let outsideFile = tempBase.appendingPathComponent("outside.log")
        try Data("orig\n".utf8).write(to: outsideFile)
        let symlinkLog = paths.logsURL.appendingPathComponent("run-symlink-log.log")
        try fm.createSymbolicLink(at: symlinkLog, withDestinationURL: outsideFile)

        writer.appendBatch(runID: "../escaped", entries: batch)
        writer.appendBatch(runID: "run-symlink-log", entries: batch)
        await writer.flush()

        let outsideAfter = try String(contentsOf: outsideFile, encoding: .utf8)
        XCTAssertEqual(outsideAfter, "orig\n")
        XCTAssertFalse(fm.fileExists(atPath: tempBase.appendingPathComponent("escaped.log").path))
    }
}
