import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import GithubRunnerCore

final class SeatbeltAndSandboxTests: XCTestCase {
    func testSeatbeltProfileRestrictsWritesToSandboxAndEscapesPaths() throws {
        let builder = SeatbeltProfileBuilder()
        let sandbox = URL(fileURLWithPath: "/Users/dev/Library/Caches/GithubRunner/Sandboxes/run \"1\"")
        let runnerDir = URL(fileURLWithPath: "/Users/dev/Library/Caches/GithubRunner/Binaries/v2")
        let hostHome = URL(fileURLWithPath: "/Users/dev", isDirectory: true)

        let profile = builder.buildProfile(
            for: SeatbeltProfileConfiguration(
                sandboxRoot: sandbox,
                runnerBinaryDirectory: runnerDir,
                hostHomeDirectory: hostHome,
                allowNetwork: true,
                extraReadPaths: ["/opt/custom-sdk"],
                extraWritePaths: ["/tmp/custom-out"]
            )
        )

        XCTAssertTrue(profile.contains("(version 1)"))
        XCTAssertTrue(profile.contains("(allow default)"))
        XCTAssertFalse(
            profile.contains("(deny file-write* (subpath \"/\"))"),
            "Permissive blacklist Seatbelt profile must not deny all writes under /"
        )

        let denyWriteStart = try XCTUnwrap(profile.range(of: "(deny file-write*"))
        let denyWriteEnd = try XCTUnwrap(profile[denyWriteStart.upperBound...].range(of: "\n)\n"))
        let denyWriteBlock = String(profile[denyWriteStart.lowerBound..<denyWriteEnd.upperBound])

        let expectedDeniedPaths = [
            "/Users/dev/.ssh",
            "/Users/dev/.gnupg",
            "/Users/dev/.aws",
            "/Users/dev/.kube",
            "/Users/dev/Desktop",
            "/Users/dev/Documents",
            "/Users/dev/Downloads",
            "/Users/dev/Pictures",
            "/Users/dev/Movies",
            "/Users/dev/Music",
            "/System",
            "/usr",
            "/bin",
            "/sbin",
            "/Applications"
        ]
        for deniedPath in expectedDeniedPaths {
            XCTAssertTrue(
                denyWriteBlock.contains("(subpath \"\(deniedPath)\")"),
                "Seatbelt deny file-write* block must protect \(deniedPath)"
            )
        }

        let allowWriteStart = try XCTUnwrap(profile.range(of: "(allow file-write*"))
        XCTAssertLessThan(
            denyWriteStart.lowerBound,
            allowWriteStart.lowerBound,
            "(allow file-write* ...) must appear after (deny file-write* ...) for last-match-wins precedence"
        )
        let allowWriteEnd = try XCTUnwrap(profile[allowWriteStart.upperBound...].range(of: "\n)\n"))
        let allowWriteBlock = String(profile[allowWriteStart.lowerBound..<allowWriteEnd.upperBound])

        XCTAssertTrue(allowWriteBlock.contains("run \\\"1\\\""))
        XCTAssertTrue(allowWriteBlock.contains("(subpath \"/tmp/custom-out\")"))
        XCTAssertTrue(profile.contains("(subpath \"/opt/custom-sdk\")"))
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

        // Verify PATH puts sandbox shims and tool bins first while preserving existing PATH and user ~/.cargo/bin
        let pathEntries = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        XCTAssertEqual(pathEntries.first, layout.binURL.path)
        XCTAssertTrue(pathEntries.contains(layout.pnpmHomeURL.path))
        XCTAssertTrue(pathEntries.contains(layout.cargoHomeURL.appendingPathComponent("bin").path))
        XCTAssertTrue(pathEntries.contains("/usr/bin"))
        XCTAssertTrue(pathEntries.contains("/bin"))
        XCTAssertTrue(pathEntries.contains(fakeRealCargoBin.path))
        let binIndex = try XCTUnwrap(pathEntries.firstIndex(of: layout.binURL.path))
        let usrBinIndex = try XCTUnwrap(pathEntries.firstIndex(of: "/usr/bin"))
        XCTAssertLessThan(binIndex, usrBinIndex, "Expected sandbox bin directory to precede /usr/bin on PATH")

        let hdiutilShimURL = layout.binURL.appendingPathComponent("hdiutil")
        XCTAssertTrue(fm.fileExists(atPath: hdiutilShimURL.path), "Expected hdiutil shim to exist at \(hdiutilShimURL.path)")
        XCTAssertTrue(fm.isExecutableFile(atPath: hdiutilShimURL.path), "Expected hdiutil shim to be executable")
    }

    func testHdiutilShimBehaviorAcrossPassThroughRetryForceAndNonBusyErrors() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerHdiutilShimTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let fm = FileManager.default
        let sandboxesBase = tempBase.appendingPathComponent("sandboxes", isDirectory: true)
        let sandboxBuilder = SandboxEnvironmentBuilder()
        let layout = try sandboxBuilder.createSandbox(under: sandboxesBase, runID: "run-hdiutil-shim")
        let shimURL = layout.binURL.appendingPathComponent("hdiutil")
        XCTAssertTrue(fm.fileExists(atPath: shimURL.path))
        XCTAssertTrue(fm.isExecutableFile(atPath: shimURL.path))

        let baseEnv = sandboxBuilder.buildEnvironment(
            for: layout,
            baseEnvironment: ["PATH": "/usr/bin:/bin", "HOME": tempBase.path]
        )
        let pathEntries = (baseEnv["PATH"] ?? "").split(separator: ":").map(String.init)
        XCTAssertEqual(pathEntries.first, layout.binURL.path)
        let usrBinIndex = try XCTUnwrap(pathEntries.firstIndex(of: "/usr/bin"))
        XCTAssertLessThan(0, usrBinIndex)

        let fakeHdiutilURL = tempBase.appendingPathComponent("fake-hdiutil.sh")
        let fakeScript = """
        #!/bin/sh
        count_file="$FAKE_COUNT_FILE"
        log_file="$FAKE_LOG_FILE"
        count=0
        if [ -f "$count_file" ]; then
          count="$(cat "$count_file")"
        fi
        count=$((count + 1))
        printf '%s\\n' "$count" > "$count_file"
        printf 'CALL %s:' "$count" >> "$log_file"
        for a in "$@"; do
          printf ' [%s]' "$a" >> "$log_file"
        done
        printf '\\n' >> "$log_file"

        has_force=0
        for a in "$@"; do
          if [ "$a" = "-force" ]; then
            has_force=1
          fi
        done

        case "$FAKE_MODE" in
          passthrough)
            printf 'passthrough-stdout\\n'
            printf 'passthrough-stderr\\n' >&2
            exit 0
            ;;
          detach-ok)
            printf '"disk5" ejected.\\n'
            exit 0
            ;;
          detach-busy-once)
            if [ "$count" -eq 1 ]; then
              printf 'hdiutil: couldn'\\''t unmount "disk5" - Resource busy\\n' >&2
              exit 16
            fi
            printf '"disk5" ejected.\\n'
            exit 0
            ;;
          detach-busy-twice-then-force)
            if [ "$has_force" -eq 1 ]; then
              printf '"disk5" force ejected.\\n'
              exit 0
            fi
            printf 'hdiutil: couldn'\\''t unmount "disk5" - Resource busy\\n' >&2
            exit 16
            ;;
          detach-non-busy-error)
            printf 'hdiutil: detach failed - No such file or directory\\n' >&2
            exit 1
            ;;
          detach-already-forced-busy)
            printf 'hdiutil: couldn'\\''t unmount "disk5" - Resource busy\\n' >&2
            exit 16
            ;;
          *)
            printf 'unexpected mode\\n' >&2
            exit 99
            ;;
        esac
        """
        try Data((fakeScript + "\n").utf8).write(to: fakeHdiutilURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHdiutilURL.path)

        let runner = FoundationProcessRunner()

        func runShimScenario(
            name: String,
            mode: String,
            arguments: [String]
        ) async throws -> (result: ProcessExecutionResult, calls: [String]) {
            let scenarioDir = tempBase.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: scenarioDir, withIntermediateDirectories: true)
            let countFile = scenarioDir.appendingPathComponent("count.txt")
            let logFile = scenarioDir.appendingPathComponent("calls.log")

            var env = baseEnv
            env["GITHUB_RUNNER_REAL_HDIUTIL"] = fakeHdiutilURL.path
            env["FAKE_MODE"] = mode
            env["FAKE_COUNT_FILE"] = countFile.path
            env["FAKE_LOG_FILE"] = logFile.path

