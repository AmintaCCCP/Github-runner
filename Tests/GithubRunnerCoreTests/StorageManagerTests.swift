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
        XCTAssertEqual(before.runnerBinariesBytes, 200)
        XCTAssertEqual(before.activeSandboxesBytes, 300)
        XCTAssertEqual(before.reclaimableSandboxesBytes, 500)
        XCTAssertEqual(before.logsBytes, 100)
        XCTAssertEqual(before.totalBytes, 1100)

        let cleanup = manager.cleanupInactiveSandboxes(activeRunIDs: activeIDs, clearLogs: false)
        XCTAssertEqual(cleanup.removedSandboxIDs, ["run-old-2"])
        XCTAssertEqual(cleanup.skippedActiveSandboxIDs, ["run-active-1"])
        XCTAssertEqual(cleanup.reclaimedBytes, 500)
        XCTAssertTrue(cleanup.errors.isEmpty)

        // Active sandbox still exists; old sandbox is gone
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeSandbox.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldSandbox.path))

        let after = manager.computeStorageBreakdown(activeRunIDs: activeIDs)
        XCTAssertEqual(after.reclaimableSandboxesBytes, 0)
        XCTAssertEqual(after.activeSandboxesBytes, 300)
        XCTAssertEqual(after.runnerBinariesBytes, 200)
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
}
