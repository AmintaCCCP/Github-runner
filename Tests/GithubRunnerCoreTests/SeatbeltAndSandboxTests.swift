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
        XCTAssertEqual(env["HOME"], layout.homeURL.path)
        XCTAssertEqual(env["TMPDIR"], layout.tmpURL.path)
        XCTAssertEqual(env["TEMP"], layout.tmpURL.path)
        XCTAssertEqual(env["TMP"], layout.tmpURL.path)
        XCTAssertEqual(env["RUNNER_TEMP"], layout.tmpURL.path)
        XCTAssertEqual(env["RUNNER_TOOL_CACHE"], layout.runnerToolCacheURL.path)
        XCTAssertEqual(env["SWIFTPM_CACHE_PATH"], layout.swiftPMCacheURL.path)
        XCTAssertEqual(env["CLANG_MODULE_CACHE_PATH"], layout.clangModuleCacheURL.path)
        XCTAssertEqual(env["DERIVED_DATA_PATH"], layout.derivedDataURL.path)
        XCTAssertEqual(env["ACTIONS_RUNNER_EPHEMERAL_SANDBOX"], layout.rootURL.path)
    }

    func testSandboxEnvironmentIsolatesHomeTmpCachesAndPreservesUserToolchainPath() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerHomeIsolationTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let fm = FileManager.default
        let fakeRealHome = tempBase.appendingPathComponent("real-user-home", isDirectory: true)
        let fakeRealCargoBin = fakeRealHome.appendingPathComponent(".cargo/bin", isDirectory: true)
        try fm.createDirectory(at: fakeRealCargoBin, withIntermediateDirectories: true)

        let sandboxesBase = tempBase.appendingPathComponent("sandboxes", isDirectory: true)
        let builder = SandboxEnvironmentBuilder()
        let layout = try builder.createSandbox(under: sandboxesBase, runID: "run-isolated-99")

        let env = builder.buildEnvironment(
            for: layout,
            baseEnvironment: [
                "HOME": fakeRealHome.path,
                "TMPDIR": "/var/folders/ab/cdef123456/T/",
                "TEMP": "/var/folders/ab/cdef123456/T/",
                "TMP": "/var/folders/ab/cdef123456/T/",
                "PATH": "/usr/bin:/bin"
            ]
        )

        let rootPrefix = layout.rootURL.path + "/"
        let redirectedVars: [(String, URL)] = [
            ("HOME", layout.homeURL),
            ("TMPDIR", layout.tmpURL),
            ("TEMP", layout.tmpURL),
            ("TMP", layout.tmpURL),
            ("RUNNER_TEMP", layout.tmpURL),
            ("RUNNER_TOOL_CACHE", layout.runnerToolCacheURL),
            ("AGENT_TOOLSDIRECTORY", layout.runnerToolCacheURL),
            ("XDG_CACHE_HOME", layout.xdgCacheHomeURL),
            ("XDG_DATA_HOME", layout.xdgDataHomeURL),
            ("XDG_CONFIG_HOME", layout.xdgConfigHomeURL),
            ("PNPM_HOME", layout.pnpmHomeURL),
            ("npm_config_cache", layout.npmCacheURL),
            ("CARGO_HOME", layout.cargoHomeURL),
            ("RUSTUP_HOME", layout.rustupHomeURL)
        ]

        for (key, expectedURL) in redirectedVars {
            let value = env[key]
            XCTAssertEqual(value, expectedURL.path, "Expected \(key) to be isolated to \(expectedURL.path)")
            XCTAssertTrue(
                expectedURL.path.hasPrefix(rootPrefix),
                "Expected \(key) path (\(expectedURL.path)) to live inside sandbox root (\(layout.rootURL.path))"
            )
            XCTAssertFalse(
                expectedURL.path.hasPrefix(fakeRealHome.path),
                "Expected \(key) not to point to real user home"
            )
            var isDir: ObjCBool = false
            XCTAssertTrue(
                fm.fileExists(atPath: expectedURL.path, isDirectory: &isDir) && isDir.boolValue,
                "Expected directory for \(key) to be created on disk at \(expectedURL.path)"
            )
        }

        // Verify PATH puts sandbox tool bins first while preserving existing PATH and user ~/.cargo/bin
        let pathEntries = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        XCTAssertEqual(pathEntries.first, layout.pnpmHomeURL.path)
        XCTAssertTrue(pathEntries.contains(layout.cargoHomeURL.appendingPathComponent("bin").path))
        XCTAssertTrue(pathEntries.contains("/usr/bin"))
        XCTAssertTrue(pathEntries.contains("/bin"))
        XCTAssertTrue(pathEntries.contains(fakeRealCargoBin.path))
    }

    func testSeatbeltProfileAllowsWriteUnderPerRunSandboxCoveringHomeAndTmp() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerSeatbeltWriteTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let sandboxBuilder = SandboxEnvironmentBuilder()
        let layout = try sandboxBuilder.createSandbox(under: tempBase, runID: "run-sb-7")
        let runnerDir = tempBase.appendingPathComponent("binaries/v2", isDirectory: true)

        let seatbeltBuilder = SeatbeltProfileBuilder()
        let profile = seatbeltBuilder.buildProfile(
            for: SeatbeltProfileConfiguration(
                sandboxRoot: layout.rootURL,
                runnerBinaryDirectory: runnerDir,
                allowNetwork: true
            )
        )

        // Default deny-write must precede allow-write block
        let denyRange = try XCTUnwrap(profile.range(of: "(deny file-write* (subpath \"/\"))"))
        let allowWriteRange = try XCTUnwrap(profile.range(of: "(allow file-write*"))
        XCTAssertLessThan(denyRange.lowerBound, allowWriteRange.lowerBound)

        let allowWriteEnd = try XCTUnwrap(profile[allowWriteRange.upperBound...].range(of: "\n)\n"))
        let allowWriteBlock = String(profile[allowWriteRange.lowerBound..<allowWriteEnd.upperBound])
        let escapedRoot = seatbeltBuilder.escapeSchemeString(layout.rootURL.standardizedFileURL.path)
        XCTAssertTrue(
            allowWriteBlock.contains("(subpath \"\(escapedRoot)\")"),
            "Seatbelt file-write* block must allow writes under <runRoot> (covering <runRoot>/home and <runRoot>/tmp)"
        )
        XCTAssertTrue(
            layout.homeURL.standardizedFileURL.path.hasPrefix(layout.rootURL.standardizedFileURL.path + "/")
        )
        XCTAssertTrue(
            layout.tmpURL.standardizedFileURL.path.hasPrefix(layout.rootURL.standardizedFileURL.path + "/")
        )
        XCTAssertTrue(
            allowWriteBlock.contains("(regex #\"^/private/var/folders/[^/]+/[^/]+/T(/|$)\")"),
            "Seatbelt file-write* block must allow Darwin per-user temp dir (/private/var/folders/.../T)"
        )
        XCTAssertTrue(
            allowWriteBlock.contains("(regex #\"^/private/var/folders/[^/]+/[^/]+/C(/|$)\")"),
            "Seatbelt file-write* block must allow Darwin per-user cache dir (/private/var/folders/.../C)"
        )
        XCTAssertFalse(
            allowWriteBlock.contains("xcrun_db"),
            "Narrow xcrun_db-only regex should be replaced by full Darwin T/C rules"
        )
        XCTAssertTrue(
            allowWriteBlock.contains("(subpath \"/private/tmp\")"),
            "Seatbelt file-write* block must allow /private/tmp for build tools that ignore TMPDIR"
        )
        XCTAssertTrue(
            allowWriteBlock.contains("(subpath \"/private/var/tmp\")"),
            "Seatbelt file-write* block must allow /private/var/tmp for hdiutil and tools using /var/tmp"
        )
        XCTAssertTrue(
            allowWriteBlock.contains("(regex #\"^/dev/r?disk\")"),
            "Seatbelt file-write* block must allow /dev/disk* and /dev/rdisk* for hdiutil create / newfs_hfs"
        )
        XCTAssertTrue(
            allowWriteBlock.contains("(literal \"/dev/ptmx\")"),
            "Seatbelt file-write* block must allow /dev/ptmx for PTY allocation"
        )
        XCTAssertTrue(
            allowWriteBlock.contains("(regex #\"^/dev/ttys\")"),
            "Seatbelt file-write* block must allow /dev/ttys* for PTY devices"
        )
        XCTAssertTrue(
            allowWriteBlock.contains("(subpath \"/Volumes\")"),
            "Seatbelt file-write* block must allow /Volumes for hdiutil DMG mount customization"
        )

        // System and Homebrew toolchain reads must remain intact
        for readPath in ["/System", "/usr", "/Library", "/Applications", "/opt/homebrew", "/usr/local"] {
            XCTAssertTrue(profile.contains("(subpath \"\(readPath)\")"), "Missing read path \(readPath)")
        }

        // Verify /Users/<user> and system/toolchain directories remain strictly write-protected
        let userHomeProfile = seatbeltBuilder.buildProfile(
            for: SeatbeltProfileConfiguration(
                sandboxRoot: URL(fileURLWithPath: "/Users/dev/Library/Caches/GithubRunner/Sandboxes/run-1"),
                runnerBinaryDirectory: URL(fileURLWithPath: "/Users/dev/Library/Caches/GithubRunner/Binaries/v2"),
                allowNetwork: true
            )
        )
        let userAllowWriteStart = try XCTUnwrap(userHomeProfile.range(of: "(allow file-write*"))
        let userAllowWriteEnd = try XCTUnwrap(userHomeProfile[userAllowWriteStart.upperBound...].range(of: "\n)\n"))
        let userAllowWriteSection = String(userHomeProfile[userAllowWriteStart.lowerBound..<userAllowWriteEnd.upperBound])

        let protectedWritePaths = [
            "/Users/dev",
            "/Users",
            "/Applications",
            "/System",
            "/usr",
            "/Library",
            "/opt/homebrew"
        ]
        for protectedPath in protectedWritePaths {
            XCTAssertFalse(
                userAllowWriteSection.contains("(subpath \"\(protectedPath)\")"),
                "Seatbelt file-write* must keep \(protectedPath) write-protected"
            )
        }
        XCTAssertTrue(
            userAllowWriteSection.contains("(subpath \"/Users/dev/Library/Caches/GithubRunner/Sandboxes/run-1\")"),
            "Seatbelt file-write* must allow only the per-run sandbox under /Users/dev"
        )
    }

    func testSandboxEnvironmentAndSeatbeltHandlePathsWithSpacesSafely() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerSpaceTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let spacedBase = tempBase
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("GithubRunner", isDirectory: true)
        let sandboxesBase = spacedBase.appendingPathComponent("Sandboxes", isDirectory: true)
        let runnerDir = spacedBase.appendingPathComponent("Binaries/actions-runner-2.321.0", isDirectory: true)
        try FileManager.default.createDirectory(at: runnerDir, withIntermediateDirectories: true)

        let sandboxBuilder = SandboxEnvironmentBuilder()
        let layout = try sandboxBuilder.createSandbox(under: sandboxesBase, runID: "run-space-1")

        XCTAssertTrue(layout.rootURL.path.contains("Application Support"))
        for dir in layout.allDirectories {
            var isDir: ObjCBool = false
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue,
                "Expected spaced sandbox directory to exist at \(dir.path)"
            )
        }

        let env = sandboxBuilder.buildEnvironment(
            for: layout,
            baseEnvironment: ["PATH": "/usr/bin:/bin", "HOME": "/Users/dev"]
        )

        let expectedVars: [(String, String)] = [
            ("HOME", layout.homeURL.path),
            ("TMPDIR", layout.tmpURL.path),
            ("TEMP", layout.tmpURL.path),
            ("TMP", layout.tmpURL.path),
            ("RUNNER_TEMP", layout.tmpURL.path),
            ("RUNNER_TOOL_CACHE", layout.runnerToolCacheURL.path),
            ("AGENT_TOOLSDIRECTORY", layout.runnerToolCacheURL.path),
            ("XDG_CACHE_HOME", layout.xdgCacheHomeURL.path),
            ("XDG_DATA_HOME", layout.xdgDataHomeURL.path),
            ("XDG_CONFIG_HOME", layout.xdgConfigHomeURL.path),
            ("PNPM_HOME", layout.pnpmHomeURL.path),
            ("npm_config_cache", layout.npmCacheURL.path),
            ("CARGO_HOME", layout.cargoHomeURL.path),
            ("RUSTUP_HOME", layout.rustupHomeURL.path),
            ("SWIFTPM_CACHE_PATH", layout.swiftPMCacheURL.path),
            ("CLANG_MODULE_CACHE_PATH", layout.clangModuleCacheURL.path),
            ("DERIVED_DATA_PATH", layout.derivedDataURL.path),
            ("ACTIONS_RUNNER_EPHEMERAL_SANDBOX", layout.rootURL.path)
        ]

        for (key, expected) in expectedVars {
            XCTAssertEqual(env[key], expected, "\(key) must preserve full path containing spaces")
            XCTAssertTrue(expected.contains("Application Support"))
            XCTAssertFalse(expected.hasPrefix("\"") || expected.hasSuffix("\""), "\(key) must not embed literal quotes")
        }

        let pathEntries = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        XCTAssertTrue(pathEntries.contains(layout.pnpmHomeURL.path))
        XCTAssertTrue(pathEntries.contains(layout.cargoHomeURL.appendingPathComponent("bin").path))

        let seatbeltBuilder = SeatbeltProfileBuilder()
        let profile = seatbeltBuilder.buildProfile(
            for: SeatbeltProfileConfiguration(
                sandboxRoot: layout.rootURL,
                runnerBinaryDirectory: runnerDir,
                allowNetwork: true
            )
        )

        let expectedSandboxRule = "(subpath \"\(layout.rootURL.standardizedFileURL.path)\")"
        let expectedRunnerRule = "(subpath \"\(runnerDir.standardizedFileURL.path)\")"
        XCTAssertTrue(profile.contains(expectedRunnerRule), "Seatbelt profile must preserve full spaced runner path")
        XCTAssertFalse(profile.contains("\\ "), "Seatbelt Scheme strings must not backslash-escape spaces")

        let allowWriteRange = try XCTUnwrap(profile.range(of: "(allow file-write*"))
        let allowWriteBlock = String(profile[allowWriteRange.lowerBound...])
        XCTAssertTrue(
            allowWriteBlock.contains(expectedSandboxRule),
            "Seatbelt file-write* block must preserve full spaced sandbox path"
        )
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