            let result = try await runner.run(
                executablePath: shimURL.path,
                arguments: arguments,
                workingDirectory: layout.workURL,
                environment: env
            )
            let logText = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
            let calls = logText
                .split(whereSeparator: \.isNewline)
                .map(String.init)
            return (result, calls)
        }

        // 1. Non-detach subcommands pass through directly
        let passthrough = try await runShimScenario(
            name: "passthrough",
            mode: "passthrough",
            arguments: ["create", "-volname", "Papr App", "out.dmg"]
        )
        XCTAssertEqual(passthrough.result.exitCode, 0)
        XCTAssertEqual(passthrough.result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "passthrough-stdout")
        XCTAssertEqual(passthrough.result.stderr.trimmingCharacters(in: .whitespacesAndNewlines), "passthrough-stderr")
        XCTAssertEqual(passthrough.calls, ["CALL 1: [create] [-volname] [Papr App] [out.dmg]"])

        // 2. detach returning 0 exits immediately without retrying or adding -force
        let detachOK = try await runShimScenario(
            name: "detach-ok",
            mode: "detach-ok",
            arguments: ["detach", "/Volumes/Papr"]
        )
        XCTAssertEqual(detachOK.result.exitCode, 0)
        XCTAssertTrue(detachOK.result.stdout.contains("ejected"))
        XCTAssertEqual(detachOK.calls, ["CALL 1: [detach] [/Volumes/Papr]"])

        // 3. detach failing once with Resource busy (exit 16) retries and succeeds without -force
        let busyOnce = try await runShimScenario(
            name: "detach-busy-once",
            mode: "detach-busy-once",
            arguments: ["detach", "/Volumes/Papr"]
        )
        XCTAssertEqual(busyOnce.result.exitCode, 0)
        XCTAssertTrue(busyOnce.result.stdout.contains("ejected"))
        XCTAssertTrue(busyOnce.result.stderr.contains("Resource busy"))
        XCTAssertEqual(busyOnce.calls, [
            "CALL 1: [detach] [/Volumes/Papr]",
            "CALL 2: [detach] [/Volumes/Papr]"
        ])

        // 4. detach failing twice with Resource busy (exit 16) falls back to -force and succeeds
        let busyTwice = try await runShimScenario(
            name: "detach-busy-twice",
            mode: "detach-busy-twice-then-force",
            arguments: ["detach", "/Volumes/Papr"]
        )
        XCTAssertEqual(busyTwice.result.exitCode, 0)
        XCTAssertTrue(busyTwice.result.stdout.contains("force ejected"))
        XCTAssertTrue(busyTwice.result.stderr.contains("Resource busy"))
        XCTAssertEqual(busyTwice.calls, [
            "CALL 1: [detach] [/Volumes/Papr]",
            "CALL 2: [detach] [/Volumes/Papr]",
            "CALL 3: [detach] [/Volumes/Papr] [-force]"
        ])

        // 5. detach failing with a non-busy error does not retry or add -force
        let nonBusy = try await runShimScenario(
            name: "detach-non-busy",
            mode: "detach-non-busy-error",
            arguments: ["detach", "/Volumes/Missing"]
        )
        XCTAssertEqual(nonBusy.result.exitCode, 1)
        XCTAssertTrue(nonBusy.result.stderr.contains("No such file"))
        XCTAssertEqual(nonBusy.calls, ["CALL 1: [detach] [/Volumes/Missing]"])

        // 6. detach already containing -force does not retry
        let alreadyForced = try await runShimScenario(
            name: "detach-already-forced",
            mode: "detach-already-forced-busy",
            arguments: ["detach", "/Volumes/Papr", "-force"]
        )
        XCTAssertEqual(alreadyForced.result.exitCode, 16)
        XCTAssertEqual(alreadyForced.calls, ["CALL 1: [detach] [/Volumes/Papr] [-force]"])
    }

    func testSeatbeltProfileAllowsWriteUnderPerRunSandboxCoveringHomeAndTmp() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerSeatbeltWriteTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let fm = FileManager.default
        let realHostHome = tempBase.appendingPathComponent("real-host-home", isDirectory: true)
        let symlinkHostHome = tempBase.appendingPathComponent("symlink-host-home", isDirectory: true)
        try fm.createDirectory(at: realHostHome, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: symlinkHostHome, withDestinationURL: realHostHome)

        let sandboxBuilder = SandboxEnvironmentBuilder()
        let layout = try sandboxBuilder.createSandbox(under: tempBase, runID: "run-sb-7")
        let runnerDir = tempBase.appendingPathComponent("binaries/v2", isDirectory: true)

        let seatbeltBuilder = SeatbeltProfileBuilder()
        let profile = seatbeltBuilder.buildProfile(
            for: SeatbeltProfileConfiguration(
                sandboxRoot: layout.rootURL,
                runnerBinaryDirectory: runnerDir,
                hostHomeDirectory: symlinkHostHome,
                allowNetwork: true,
                extraWritePaths: ["/tmp/extra-build-out"]
            )
        )

        XCTAssertTrue(profile.contains("(allow default)"))
        XCTAssertFalse(
            profile.contains("(deny file-write* (subpath \"/\"))"),
            "Permissive blacklist profile must not contain global deny file-write* on /"
        )

        // Deny block for sensitive host directories and core OS paths must precede allow-write block
        let denyRange = try XCTUnwrap(profile.range(of: "(deny file-write*"))
        let denyEnd = try XCTUnwrap(profile[denyRange.upperBound...].range(of: "\n)\n"))
        let denyWriteBlock = String(profile[denyRange.lowerBound..<denyEnd.upperBound])

        let allowWriteRange = try XCTUnwrap(profile.range(of: "(allow file-write*"))
        XCTAssertLessThan(denyRange.lowerBound, allowWriteRange.lowerBound)

        let allowWriteEnd = try XCTUnwrap(profile[allowWriteRange.upperBound...].range(of: "\n)\n"))
        let allowWriteBlock = String(profile[allowWriteRange.lowerBound..<allowWriteEnd.upperBound])

        // Both standardized symlink path and resolved target path must be denied for sensitive host dirs
        let standardizedSymlinkHome = symlinkHostHome.standardizedFileURL.path
        let resolvedRealHome = realHostHome.resolvingSymlinksInPath().standardizedFileURL.path
        for subdirectory in SeatbeltProfileBuilder.protectedHomeSubdirectories {
            XCTAssertTrue(
                denyWriteBlock.contains("(subpath \"\(standardizedSymlinkHome)/\(subdirectory)\")"),
                "Deny block must include standardized host path for \(subdirectory)"
            )
            XCTAssertTrue(
                denyWriteBlock.contains("(subpath \"\(resolvedRealHome)/\(subdirectory)\")"),
                "Deny block must include symlink-resolved host path for \(subdirectory)"
            )
        }
        for systemDir in ["/System", "/usr", "/bin", "/sbin", "/Applications"] {
            XCTAssertTrue(
                denyWriteBlock.contains("(subpath \"\(systemDir)\")"),
                "Deny block must protect core OS directory \(systemDir)"
            )
        }

        let escapedRoot = seatbeltBuilder.escapeSchemeString(layout.rootURL.standardizedFileURL.path)
        XCTAssertTrue(
            allowWriteBlock.contains("(subpath \"\(escapedRoot)\")"),
            "Seatbelt file-write* block must allow writes under <runRoot> (covering <runRoot>/home and <runRoot>/tmp)"
        )
        XCTAssertTrue(
            allowWriteBlock.contains("(subpath \"/tmp/extra-build-out\")"),
            "Seatbelt file-write* block must include extraWritePaths after the deny block"
        )
        XCTAssertTrue(
            layout.homeURL.standardizedFileURL.path.hasPrefix(layout.rootURL.standardizedFileURL.path + "/")
        )
        XCTAssertTrue(
            layout.tmpURL.standardizedFileURL.path.hasPrefix(layout.rootURL.standardizedFileURL.path + "/")
        )

        // Old whitelist hole-punching rules should be removed now that (allow default) is used
        XCTAssertFalse(allowWriteBlock.contains("(subpath \"/private/var/folders\")"))
        XCTAssertFalse(allowWriteBlock.contains("(subpath \"/private/var/folders/\")"))
        XCTAssertFalse(allowWriteBlock.contains("(subpath \"/private/tmp\")"))
        XCTAssertFalse(allowWriteBlock.contains("(subpath \"/private/var/tmp\")"))
        XCTAssertFalse(allowWriteBlock.contains("(regex #\"^/dev/r?disk\")"))
        XCTAssertFalse(allowWriteBlock.contains("(subpath \"/Volumes\")"))

        // System and Homebrew toolchain reads must remain intact
        for readPath in ["/System", "/usr", "/Library", "/Applications", "/opt/homebrew", "/usr/local"] {
            XCTAssertTrue(profile.contains("(subpath \"\(readPath)\")"), "Missing read path \(readPath)")
        }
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

    func testSHA256HasherAsyncMatchesSyncForMultiChunkFileAndSupportsCancellation() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerSHA256AsyncTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }
        try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)

        // 构造大于 1 MiB 的多块测试载荷
        var bytes = [UInt8](repeating: 0, count: 1_600_000)
        for index in 0..<bytes.count {
            bytes[index] = UInt8((index &* 31 &+ 17) & 0xFF)
        }
        let payload = Data(bytes)
        let fileURL = tempBase.appendingPathComponent("payload.bin")
        try payload.write(to: fileURL)

        let expected = SHA256Hasher.hexDigest(of: payload)
        let syncFileDigest = try SHA256Hasher.hexDigest(ofFileAt: fileURL, chunkSize: 262_144)
        let asyncFileDigest = try await SHA256Hasher.hexDigestAsync(ofFileAt: fileURL, chunkSize: 262_144)
        XCTAssertEqual(syncFileDigest, expected)
        XCTAssertEqual(asyncFileDigest, expected)

        // 验证取消任务时能够协作式抛出 CancellationError
        let cancelledTask = Task<String, Error> {
            try Task.checkCancellation()
            return try await SHA256Hasher.hexDigestAsync(ofFileAt: fileURL, chunkSize: 65_536)
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            XCTFail("期望已取消的 hexDigestAsync 任务抛出 CancellationError")
        } catch is CancellationError {
            // 符合预期
        }
    }

    func testRunnerBinaryManagerRejectsChecksumMismatch() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerBinaryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let fakeAPI = ReleaseStubAPIClient(
            release: GitHubRelease(
                tagName: "v2.321.0",
                assets: [
                    GitHubReleaseAsset(
                        name: "actions-runner-osx-arm64-2.321.0.tar.gz",
                        browserDownloadURL: URL(string: "https://github.com/actions/runner/releases/download/v2.321.0/actions-runner-osx-arm64-2.321.0.tar.gz")!,
                        size: 17,
                        digest: "sha256:0000000000000000000000000000000000000000000000000000000000000000"
                    )
                ]
            )
        )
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

    func testSeatbeltProfileHardensReadsWritesProcessInfoAndTamperProtection() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerSeatbeltHardeningTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let hostHome = tempBase.appendingPathComponent("host-home", isDirectory: true)
        let binariesBase = tempBase.appendingPathComponent("Binaries", isDirectory: true)
        let runnerDir = binariesBase.appendingPathComponent("actions-runner-2.321.0-arm64", isDirectory: true)
        let sandboxesBase = tempBase.appendingPathComponent("Sandboxes", isDirectory: true)
        try FileManager.default.createDirectory(at: hostHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: runnerDir, withIntermediateDirectories: true)

        let layout = try SandboxEnvironmentBuilder().createSandbox(under: sandboxesBase, runID: "run-hardened")
        let builder = SeatbeltProfileBuilder()
        let profile = builder.buildProfile(
            for: SeatbeltProfileConfiguration(
                sandboxRoot: layout.rootURL,
                runnerBinaryDirectory: runnerDir,
                hostHomeDirectory: hostHome,
                allowNetwork: true
            )
        )

        // 1. 进程信息隔离
        XCTAssertTrue(profile.contains("(deny process-info*)"))
        XCTAssertTrue(profile.contains("(allow process-info* (target self))"))
        XCTAssertTrue(profile.contains("(allow process-info* (target same-sandbox))"))

        // 2. 敏感凭证读取拒绝块必须出现在 allow file-read* 之前
        let denyReadRange = try XCTUnwrap(profile.range(of: "(deny file-read*"))
        let allowReadRange = try XCTUnwrap(profile.range(of: "(allow file-read*"))
        XCTAssertLessThan(denyReadRange.lowerBound, allowReadRange.lowerBound)
        let denyReadBlock = String(profile[denyReadRange.lowerBound..<allowReadRange.lowerBound])
        let hostHomePath = hostHome.standardizedFileURL.path
        for relDir in [".ssh", ".gnupg", ".aws", ".kube", "Library/Keychains", ".config/gh", ".docker"] {
            XCTAssertTrue(denyReadBlock.contains("(subpath \"\(hostHomePath)/\(relDir)\")"), "Missing read deny for \(relDir)")
        }
        for relFile in [".netrc", ".git-credentials", ".npmrc", ".pypirc"] {
            XCTAssertTrue(denyReadBlock.contains("(literal \"\(hostHomePath)/\(relFile)\")"), "Missing read deny for \(relFile)")
        }

        // 3. 写入拒绝块必须覆盖共享二进制缓存、LaunchAgents、Shell 配置文件、Homebrew
        let denyWriteRange = try XCTUnwrap(profile.range(of: "(deny file-write*"))
        let allowWriteRange = try XCTUnwrap(profile.range(of: "(allow file-write*"))
        XCTAssertLessThan(denyWriteRange.lowerBound, allowWriteRange.lowerBound)
        let denyWriteBlock = String(profile[denyWriteRange.lowerBound..<allowWriteRange.lowerBound])
        XCTAssertTrue(denyWriteBlock.contains("(subpath \"\(runnerDir.standardizedFileURL.path)\")"))
        XCTAssertTrue(denyWriteBlock.contains("(subpath \"\(binariesBase.standardizedFileURL.path)\")"))
        XCTAssertTrue(denyWriteBlock.contains("(subpath \"\(hostHomePath)/Library/LaunchAgents\")"))
        for rc in [".zshrc", ".zshenv", ".bashrc", ".bash_profile", ".profile"] {
            XCTAssertTrue(denyWriteBlock.contains("(literal \"\(hostHomePath)/\(rc)\")"), "Missing write deny for \(rc)")
        }
        XCTAssertTrue(denyWriteBlock.contains("(subpath \"/opt/homebrew\")"))
        XCTAssertTrue(denyWriteBlock.contains("(subpath \"/usr/local\")"))

        // 4. allow file-write* 之后必须包含防篡改 deny file-write* 块
        let postAllowSegment = String(profile[allowWriteRange.upperBound...])
        let tamperDenyRange = try XCTUnwrap(postAllowSegment.range(of: "(deny file-write*"))
        let tamperBlock = String(postAllowSegment[tamperDenyRange.lowerBound...])
        let rootPath = layout.rootURL.standardizedFileURL.path
        for relFile in ["profile.sb", "runner/config.sh", "runner/run.sh", "runner/env.sh"] {
            XCTAssertTrue(tamperBlock.contains("(literal \"\(rootPath)/\(relFile)\")"), "Missing tamper deny for \(relFile)")
        }
        for relDir in ["runner/bin", "runner/externals"] {
            XCTAssertTrue(tamperBlock.contains("(subpath \"\(rootPath)/\(relDir)\")"), "Missing tamper deny for \(relDir)")
        }
    }

    func testSeatbeltProfileIsolatesAppStorageRootPreferencesAndHostDevConfigs() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerSeatbeltControlPlaneTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let hostHome = tempBase.appendingPathComponent("host-home", isDirectory: true)
        let appRoot = tempBase.appendingPathComponent("GithubRunner", isDirectory: true)
        let binariesBase = appRoot.appendingPathComponent("Binaries", isDirectory: true)
        let runnerDir = binariesBase.appendingPathComponent("actions-runner-2.321.0-arm64", isDirectory: true)
        let sandboxesBase = appRoot.appendingPathComponent("Sandboxes", isDirectory: true)
        try FileManager.default.createDirectory(at: hostHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: runnerDir, withIntermediateDirectories: true)

        let layout = try SandboxEnvironmentBuilder().createSandbox(under: sandboxesBase, runID: "run-isolated-cp")
        let builder = SeatbeltProfileBuilder()

        // 1. 验证未显式传入 appStorageRoot 时，若父目录名为 Sandboxes 会自动推导上一级目录
        let autoDerivedProfile = builder.buildProfile(
            for: SeatbeltProfileConfiguration(
                sandboxRoot: layout.rootURL,
                runnerBinaryDirectory: runnerDir,
                hostHomeDirectory: hostHome,
                allowNetwork: true
            )
        )

        // 2. 验证显式传入 appStorageRoot 的行为一致
        let explicitProfile = builder.buildProfile(
            for: SeatbeltProfileConfiguration(
                sandboxRoot: layout.rootURL,
                runnerBinaryDirectory: runnerDir,
                hostHomeDirectory: hostHome,
                allowNetwork: true,
                appStorageRoot: appRoot
            )
        )
        XCTAssertEqual(autoDerivedProfile, explicitProfile)

        let denyReadStart = try XCTUnwrap(explicitProfile.range(of: "(deny file-read*"))
        let allowReadStart = try XCTUnwrap(explicitProfile.range(of: "(allow file-read*"))
        let denyWriteStart = try XCTUnwrap(explicitProfile.range(of: "(deny file-write*"))
        let allowWriteStart = try XCTUnwrap(explicitProfile.range(of: "(allow file-write*"))

        XCTAssertLessThan(denyReadStart.lowerBound, allowReadStart.lowerBound)
        XCTAssertLessThan(allowReadStart.lowerBound, denyWriteStart.lowerBound)
        XCTAssertLessThan(denyWriteStart.lowerBound, allowWriteStart.lowerBound)

        let denyReadBlock = String(explicitProfile[denyReadStart.lowerBound..<allowReadStart.lowerBound])
        let allowReadBlock = String(explicitProfile[allowReadStart.lowerBound..<denyWriteStart.lowerBound])
        let denyWriteBlock = String(explicitProfile[denyWriteStart.lowerBound..<allowWriteStart.lowerBound])
        let allowWriteEnd = try XCTUnwrap(explicitProfile[allowWriteStart.upperBound...].range(of: "\n)\n"))
        let allowWriteBlock = String(explicitProfile[allowWriteStart.lowerBound..<allowWriteEnd.upperBound])

        let appRootPath = appRoot.standardizedFileURL.path
        let hostHomePath = hostHome.standardizedFileURL.path
        let sandboxRootPath = layout.rootURL.standardizedFileURL.path
        let runnerDirPath = runnerDir.standardizedFileURL.path

        // 应用控制面根目录必须同时被拒绝读与写（隔离 run-manifest.json、completed-jobs.json、Logs/ 与同级 Sandboxes/*）
        XCTAssertTrue(denyReadBlock.contains("(subpath \"\(appRootPath)\")"))
        XCTAssertTrue(denyWriteBlock.contains("(subpath \"\(appRootPath)\")"))

        // 利用最后匹配生效语义：仅放行当前 sandboxRoot 的读写，以及 runnerBinaryDirectory 的只读
        XCTAssertTrue(allowReadBlock.contains("(subpath \"\(sandboxRootPath)\")"))
        XCTAssertTrue(allowReadBlock.contains("(subpath \"\(runnerDirPath)\")"))
        XCTAssertTrue(allowWriteBlock.contains("(subpath \"\(sandboxRootPath)\")"))
        XCTAssertFalse(allowWriteBlock.contains("(subpath \"\(appRootPath)\")"))
        XCTAssertFalse(allowWriteBlock.contains("(subpath \"\(runnerDirPath)\")"))

        // 偏好设置目录拒绝写入但保留系统只读，本应用自身 plist 同时拒绝读写
        XCTAssertTrue(denyWriteBlock.contains("(subpath \"\(hostHomePath)/Library/Preferences\")"))
        XCTAssertFalse(denyReadBlock.contains("(subpath \"\(hostHomePath)/Library/Preferences\")"))
        XCTAssertTrue(denyReadBlock.contains("(literal \"\(hostHomePath)/Library/Preferences/com.amintacccp.github-runner.plist\")"))
        XCTAssertTrue(denyWriteBlock.contains("(literal \"\(hostHomePath)/Library/Preferences/com.amintacccp.github-runner.plist\")"))

        // 宿主机 .gitconfig 拒绝写入；新增敏感配置目录与凭证文件同时拒绝读写
        XCTAssertTrue(denyWriteBlock.contains("(literal \"\(hostHomePath)/.gitconfig\")"))
        for credDir in [".config/git", ".config/gcloud", ".azure"] {
            XCTAssertTrue(denyReadBlock.contains("(subpath \"\(hostHomePath)/\(credDir)\")"), "缺少读取拒绝规则: \(credDir)")
            XCTAssertTrue(denyWriteBlock.contains("(subpath \"\(hostHomePath)/\(credDir)\")"), "缺少写入拒绝规则: \(credDir)")
        }
        for credFile in [
            ".cargo/credentials.toml",
            ".gem/credentials",
            ".m2/settings.xml",
            ".gradle/gradle.properties"
        ] {
            XCTAssertTrue(denyReadBlock.contains("(literal \"\(hostHomePath)/\(credFile)\")"), "缺少读取拒绝规则: \(credFile)")
            XCTAssertTrue(denyWriteBlock.contains("(literal \"\(hostHomePath)/\(credFile)\")"), "缺少写入拒绝规则: \(credFile)")
        }
    }

    func testSandboxEnvironmentBuilderRejectsInvalidRunIDs() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerInvalidRunIDTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let sandboxesBase = tempBase.appendingPathComponent("Sandboxes", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxesBase, withIntermediateDirectories: true)
        let builder = SandboxEnvironmentBuilder()

        for badID in ["", ".", "..", "../escape", "nested/run", "win\\run", ".hidden", "bad\0id"] {
            XCTAssertThrowsError(try builder.createSandbox(under: sandboxesBase, runID: badID)) { error in
                guard case StorageSecurityError.invalidRunID = error else {
                    XCTFail("期望抛出 invalidRunID，实际得到: \(error)")
                    return
                }
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempBase.appendingPathComponent("escape").path))
    }

    func testSandboxEnvironmentBuilderStripsSensitiveHostVariablesWithAllowlist() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerEnvAllowlistTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let builder = SandboxEnvironmentBuilder()
        let layout = try builder.createSandbox(under: tempBase, runID: "run-env-allowlist")
        let env = builder.buildEnvironment(
            for: layout,
            baseEnvironment: [
                "HOME": "/Users/host-user",
                "LANG": "en_US.UTF-8",
                "DEVELOPER_DIR": "/Applications/Xcode.app/Contents/Developer",
                "TERM": "xterm-256color",
                "SSH_AUTH_SOCK": "/tmp/ssh-agent.sock",
                "SSH_AGENT_PID": "12345",
                "GITHUB_TOKEN": "ghp_super_secret",
                "GH_TOKEN": "gho_super_secret",
                "AWS_ACCESS_KEY_ID": "AKIAEXAMPLE",
                "AWS_SECRET_ACCESS_KEY": "aws_secret",
                "NPM_TOKEN": "npm_secret",
                "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
                "DYLD_LIBRARY_PATH": "/tmp/evil"
            ]
        )

        // 允许的白名单变量与隔离覆盖变量应存在
        XCTAssertEqual(env["LANG"], "en_US.UTF-8")
        XCTAssertEqual(env["DEVELOPER_DIR"], "/Applications/Xcode.app/Contents/Developer")
        XCTAssertEqual(env["TERM"], "xterm-256color")
        XCTAssertEqual(env["HOME"], layout.homeURL.path)
        XCTAssertEqual(env["TMPDIR"], layout.tmpURL.path)
        XCTAssertTrue((env["PATH"] ?? "").contains("/usr/bin"))

        // 敏感宿主机环境变量必须全部剥离
        for forbidden in [
            "SSH_AUTH_SOCK",
            "SSH_AGENT_PID",
            "GITHUB_TOKEN",
            "GH_TOKEN",
            "AWS_ACCESS_KEY_ID",
            "AWS_SECRET_ACCESS_KEY",
            "NPM_TOKEN",
            "DYLD_INSERT_LIBRARIES",
            "DYLD_LIBRARY_PATH"
        ] {
            XCTAssertNil(env[forbidden], "Sensitive variable \(forbidden) must be stripped from sandbox environment")
        }
    }

    func testRunnerBinaryManagerRejectsPathTraversalInTagAndAssetName() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerBinaryTraversalTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let mockHTTP = MockHTTPClient(downloadData: Data("payload".utf8)) { _ in
            XCTFail("Must not download when release metadata is invalid")
            return HTTPResponse(statusCode: 500)
        }

        // 1. 恶意 tagName 包含路径穿越
        let badTagAPI = ReleaseStubAPIClient(
            release: GitHubRelease(
                tagName: "../../evil",
                assets: [
                    GitHubReleaseAsset(
                        name: "actions-runner-osx-arm64-2.321.0.tar.gz",
                        browserDownloadURL: URL(string: "https://github.com/actions/runner/releases/download/v2.321.0/actions-runner-osx-arm64-2.321.0.tar.gz")!,
                        size: 7,
                        digest: "sha256:239f59ed55e737c77147cf55ad0c1b030b6d7ee748a7426952f9b852d589356a"
                    )
                ]
            )
        )
        let manager1 = RunnerBinaryManager(apiClient: badTagAPI, httpClient: mockHTTP, storagePaths: AppStoragePaths(baseURL: tempBase))
        do {
            _ = try await manager1.ensureRunnerBinary(architecture: .arm64)
            XCTFail("Expected invalidReleaseMetadata for traversal tagName")
        } catch let error as RunnerBinaryError {
            if case .invalidReleaseMetadata = error { } else { XCTFail("Unexpected error: \(error)") }
        }

        // 2. 恶意 asset.name 包含路径穿越
        let badAssetAPI = ReleaseStubAPIClient(
            release: GitHubRelease(
                tagName: "v2.321.0",
                assets: [
                    GitHubReleaseAsset(
                        name: "../evil-osx-arm64-2.321.0.tar.gz",
                        browserDownloadURL: URL(string: "https://github.com/actions/runner/releases/download/v2.321.0/actions-runner-osx-arm64-2.321.0.tar.gz")!,
                        size: 7,
                        digest: "sha256:239f59ed55e737c77147cf55ad0c1b030b6d7ee748a7426952f9b852d589356a"
                    )
                ]
            )
        )
        let manager2 = RunnerBinaryManager(apiClient: badAssetAPI, httpClient: mockHTTP, storagePaths: AppStoragePaths(baseURL: tempBase))
        do {
            _ = try await manager2.ensureRunnerBinary(architecture: .arm64)
            XCTFail("Expected invalidReleaseMetadata for traversal asset.name")
        } catch let error as RunnerBinaryError {
            if case .invalidReleaseMetadata = error { } else { XCTFail("Unexpected error: \(error)") }
        }
    }

    func testRunnerBinaryManagerRejectsUntrustedDownloadURLAndMissingChecksum() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerBinaryTrustTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let mockHTTP = MockHTTPClient(downloadData: Data("payload".utf8)) { _ in
            XCTFail("Must not download from untrusted URL or when checksum is missing")
            return HTTPResponse(statusCode: 500)
        }

        // 1. 非 GitHub 域名拒绝
        let untrustedAPI = ReleaseStubAPIClient(
            release: GitHubRelease(
                tagName: "v2.321.0",
                assets: [
                    GitHubReleaseAsset(
                        name: "actions-runner-osx-arm64-2.321.0.tar.gz",
                        browserDownloadURL: URL(string: "https://evil.example.com/actions-runner-osx-arm64-2.321.0.tar.gz")!,
                        size: 7,
                        digest: "sha256:239f59ed55e737c77147cf55ad0c1b030b6d7ee748a7426952f9b852d589356a"
                    )
                ]
            )
        )
        let manager1 = RunnerBinaryManager(apiClient: untrustedAPI, httpClient: mockHTTP, storagePaths: AppStoragePaths(baseURL: tempBase))
        do {
            _ = try await manager1.ensureRunnerBinary(architecture: .arm64)
            XCTFail("Expected untrustedDownloadURL error")
        } catch let error as RunnerBinaryError {
            if case .untrustedDownloadURL = error { } else { XCTFail("Unexpected error: \(error)") }
        }

        // 2. 缺失校验和时 fail-closed
        let noChecksumAPI = ReleaseStubAPIClient(
            release: GitHubRelease(
                tagName: "v2.321.0",
                body: "Release notes without any hash",
                assets: [
                    GitHubReleaseAsset(
                        name: "actions-runner-osx-arm64-2.321.0.tar.gz",
                        browserDownloadURL: URL(string: "https://objects.githubusercontent.com/actions-runner-osx-arm64-2.321.0.tar.gz")!,
                        size: 7,
                        digest: nil
                    )
                ]
            )
        )
        let manager2 = RunnerBinaryManager(apiClient: noChecksumAPI, httpClient: mockHTTP, storagePaths: AppStoragePaths(baseURL: tempBase))
        do {
            _ = try await manager2.ensureRunnerBinary(architecture: .arm64)
            XCTFail("Expected missingChecksum error")
        } catch let error as RunnerBinaryError {
            XCTAssertEqual(error, .missingChecksum)
        }
    }

    func testRunnerBinaryManagerParsesBeginShaBlockAndSupportsOfflineFallbackAndPruning() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerBinaryFallbackTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()
        let fm = FileManager.default

        // 1. 验证 <!-- BEGIN SHA osx-arm64 --> 校验和提取
        let expectedHash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        let asset = GitHubReleaseAsset(
            name: "actions-runner-osx-arm64-2.321.0.tar.gz",
            browserDownloadURL: URL(string: "https://github.com/actions/runner/releases/download/v2.321.0/actions-runner-osx-arm64-2.321.0.tar.gz")!,
            size: 3,
            digest: nil
        )
        let body = """
        ## Checksums
        <!-- BEGIN SHA osx-arm64 -->\(expectedHash)<!-- END SHA osx-arm64 -->
        """
        let parserManager = RunnerBinaryManager(
            apiClient: ReleaseStubAPIClient(error: GitHubAPIError.httpError(statusCode: 503, message: "offline")),
            storagePaths: paths
        )
        XCTAssertEqual(parserManager.extractExpectedSHA256(asset: asset, releaseBody: body, architecture: .arm64), expectedHash)

        // 2. 准备 3 个本地缓存版本，验证离线回退选择最高版本（2.321.0）并清理残留 .runner
        for ver in ["2.319.0", "2.320.0", "2.321.0"] {
            let dir = paths.binariesURL.appendingPathComponent("actions-runner-\(ver)-arm64", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: dir.appendingPathComponent("config.sh"))
            try Data("#!/bin/sh\n".utf8).write(to: dir.appendingPathComponent("run.sh"))
            if ver == "2.321.0" {
                try Data("stale".utf8).write(to: dir.appendingPathComponent(".runner"))
            }
        }

        let offlineBinary = try await parserManager.ensureRunnerBinary(architecture: .arm64)
        XCTAssertEqual(offlineBinary.version, "2.321.0")
        XCTAssertFalse(fm.fileExists(atPath: offlineBinary.directoryURL.appendingPathComponent(".runner").path))

        // 3. 验证旧版本裁剪仅保留最近 2 个版本
        let pruned = parserManager.pruneOldBinaries(
            keepingDirectoryName: "actions-runner-2.321.0-arm64",
            architecture: .arm64,
            maxRetained: 2
        )
        XCTAssertEqual(pruned, ["actions-runner-2.319.0-arm64"])
        XCTAssertTrue(fm.fileExists(atPath: paths.binariesURL.appendingPathComponent("actions-runner-2.321.0-arm64").path))
        XCTAssertTrue(fm.fileExists(atPath: paths.binariesURL.appendingPathComponent("actions-runner-2.320.0-arm64").path))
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

        let fakeAPI = ReleaseStubAPIClient(
            release: GitHubRelease(
                tagName: "v2.321.0",
                assets: [
                    GitHubReleaseAsset(
                        name: "actions-runner-osx-arm64-2.321.0.tar.gz",
                        browserDownloadURL: URL(string: "https://github.com/actions/runner/releases/download/v2.321.0/actions-runner-osx-arm64-2.321.0.tar.gz")!,
                        size: 17,
                        digest: "sha256:0000000000000000000000000000000000000000000000000000000000000000"
                    )
                ]
            )
        )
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

    #if os(macOS)
    private struct RealSandboxFixture {
        let tempBase: URL
        let layout: SandboxLayout
        let runnerDir: URL
        let environment: [String: String]
        let originalHome: String
        let processRunner: FoundationProcessRunner

        func runInSandbox(
            _ executable: String,
            arguments: [String] = [],
            workingDirectory: URL? = nil
        ) async throws -> ProcessExecutionResult {
            try await processRunner.run(
                executablePath: "/usr/bin/sandbox-exec",
                arguments: ["-f", layout.seatbeltProfileURL.path, executable] + arguments,
                workingDirectory: workingDirectory ?? layout.workURL,
                environment: environment
            )
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: tempBase)
        }
    }

    private func makeRealSandboxFixture(runID: String) throws -> RealSandboxFixture {
        XCTAssertTrue(
            FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec"),
            "Expected /usr/bin/sandbox-exec to be available on macOS"
        )
        let originalHome = try XCTUnwrap(
            ProcessInfo.processInfo.environment["HOME"],
            "Expected host HOME environment variable to be set"
        )
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerSeatbeltSmoke-\(UUID().uuidString)", isDirectory: true)
        let sandboxesBase = tempBase.appendingPathComponent("sandboxes", isDirectory: true)
        let runnerDir = tempBase.appendingPathComponent("binaries/v2", isDirectory: true)
        try FileManager.default.createDirectory(at: runnerDir, withIntermediateDirectories: true)

        let sandboxBuilder = SandboxEnvironmentBuilder()
        let layout = try sandboxBuilder.createSandbox(under: sandboxesBase, runID: runID)
        let environment = sandboxBuilder.buildEnvironment(for: layout)

        let seatbeltBuilder = SeatbeltProfileBuilder()
        try seatbeltBuilder.writeProfile(
            for: SeatbeltProfileConfiguration(
                sandboxRoot: layout.rootURL,
                runnerBinaryDirectory: runnerDir,
                hostHomeDirectory: URL(fileURLWithPath: originalHome, isDirectory: true),
                allowNetwork: true
            ),
            to: layout.seatbeltProfileURL
        )

        return RealSandboxFixture(
            tempBase: tempBase,
            layout: layout,
            runnerDir: runnerDir,
            environment: environment,
            originalHome: originalHome,
            processRunner: FoundationProcessRunner()
        )
    }

    private func detachDiskImageIfNeeded(mountPoint: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["detach", mountPoint, "-force"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    func testRealSandboxExecAllowsMktempAndGitVersion() async throws {
        let fixture = try makeRealSandboxFixture(runID: "smoke-mktemp-git")
        defer { fixture.cleanup() }

        // 1a. mktemp using sandbox TMPDIR template (verifies $TMPDIR points to <sandbox>/tmp and is writable)
        let defaultTmpResult = try await fixture.runInSandbox(
            "/bin/sh",
            arguments: [
                "-ec",
                """
                test -n "$TMPDIR"
                f="$(mktemp "${TMPDIR%/}/seatbelt-smoke.XXXXXX")"
                printf 'sandbox-tmp-ok\\n' > "$f"
                printf '%s\\n' "$f"
                rm -f "$f"
                """
            ]
        )
        XCTAssertEqual(
            defaultTmpResult.exitCode,
            0,
            "mktemp with sandbox TMPDIR failed (stdout: \(defaultTmpResult.stdout), stderr: \(defaultTmpResult.stderr))"
        )
        let createdDefaultPath = defaultTmpResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedTmpPrefix = fixture.layout.tmpURL.standardizedFileURL.path
        let resolvedTmpPrefix = fixture.layout.tmpURL.resolvingSymlinksInPath().standardizedFileURL.path
        XCTAssertTrue(
            createdDefaultPath.hasPrefix(expectedTmpPrefix) || createdDefaultPath.hasPrefix(resolvedTmpPrefix),
            "Expected mktemp to create file under sandbox tmp (\(expectedTmpPrefix)), got: \(createdDefaultPath)"
        )

        // 1b. mktemp -t and DARWIN_USER_TEMP_DIR (getconf DARWIN_USER_TEMP_DIR -> /var/folders/.../T/)
        let darwinTmpResult = try await fixture.runInSandbox(
            "/bin/sh",
            arguments: [
                "-ec",
                """
                f_default="$(mktemp -t seatbelt-smoke)"
                printf 'default-t-ok\\n' > "$f_default"
                rm -f "$f_default"
                darwin_tmp="$(getconf DARWIN_USER_TEMP_DIR)"
                test -n "$darwin_tmp"
                f="$(TMPDIR="$darwin_tmp" mktemp "${darwin_tmp%/}/seatbelt-smoke.XXXXXX")"
                printf 'darwin-tmp-ok\\n' > "$f"
                printf '%s\\n' "$f"
                rm -f "$f"
                """
            ]
        )
        XCTAssertEqual(
            darwinTmpResult.exitCode,
            0,
            "mktemp via DARWIN_USER_TEMP_DIR failed (stdout: \(darwinTmpResult.stdout), stderr: \(darwinTmpResult.stderr))"
        )
        XCTAssertFalse(
            darwinTmpResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "Expected DARWIN_USER_TEMP_DIR mktemp path to be non-empty"
        )

        // 1c. git --version (exercises /usr/bin/git -> xcrun -> xcrun_db in Darwin temp dir)
        let gitResult = try await fixture.runInSandbox(
            "/usr/bin/git",
            arguments: ["--version"]
        )
        XCTAssertEqual(
            gitResult.exitCode,
            0,
            "git --version under sandbox-exec failed (stdout: \(gitResult.stdout), stderr: \(gitResult.stderr))"
        )
        XCTAssertTrue(
            gitResult.stdout.contains("git version"),
            "Expected git --version output to contain 'git version', got: \(gitResult.stdout)"
        )
    }

    func testRealSandboxExecAllowsHdiutilDMGLifecycle() async throws {
        let fixture = try makeRealSandboxFixture(runID: "smoke-hdiutil-dmg")
        defer { fixture.cleanup() }

        let fm = FileManager.default
        let srcDir = fixture.layout.workURL.appendingPathComponent("dmg-src", isDirectory: true)
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try Data("hello from seatbelt hdiutil smoke test\n".utf8)
            .write(to: srcDir.appendingPathComponent("hello.txt"))

        let rwDMG = fixture.layout.tmpURL.appendingPathComponent("test-rw.dmg")
        let finalDMG = fixture.layout.tmpURL.appendingPathComponent("test-final.dmg")
        let volumeName = "SeatbeltSmoke-\(String(UUID().uuidString.prefix(8)))"

        var mountedVolumePath: String?
        var detached = false
        defer {
            if !detached, let mountPoint = mountedVolumePath {
                detachDiskImageIfNeeded(mountPoint: mountPoint)
            }
        }

        // 2a. hdiutil create -volname ... -srcfolder ... -ov -format UDRW <rw.dmg>
        let createResult = try await fixture.runInSandbox(
            "/usr/bin/hdiutil",
            arguments: [
                "create",
                "-volname", volumeName,
                "-srcfolder", srcDir.path,
                "-ov",
                "-format", "UDRW",
                rwDMG.path
            ]
        )
        XCTAssertEqual(
            createResult.exitCode,
            0,
            "hdiutil create failed under sandbox-exec (stdout: \(createResult.stdout), stderr: \(createResult.stderr))"
        )
        XCTAssertTrue(fm.fileExists(atPath: rwDMG.path), "Expected UDRW DMG at \(rwDMG.path)")

        // 2b. hdiutil attach -readwrite -noverify -noautoopen <rw.dmg>
        let attachResult = try await fixture.runInSandbox(
            "/usr/bin/hdiutil",
            arguments: [
                "attach",
                "-readwrite",
                "-noverify",
                "-noautoopen",
                rwDMG.path
            ]
        )
        XCTAssertEqual(
            attachResult.exitCode,
            0,
            "hdiutil attach failed under sandbox-exec (stdout: \(attachResult.stdout), stderr: \(attachResult.stderr))"
        )

        let mountPoint = try XCTUnwrap(
            attachResult.stdout
                .split(whereSeparator: \.isNewline)
                .compactMap { line -> String? in
                    guard let range = line.range(of: "/Volumes/") else { return nil }
                    return String(line[range.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                .last,
            "Failed to parse /Volumes/... mount point from hdiutil attach output: \(attachResult.stdout)"
        )
        mountedVolumePath = mountPoint

        // 2c. Write a test file and Applications symlink inside the mounted /Volumes/... volume
        let customizeResult = try await fixture.runInSandbox(
            "/bin/sh",
            arguments: [
                "-ec",
                """
                mount_dir="$1"
                printf 'mounted-write-ok\\n' > "$mount_dir/smoke-marker.txt"
                ln -s /Applications "$mount_dir/Applications"
                test -f "$mount_dir/smoke-marker.txt"
                test -L "$mount_dir/Applications"
                """,
                "--",
                mountPoint
            ]
        )
        XCTAssertEqual(
            customizeResult.exitCode,
            0,
            "Writing inside mounted DMG volume \(mountPoint) failed under sandbox-exec (stdout: \(customizeResult.stdout), stderr: \(customizeResult.stderr))"
        )

        // 2d. hdiutil detach cleanly inside sandbox-exec (retry once if Spotlight briefly holds the volume)
        var detachResult = try await fixture.runInSandbox(
            "/usr/bin/hdiutil",
            arguments: ["detach", mountPoint]
        )
        if !detachResult.isSuccess {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            detachResult = try await fixture.runInSandbox(
                "/usr/bin/hdiutil",
                arguments: ["detach", mountPoint]
            )
        }
        XCTAssertEqual(
            detachResult.exitCode,
            0,
            "hdiutil detach failed under sandbox-exec (stdout: \(detachResult.stdout), stderr: \(detachResult.stderr))"
        )
        detached = detachResult.isSuccess

        // 2e. hdiutil convert <rw.dmg> -format UDZO -o <final.dmg>
        let convertResult = try await fixture.runInSandbox(
            "/usr/bin/hdiutil",
            arguments: [
                "convert",
                rwDMG.path,
                "-format", "UDZO",
                "-o", finalDMG.path
            ]
        )
        XCTAssertEqual(
            convertResult.exitCode,
            0,
            "hdiutil convert failed under sandbox-exec (stdout: \(convertResult.stdout), stderr: \(convertResult.stderr))"
        )
        XCTAssertTrue(fm.fileExists(atPath: finalDMG.path), "Expected final UDZO DMG at \(finalDMG.path)")
        let attrs = try fm.attributesOfItem(atPath: finalDMG.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        XCTAssertGreaterThan(fileSize, 0, "Expected final UDZO DMG to be non-empty")
    }

    func testRealSandboxExecAllowsAdHocCodesignAndVerify() async throws {
        let fixture = try makeRealSandboxFixture(runID: "smoke-codesign")
        defer { fixture.cleanup() }

        let fm = FileManager.default
        let binaryCopy = fixture.layout.workURL.appendingPathComponent("true-copy")
        try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: binaryCopy)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryCopy.path)

        let signResult = try await fixture.runInSandbox(
            "/usr/bin/codesign",
            arguments: ["--force", "--sign", "-", binaryCopy.path]
        )
        XCTAssertEqual(
            signResult.exitCode,
            0,
            "codesign --force --sign - failed under sandbox-exec (stdout: \(signResult.stdout), stderr: \(signResult.stderr))"
        )

        let verifyResult = try await fixture.runInSandbox(
            "/usr/bin/codesign",
            arguments: ["--verify", "--strict", binaryCopy.path]
        )
        XCTAssertEqual(
            verifyResult.exitCode,
            0,
            "codesign --verify failed under sandbox-exec (stdout: \(verifyResult.stdout), stderr: \(verifyResult.stderr))"
        )
    }

    func testRealSandboxExecAllowsSandboxWritesAndDeniesHostHomeWrites() async throws {
        let fixture = try makeRealSandboxFixture(runID: "smoke-write-isolation")
        defer { fixture.cleanup() }

        let fm = FileManager.default
        let workFile = fixture.layout.workURL.appendingPathComponent("allowed-work.txt")
        let tmpFile = fixture.layout.tmpURL.appendingPathComponent("allowed-tmp.txt")
        let homeFile = fixture.layout.homeURL.appendingPathComponent("allowed-home.txt")

        // 4a. Writes inside <sandbox>/work, <sandbox>/tmp, and <sandbox>/home must succeed
        let allowResult = try await fixture.runInSandbox(
            "/bin/sh",
            arguments: [
                "-ec",
                """
                printf 'work-ok\\n' > "$1"
                printf 'tmp-ok\\n' > "$2"
                printf 'home-ok\\n' > "$3"
                printf 'home-env-ok\\n' > "$HOME/allowed-home-env.txt"
                """,
                "--",
                workFile.path,
                tmpFile.path,
                homeFile.path
            ]
        )
        XCTAssertEqual(
            allowResult.exitCode,
            0,
            "Writes inside sandbox directories failed under sandbox-exec (stdout: \(allowResult.stdout), stderr: \(allowResult.stderr))"
        )
        XCTAssertEqual(try String(contentsOf: workFile, encoding: .utf8), "work-ok\n")
        XCTAssertEqual(try String(contentsOf: tmpFile, encoding: .utf8), "tmp-ok\n")
        XCTAssertEqual(try String(contentsOf: homeFile, encoding: .utf8), "home-ok\n")
        let homeEnvFile = fixture.layout.homeURL.appendingPathComponent("allowed-home-env.txt")
        XCTAssertEqual(try String(contentsOf: homeEnvFile, encoding: .utf8), "home-env-ok\n")

        // 4b. Attempting to write into protected sensitive host directories (Desktop, .ssh) must be denied by Seatbelt
        let hostHomeURL = URL(fileURLWithPath: fixture.originalHome, isDirectory: true)
        let protectedTargets: [(label: String, dir: URL, probe: URL)] = [
            (
                "Desktop",
                hostHomeURL.appendingPathComponent("Desktop", isDirectory: true),
                hostHomeURL.appendingPathComponent("Desktop/.github-runner-seatbelt-deny-probe-\(UUID().uuidString)")
            ),
            (
                ".ssh",
                hostHomeURL.appendingPathComponent(".ssh", isDirectory: true),
                hostHomeURL.appendingPathComponent(".ssh/.github-runner-seatbelt-deny-probe-\(UUID().uuidString)")
            )
        ]

        for target in protectedTargets {
            defer { try? fm.removeItem(at: target.probe) }

            XCTAssertFalse(
                target.probe.standardizedFileURL.path.hasPrefix(fixture.layout.rootURL.standardizedFileURL.path + "/"),
                "Deny probe path for \(target.label) must be outside sandboxRoot"
            )

            let denyResult = try await fixture.runInSandbox(
                "/bin/sh",
                arguments: [
                    "-c",
                    "mkdir -p \"$1\" && printf 'should-be-denied\\n' > \"$2\"",
                    "--",
                    target.dir.path,
                    target.probe.path
                ]
            )
            XCTAssertNotEqual(
                denyResult.exitCode,
                0,
                "Expected write to protected host directory \(target.label) (\(target.probe.path)) to be denied by sandbox-exec, but it succeeded (stdout: \(denyResult.stdout), stderr: \(denyResult.stderr))"
            )
            XCTAssertFalse(
                fm.fileExists(atPath: target.probe.path),
                "Expected deny probe file \(target.probe.path) not to be created in protected host directory \(target.label)"
            )
        }

        // 4c. Attempting to write into shared runner binary cache or tamper with profile.sb must be denied by Seatbelt
        let runnerCacheProbe = fixture.runnerDir.appendingPathComponent("tamper-\(UUID().uuidString).txt")
        defer { try? fm.removeItem(at: runnerCacheProbe) }
        let runnerCacheDeny = try await fixture.runInSandbox(
            "/bin/sh",
            arguments: ["-c", "printf 'tamper' > \"$1\"", "--", runnerCacheProbe.path]
        )
        XCTAssertNotEqual(runnerCacheDeny.exitCode, 0, "Expected write to shared runnerBinaryDirectory to be denied")
        XCTAssertFalse(fm.fileExists(atPath: runnerCacheProbe.path))

        let profileTamperDeny = try await fixture.runInSandbox(
            "/bin/sh",
            arguments: ["-c", "printf '(allow default)\\n' > \"$1\"", "--", fixture.layout.seatbeltProfileURL.path]
        )
        XCTAssertNotEqual(profileTamperDeny.exitCode, 0, "Expected tampering with profile.sb to be denied")

        // 4d. Reading a sentinel file inside protected host Desktop directory must be denied by Seatbelt
        let desktopDir = hostHomeURL.appendingPathComponent("Desktop", isDirectory: true)
        if fm.fileExists(atPath: desktopDir.path) {
            let sentinel = desktopDir.appendingPathComponent(".github-runner-read-deny-\(UUID().uuidString)")
            if (try? Data("top-secret\n".utf8).write(to: sentinel)) != nil {
                defer { try? fm.removeItem(at: sentinel) }
                let readDeny = try await fixture.runInSandbox(
                    "/bin/cat",
                    arguments: [sentinel.path]
                )
                XCTAssertNotEqual(readDeny.exitCode, 0, "Expected read of host Desktop sentinel to be denied by sandbox-exec")
                XCTAssertFalse(readDeny.stdout.contains("top-secret"))
            }
        }
    }

    func testRealSandboxExecAllowsOsascriptAndProbesFinderAutomation() async throws {
        let fixture = try makeRealSandboxFixture(runID: "smoke-osascript-appleevents")
        defer { fixture.cleanup() }

        // 5a. Basic osascript execution must succeed under sandbox-exec with isolated HOME & TMPDIR
        let basicResult = try await fixture.runInSandbox(
            "/usr/bin/osascript",
            arguments: ["-e", "return \"ok\""]
        )
        XCTAssertEqual(
            basicResult.exitCode,
            0,
            "osascript -e 'return \"ok\"' failed under sandbox-exec (stdout: \(basicResult.stdout), stderr: \(basicResult.stderr))"
        )
        XCTAssertEqual(
            basicResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            "ok",
            "Expected osascript output to be 'ok', got: \(basicResult.stdout)"
        )

        // 5b. Probe AppleEvent dispatch to Finder under sandbox-exec.
        // On a GUI session with Automation approval, this succeeds and prints "Finder".
        // On headless macOS CI runners without GUI TCC approval, macOS returns a TCC / Finder-unavailable
        // AppleEvent error (-1743, -10004, -600, -1712). Fail on Seatbelt EPERM or unexpected errors.
        let finderResult = try await fixture.runInSandbox(
            "/usr/bin/osascript",
            arguments: ["-e", "tell application \"Finder\" to get name"]
        )
        let combinedOutput = [finderResult.stdout, finderResult.stderr]
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if finderResult.isSuccess {
            XCTAssertTrue(
                finderResult.stdout.contains("Finder"),
                "Expected Finder AppleEvent probe output to contain 'Finder', got: \(finderResult.stdout)"
            )
        } else {
            let expectedHeadlessTCCMarkers = [
                "-1743",
                "-10004",
                "-600",
                "-1712",
                "Not authorized to send Apple events",
                "A privilege violation occurred",
                "Application isn’t running",
                "Application isn't running"
            ]
            let isExpectedHeadlessTCCError = expectedHeadlessTCCMarkers.contains { marker in
                combinedOutput.localizedCaseInsensitiveContains(marker)
            }
            if isExpectedHeadlessTCCError {
                print("[SeatbeltSmokeTest] Finder AppleEvent probe returned expected headless/TCC status (exit \(finderResult.exitCode)): \(combinedOutput)")
            } else {
                XCTFail(
                    "Finder AppleEvent probe under sandbox-exec failed unexpectedly (exit \(finderResult.exitCode), stdout: \(finderResult.stdout), stderr: \(finderResult.stderr))"
                )
            }
        }
    }

    func testRealMacOSHdiutilShimWorksEndToEndViaPath() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerHdiutilShimMacOS-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let fm = FileManager.default
        let sandboxesBase = tempBase.appendingPathComponent("sandboxes", isDirectory: true)
        let sandboxBuilder = SandboxEnvironmentBuilder()
        let layout = try sandboxBuilder.createSandbox(under: sandboxesBase, runID: "macos-hdiutil-shim")
        let env = sandboxBuilder.buildEnvironment(for: layout)
        let runner = FoundationProcessRunner()

        // 1. Confirm `hdiutil` on PATH resolves to the sandbox shim
        let whichResult = try await runner.run(
            executablePath: "/bin/sh",
            arguments: ["-ec", "command -v hdiutil"],
            workingDirectory: layout.workURL,
            environment: env
        )
        XCTAssertEqual(whichResult.exitCode, 0, "command -v hdiutil failed: \(whichResult.stderr)")
        XCTAssertEqual(
            whichResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            layout.binURL.appendingPathComponent("hdiutil").path
        )

        // 2. Verify non-detach pass-through with real `hdiutil info`
        let infoResult = try await runner.run(
            executablePath: "/bin/sh",
            arguments: ["-ec", "hdiutil info"],
            workingDirectory: layout.workURL,
            environment: env
        )
        XCTAssertEqual(
            infoResult.exitCode,
            0,
            "hdiutil info via shim failed (stdout: \(infoResult.stdout), stderr: \(infoResult.stderr))"
        )

        // 3. Real UDRW create -> attach -> detach via the shim on PATH
        let srcDir = layout.workURL.appendingPathComponent("shim-dmg-src", isDirectory: true)
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try Data("hello from hdiutil shim test\n".utf8)
            .write(to: srcDir.appendingPathComponent("hello.txt"))

        let rwDMG = layout.tmpURL.appendingPathComponent("shim-test-rw.dmg")
        let volumeName = "ShimSmoke-\(String(UUID().uuidString.prefix(8)))"

        var mountedVolumePath: String?
        var detached = false
        defer {
            if !detached, let mountPoint = mountedVolumePath {
                detachDiskImageIfNeeded(mountPoint: mountPoint)
            }
        }

        let createResult = try await runner.run(
            executablePath: "/bin/sh",
            arguments: [
                "-ec",
                "hdiutil create -volname \"$1\" -srcfolder \"$2\" -ov -format UDRW \"$3\"",
                "--",
                volumeName,
                srcDir.path,
                rwDMG.path
            ],
            workingDirectory: layout.workURL,
            environment: env
        )
        XCTAssertEqual(
            createResult.exitCode,
            0,
            "hdiutil create via shim failed (stdout: \(createResult.stdout), stderr: \(createResult.stderr))"
        )

        let attachResult = try await runner.run(
            executablePath: "/bin/sh",
            arguments: [
                "-ec",
                "hdiutil attach -readwrite -noverify -noautoopen \"$1\"",
                "--",
                rwDMG.path
            ],
            workingDirectory: layout.workURL,
            environment: env
        )
        XCTAssertEqual(
            attachResult.exitCode,
            0,
            "hdiutil attach via shim failed (stdout: \(attachResult.stdout), stderr: \(attachResult.stderr))"
        )

        let mountPoint = try XCTUnwrap(
            attachResult.stdout
                .split(whereSeparator: \.isNewline)
                .compactMap { line -> String? in
                    guard let range = line.range(of: "/Volumes/") else { return nil }
                    return String(line[range.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                .last,
            "Failed to parse /Volumes/... mount point from hdiutil attach output: \(attachResult.stdout)"
        )
        mountedVolumePath = mountPoint

        let detachResult = try await runner.run(
            executablePath: "/bin/sh",
            arguments: [
                "-ec",
                "hdiutil detach \"$1\"",
                "--",
                mountPoint
            ],
            workingDirectory: layout.workURL,
            environment: env
        )
        XCTAssertEqual(
            detachResult.exitCode,
            0,
            "hdiutil detach via shim failed (stdout: \(detachResult.stdout), stderr: \(detachResult.stderr))"
        )
        detached = detachResult.isSuccess
    }
    #endif

    func testChunkedFileSHA256MatchesInMemoryDigest() throws {
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("sha256-chunk-test-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        var payload = Data()
        let chunk = Data("GithubRunner-Streaming-SHA256-Verification-Block-0123456789\n".utf8)
        for _ in 0..<2048 {
            payload.append(chunk)
        }
        try payload.write(to: tempFile)

        let memoryDigest = SHA256Hasher.hexDigest(of: payload)
        let fileDigest = try SHA256Hasher.hexDigest(ofFileAt: tempFile, chunkSize: 16 * 1024)
        XCTAssertEqual(fileDigest, memoryDigest)
    }

    func testRunnerBinaryManagerRetriesTransientErrorAndFallsBackToLocalCacheOnDownloadFailure() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("GithubRunnerBinaryFallbackTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let paths = AppStoragePaths(baseURL: tempBase)
        try paths.ensureDirectoriesExist()

        // 预先放置一个合法的本地缓存版本，验证下载失败时可全阶段回退
        let cachedDir = paths.binariesURL.appendingPathComponent("actions-runner-2.320.0-arm64", isDirectory: true)
        try FileManager.default.createDirectory(at: cachedDir, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: cachedDir.appendingPathComponent("config.sh"))
        try Data("#!/bin/sh\n".utf8).write(to: cachedDir.appendingPathComponent("run.sh"))

        let assetName = "actions-runner-osx-arm64-2.321.0.tar.gz"
        let fakeDigest = String(repeating: "a", count: 64)
        let release = GitHubRelease(
            tagName: "v2.321.0",
            body: "<!-- BEGIN SHA osx-arm64 -->\n\(fakeDigest)  \(assetName)\n<!-- END SHA osx-arm64 -->",
            assets: [
                GitHubReleaseAsset(
                    name: assetName,
                    browserDownloadURL: URL(string: "https://github.com/actions/runner/releases/download/v2.321.0/\(assetName)")!,
                    size: 1024
                )
            ]
        )

        let attempts = BinaryDownloadAttemptBox()
        let failingHTTP = FailingDownloadHTTPClient(attempts: attempts, statusCode: 503)
        let manager = RunnerBinaryManager(
            apiClient: ReleaseStubAPIClient(release: release),
            httpClient: failingHTTP,
            storagePaths: paths,
            sleepNanoseconds: { _ in }
        )

        let installed = try await manager.ensureRunnerBinary(architecture: .arm64, onProgress: nil)
        XCTAssertEqual(installed.version, "2.320.0")
        XCTAssertEqual(installed.architecture, .arm64)
        // 503 为瞬态错误，应触发重试（总尝试次数 > 1）后回退本地缓存
        XCTAssertGreaterThan(attempts.count, 1)
    }
}

private final class BinaryDownloadAttemptBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.withLock { _count } }
    func increment() { lock.withLock { _count += 1 } }
}

private final class FailingDownloadHTTPClient: HTTPClient, @unchecked Sendable {
    private let attempts: BinaryDownloadAttemptBox
    private let statusCode: Int

    init(attempts: BinaryDownloadAttemptBox, statusCode: Int) {
        self.attempts = attempts
        self.statusCode = statusCode
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        HTTPResponse(statusCode: statusCode, body: Data())
    }

    func download(from url: URL, headers: [String: String]) async throws -> Data {
        attempts.increment()
        throw GitHubAPIError.httpError(statusCode: statusCode, message: "Service Unavailable")
    }

    func downloadToFile(
        from url: URL,
        to destinationURL: URL,
        headers: [String: String],
        timeoutInterval: TimeInterval,
        onProgress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws {
        attempts.increment()
        throw GitHubAPIError.httpError(statusCode: statusCode, message: "Service Unavailable")
    }
}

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

private final class ReleaseStubAPIClient: ForwardingGitHubAPIClient, @unchecked Sendable {
    let baseClient = FakeGitHubAPIClient()
    private let result: Result<GitHubRelease, Error>

    init(release: GitHubRelease) {
        self.result = .success(release)
    }

    init(error: Error) {
        self.result = .failure(error)
    }

    func latestActionsRunnerRelease() async throws -> GitHubRelease {
        try result.get()
    }
}
