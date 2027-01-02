import Foundation
import XCTest
@testable import GithubRunnerCore

/// 第二阶段对标能力综合单元测试：
/// 覆盖统一存储根目录与外置卷安全校验、持久化构建与工具缓存治理、Seatbelt 白名单敏感路径护栏，以及代理/自定义环境变量/钥匙串脱敏集成。
final class Phase2ParityFeaturesTests: XCTestCase {

    // MARK: - 1. 自定义统一存储根目录与外置卷安全校验

    func testStorageRootValidatorRejectsEmptyRelativeWhitespaceAndSymlinkWhitespace() throws {
        let tempRoot = try TestFixtures.makeTempDirectory(prefix: "ValidatorRoot")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let validator = StorageRootValidator(
            hostHomeDirectory: tempRoot.appendingPathComponent("Home", isDirectory: true),
            volumeMountChecker: { _ in .mountedDistinctVolume }
        )

        XCTAssertEqual(validator.validate("").issue, .emptyPath)
        XCTAssertEqual(validator.validate("   \n\t ").issue, .emptyPath)
        XCTAssertEqual(validator.validate("relative/path").issue, .notAbsolutePath)
        XCTAssertEqual(validator.validate("/tmp/has space/runner").issue, .containsWhitespace)
        XCTAssertEqual(validator.validate("/tmp/has\ttab/runner").issue, .containsWhitespace)

        // 构造目标包含空格的符号链接，验证 realpath 解析后同样拦截空格
        let spacedTarget = tempRoot.appendingPathComponent("Target With Space", isDirectory: true)
        try FileManager.default.createDirectory(at: spacedTarget, withIntermediateDirectories: true)
        let symlinkURL = tempRoot.appendingPathComponent("clean_symlink")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: spacedTarget)

        let symlinkResult = validator.validate(symlinkURL.path)
        XCTAssertFalse(symlinkResult.isValid)
        XCTAssertEqual(symlinkResult.issue, .containsWhitespace)
    }

    func testStorageRootValidatorBlocksProtectedSystemAndSensitiveHostDirectories() throws {
        let tempRoot = try TestFixtures.makeTempDirectory(prefix: "ValidatorGuard")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)

        let validator = StorageRootValidator(
            hostHomeDirectory: fakeHome,
            volumeMountChecker: { _ in .mountedDistinctVolume }
        )

        XCTAssertEqual(validator.validate("/System/Library").issue, .protectedSystemDirectory)
        XCTAssertEqual(validator.validate("/usr/local").issue, .protectedSystemDirectory)
        XCTAssertEqual(validator.validate("/Volumes").issue, .externalVolumeNotMounted)

        XCTAssertEqual(validator.validate(fakeHome.appendingPathComponent(".ssh/runner").path).issue, .sensitiveCredentialDirectory)
        XCTAssertEqual(validator.validate(fakeHome.appendingPathComponent(".aws").path).issue, .sensitiveCredentialDirectory)
        XCTAssertEqual(validator.validate(fakeHome.appendingPathComponent("Library/Keychains/sub").path).issue, .sensitiveCredentialDirectory)
        XCTAssertEqual(validator.validate(fakeHome.appendingPathComponent(".config/gh").path).issue, .sensitiveCredentialDirectory)
    }

    func testStorageRootValidatorExternalVolumeMountAndGhostDirectoryDetection() throws {
        let tempRoot = try TestFixtures.makeTempDirectory(prefix: "ValidatorVolume")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let notMountedValidator = StorageRootValidator(
            hostHomeDirectory: tempRoot,
            volumeMountChecker: { _ in .notMounted }
        )
        let offlineResult = notMountedValidator.validate("/Volumes/ExternalSSD/GithubRunner")
        XCTAssertFalse(offlineResult.isValid)
        XCTAssertTrue(offlineResult.isExternalVolume)
        XCTAssertFalse(offlineResult.isVolumeMounted)
        XCTAssertEqual(offlineResult.issue, .externalVolumeNotMounted)

        let ghostValidator = StorageRootValidator(
            hostHomeDirectory: tempRoot,
            volumeMountChecker: { _ in .ghostDirectoryOnRootVolume }
        )
        let ghostResult = ghostValidator.validate("/Volumes/ExternalSSD/GithubRunner")
        XCTAssertFalse(ghostResult.isValid)
        XCTAssertTrue(ghostResult.isExternalVolume)
        XCTAssertFalse(ghostResult.isVolumeMounted)
        XCTAssertEqual(ghostResult.issue, .externalVolumeGhostDirectory)

        // 正常可写本地目录应通过校验
        let validDir = tempRoot.appendingPathComponent("CustomStorage", isDirectory: true)
        try FileManager.default.createDirectory(at: validDir, withIntermediateDirectories: true)
        let validResult = notMountedValidator.validate(validDir.path)
        XCTAssertTrue(validResult.isValid)
        XCTAssertNil(validResult.issue)
    }

    func testStorageManagerPreflightBlocksWhenExternalVolumeIsOffline() throws {
        let offlinePaths = AppStoragePaths(baseURL: URL(fileURLWithPath: "/Volumes/UnmountedSSD/GithubRunner", isDirectory: true))
        let storageManager = StorageManager(
            paths: offlinePaths,
            volumeMountChecker: { _ in .notMounted }
        )

        XCTAssertTrue(storageManager.isTargetVolumeOffline())
        XCTAssertNil(storageManager.volumeAvailableBytes())

        let preflight = storageManager.preflightDiskSpace()
        XCTAssertTrue(preflight.isVolumeOffline)
        XCTAssertFalse(preflight.isSufficient)
        XCTAssertNil(preflight.availableBytes)
    }

    func testAppSettingsBackwardCompatibleDecodingAndSecretNotPersisted() throws {
        // 模拟旧版本仅包含早期字段的配置 JSON
        let legacyJSON = """
        {
          "runnerLabel": "mac-local",
          "autoCleanupAfterJob": true,
          "maxConcurrentRunners": 2
        }
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.runnerLabel, "mac-local")
        XCTAssertFalse(decoded.useSandboxExec)
        XCTAssertNil(decoded.customStorageRootPath)
        XCTAssertFalse(decoded.persistentCache.isEnabled)
        XCTAssertEqual(decoded.persistentCache.enabledCategories, PersistentCacheCategory.defaultEnabledCategories)
        XCTAssertEqual(decoded.proxyConfiguration.mode, .system)
        XCTAssertTrue(decoded.customEnvironmentVariables.isEmpty)

        // 验证敏感自定义环境变量即使构造时传入明文，持久化编码后也不得保留明文
        let fakePlainSecret = TestFixtures.fakeToken(prefix: "ghp", suffix: "super_secret_plain_value")
        let secretEntry = CustomEnvironmentEntry(
            key: "PRIVATE_REGISTRY_TOKEN",
            value: fakePlainSecret,
            isSecret: true,
            isEnabled: true
        )
        XCTAssertEqual(secretEntry.value, "")

        var settings = AppSettings()
        settings.customEnvironmentVariables = [secretEntry]
        let encodedData = try JSONEncoder().encode(settings)
        let encodedText = try XCTUnwrap(String(bytes: encodedData, encoding: .utf8))
        XCTAssertFalse(encodedText.contains(fakePlainSecret))
    }

    // MARK: - 2. 托管型持久化构建与工具缓存及独立配额治理

    func testSandboxEnvironmentBuilderMapsPersistentCacheAndIsolatesClangAndDerivedData() throws {
        let tempRoot = try TestFixtures.makeTempDirectory(prefix: "CacheEnvTest")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = AppStoragePaths(baseURL: tempRoot)
        let layout = SandboxLayout(
            rootURL: paths.sandboxesURL.appendingPathComponent("run-1", isDirectory: true),
            runID: "run-1"
        )
        let envBuilder = SandboxEnvironmentBuilder()
        var cacheSettings = PersistentCacheSettings(
            isEnabled: true,
            enabledCategories: [.toolCache, .swiftPM, .cargo, .npm, .pnpm, .clang, .derivedData],
            maxCacheBudgetGB: 10,
            retentionDays: 14
        )
        let cacheContext = PersistentCacheContext(
            sharedCacheRootURL: paths.sharedCacheURL,
            settings: cacheSettings,
            repositoryIdentifier: "acme/demo",
            concurrencySlotIndex: 2
        )

        let env = envBuilder.buildEnvironment(
            for: layout,
            baseEnvironment: ["PATH": "/usr/bin:/bin"],
            persistentCache: cacheContext
        )

        XCTAssertEqual(env["RUNNER_TOOL_CACHE"], paths.sharedCacheURL(for: .toolCache).path)
        XCTAssertEqual(env["SWIFTPM_CACHE_PATH"], paths.sharedCacheURL(for: .swiftPM).path)
        XCTAssertEqual(env["CARGO_HOME"], paths.sharedCacheURL(for: .cargo).path)
        XCTAssertEqual(env["npm_config_cache"], paths.sharedCacheURL(for: .npm).path)
        XCTAssertEqual(env["PNPM_HOME"], paths.sharedCacheURL(for: .pnpm).path)
        XCTAssertTrue(env["CLANG_MODULE_CACHE_PATH"]?.contains("acme__demo/slot-2") == true)
        XCTAssertTrue(env["DERIVED_DATA_PATH"]?.contains("acme__demo/slot-2") == true)

        // 关闭总开关后，所有缓存环境变量应回退至单次沙箱内部目录
        cacheSettings.isEnabled = false
        let disabledContext = PersistentCacheContext(
            sharedCacheRootURL: paths.sharedCacheURL,
            settings: cacheSettings,
            repositoryIdentifier: "acme/demo",
            concurrencySlotIndex: 2
        )
        let fallbackEnv = envBuilder.buildEnvironment(
            for: layout,
            baseEnvironment: ["PATH": "/usr/bin:/bin"],
            persistentCache: disabledContext
        )
        XCTAssertEqual(fallbackEnv["RUNNER_TOOL_CACHE"], layout.runnerToolCacheURL.path)
        XCTAssertEqual(fallbackEnv["SWIFTPM_CACHE_PATH"], layout.swiftPMCacheURL.path)
        XCTAssertEqual(fallbackEnv["CLANG_MODULE_CACHE_PATH"], layout.clangModuleCacheURL.path)
    }

    func testSeatbeltProfileAllowsEnabledPersistentCacheAndDeduplicatesExtraPaths() throws {
        let tempRoot = try TestFixtures.makeTempDirectory(prefix: "SeatbeltCacheTest")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = AppStoragePaths(baseURL: tempRoot)
        let sandboxRoot = paths.sandboxesURL.appendingPathComponent("run-2", isDirectory: true)
        let enabledCachePath = paths.sharedCacheURL(for: .swiftPM).path
        let extraDir = tempRoot.appendingPathComponent("ExtraRead", isDirectory: true)
        try FileManager.default.createDirectory(at: extraDir, withIntermediateDirectories: true)

        let config = SeatbeltProfileConfiguration(
            sandboxRoot: sandboxRoot,
            runnerBinaryDirectory: paths.binariesURL,
            extraReadPaths: [extraDir.path, extraDir.path + "/"],
            extraWritePaths: [],
            appStorageRoot: paths.baseURL,
            allowedPersistentCachePaths: [enabledCachePath]
        )
        let profile = SeatbeltProfileBuilder().buildProfile(for: config)

        XCTAssertTrue(profile.contains("enabled persistent caches"))
        XCTAssertTrue(profile.contains(enabledCachePath))

        // 验证重复的 extraReadPaths 已去重（不会出现同一路径在 file-read* 规则块中被重复写入两次）
        let readRule = "(subpath \"\(extraDir.path)\")"
        let occurrences = profile.components(separatedBy: readRule).count - 1
        XCTAssertEqual(occurrences, 1)
    }

    func testStorageManagerPersistentCacheUsageLRUReclaimAndActiveProtection() throws {
        let tempRoot = try TestFixtures.makeTempDirectory(prefix: "CacheLRUTest")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let paths = AppStoragePaths(baseURL: tempRoot)
        let manager = StorageManager(paths: paths)
        let fm = FileManager.default

        let npmCache = paths.sharedCacheURL(for: .npm)
        let cargoCache = paths.sharedCacheURL(for: .cargo)
        try fm.createDirectory(at: npmCache, withIntermediateDirectories: true)
        try fm.createDirectory(at: cargoCache, withIntermediateDirectories: true)

        let oldFile = npmCache.appendingPathComponent("old-entry.bin")
        let newFile = cargoCache.appendingPathComponent("new-entry.bin")
        let payload = Data(repeating: 0xAB, count: 4096)
        try payload.write(to: oldFile)
        try payload.write(to: newFile)

        // 将 npmCache 目录及内部文件修改时间设为 20 天前，使其超过保留天数并成为最旧 LRU 项
        let oldDate = Date().addingTimeInterval(-20 * 24 * 60 * 60)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldFile.path)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: npmCache.path)

        let usageBefore = manager.computePersistentCacheUsage(activeCachePaths: [cargoCache.path])
        XCTAssertEqual(usageBefore.categories.first(where: { $0.category == .cargo })?.isInUse, true)
        XCTAssertEqual(usageBefore.categories.first(where: { $0.category == .npm })?.isInUse, false)
        XCTAssertGreaterThanOrEqual(usageBefore.totalBytes, 8192)

        // 按 7 天保留期回收：oldFile 应被清理，正在使用的 cargoCache 必须受保护
        let reclaimResult = manager.reclaimPersistentCache(
            maxBudgetBytes: 1024 * 1024,
            retentionDays: 7,
            activeCachePaths: [cargoCache.path]
        )
        XCTAssertFalse(fm.fileExists(atPath: oldFile.path))
        XCTAssertTrue(fm.fileExists(atPath: newFile.path))
        XCTAssertGreaterThanOrEqual(reclaimResult.reclaimedBytes, 4096)

        // 一键清理时跳过活跃缓存目录
        let clearResult = manager.clearPersistentCache(
            categories: [.cargo],
            activeCachePaths: [cargoCache.path]
        )
        XCTAssertTrue(fm.fileExists(atPath: newFile.path))
        XCTAssertFalse(clearResult.skippedActivePaths.isEmpty)
    }

    // MARK: - 3. Seatbelt 读写白名单敏感路径护栏

    func testSeatbeltAllowlistPolicyDetectsHighRiskCautionAndSafePaths() {
        let policy = SeatbeltAllowlistPolicy()
        let fakeHome = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        let appRoot = URL(fileURLWithPath: "/Users/tester/.github-runner", isDirectory: true)

        // 高危路径（含直接命中、子目录命中、父目录包含）
        XCTAssertEqual(policy.evaluate(path: "~/.ssh", access: .read, hostHomeDirectory: fakeHome, appStorageRoot: appRoot).riskLevel, .highRisk)
        XCTAssertEqual(policy.evaluate(path: "/Users/tester/.aws/credentials", access: .read, hostHomeDirectory: fakeHome, appStorageRoot: appRoot).riskLevel, .highRisk)
        XCTAssertEqual(policy.evaluate(path: "/Users/tester/Library/Keychains", access: .read, hostHomeDirectory: fakeHome, appStorageRoot: appRoot).riskLevel, .highRisk)
        XCTAssertEqual(policy.evaluate(path: "/Users/tester/.config/gh", access: .read, hostHomeDirectory: fakeHome, appStorageRoot: appRoot).riskLevel, .highRisk)
        XCTAssertEqual(policy.evaluate(path: "/Users/tester/.github-runner/Sandboxes", access: .write, hostHomeDirectory: fakeHome, appStorageRoot: appRoot).riskLevel, .highRisk)
        XCTAssertEqual(policy.evaluate(path: "/", access: .read, hostHomeDirectory: fakeHome, appStorageRoot: appRoot).riskLevel, .highRisk)
        XCTAssertEqual(policy.evaluate(path: "~", access: .read, hostHomeDirectory: fakeHome, appStorageRoot: appRoot).riskLevel, .highRisk)
        XCTAssertEqual(policy.evaluate(path: "/System/Library", access: .write, hostHomeDirectory: fakeHome, appStorageRoot: appRoot).riskLevel, .highRisk)

        // 谨慎路径
        XCTAssertEqual(policy.evaluate(path: "~/Documents/SharedCerts", access: .read, hostHomeDirectory: fakeHome, appStorageRoot: appRoot).riskLevel, .caution)
        XCTAssertEqual(policy.evaluate(path: "/Users/tester/Desktop", access: .write, hostHomeDirectory: fakeHome, appStorageRoot: appRoot).riskLevel, .caution)

        // 普通工作目录安全放行
        let safeEval = policy.evaluate(path: "/Users/tester/Projects/SharedAssets/", access: .read, hostHomeDirectory: fakeHome, appStorageRoot: appRoot)
        XCTAssertEqual(safeEval.riskLevel, .safe)
        XCTAssertFalse(safeEval.requiresConfirmation)
        XCTAssertEqual(safeEval.normalizedPath, "/Users/tester/Projects/SharedAssets")

        // 规范化与去重
        let deduplicated = policy.deduplicateAndNormalize([
            "~/Projects/A/",
            "/Users/tester/Projects/A",
            "  ",
            "/Users/tester/Projects/B"
        ], hostHomeDirectory: fakeHome)
        XCTAssertEqual(deduplicated, ["/Users/tester/Projects/A", "/Users/tester/Projects/B"])
    }

    // MARK: - 4. 完整代理配置、自定义环境变量与钥匙串凭据双路径集成

    func testProxyAndCustomEnvironmentInjectionAndProtectedKeyBlocking() throws {
        let tempRoot = try TestFixtures.makeTempDirectory(prefix: "ProxyEnvTest")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let layout = SandboxLayout(
            rootURL: tempRoot.appendingPathComponent("run-proxy", isDirectory: true),
            runID: "run-proxy"
        )
        let envBuilder = SandboxEnvironmentBuilder()
        let manualProxy = ProxyConfiguration(
            mode: .manual,
            httpProxy: "http://proxy.internal:8080",
            httpsProxy: "http://proxy.internal:8443",
            noProxy: "localhost,127.0.0.1,.corp.local",
            username: "ci-user"
        )

        let secretEntry = CustomEnvironmentEntry(key: "ARTIFACT_TOKEN", value: "", isSecret: true, isEnabled: true)
        let normalEntry = CustomEnvironmentEntry(key: "CI_MIRROR_URL", value: "https://mirror.example.com", isSecret: false, isEnabled: true)
        let disabledEntry = CustomEnvironmentEntry(key: "DISABLED_FLAG", value: "1", isSecret: false, isEnabled: false)
        let forbiddenHome = CustomEnvironmentEntry(key: "HOME", value: "/tmp/evil", isSecret: false, isEnabled: true)
        let forbiddenDyld = CustomEnvironmentEntry(key: "DYLD_INSERT_LIBRARIES", value: "/tmp/evil.dylib", isSecret: false, isEnabled: true)

        let env = envBuilder.buildEnvironment(
            for: layout,
            baseEnvironment: [
                "PATH": "/usr/bin:/bin",
                "DEVELOPER_DIR": "/Applications/Xcode.app/Contents/Developer",
                "HTTP_PROXY": "http://host-proxy:3128"
            ],
            proxyConfiguration: manualProxy,
            proxyPassword: "p@ss:word/123",
            customEnvironmentVariables: [secretEntry, normalEntry, disabledEntry, forbiddenHome, forbiddenDyld],
            secretValues: [secretEntry.id: "tok_secret_xyz"]
        )

        // 工具链白名单透传
        XCTAssertEqual(env["DEVELOPER_DIR"], "/Applications/Xcode.app/Contents/Developer")

        // 手动代理注入（含 URL 编码后的凭据与大小写双写）
        XCTAssertEqual(env["HTTP_PROXY"], "http://ci-user:p%40ss%3Aword%2F123@proxy.internal:8080")
        XCTAssertEqual(env["http_proxy"], env["HTTP_PROXY"])
        XCTAssertEqual(env["HTTPS_PROXY"], "http://ci-user:p%40ss%3Aword%2F123@proxy.internal:8443")
        XCTAssertEqual(env["https_proxy"], env["HTTPS_PROXY"])
        XCTAssertEqual(env["NO_PROXY"], "localhost,127.0.0.1,.corp.local")
        XCTAssertEqual(env["no_proxy"], "localhost,127.0.0.1,.corp.local")

        // 自定义变量注入（启用的生效，禁用的不生效）
        XCTAssertEqual(env["ARTIFACT_TOKEN"], "tok_secret_xyz")
        XCTAssertEqual(env["CI_MIRROR_URL"], "https://mirror.example.com")
        XCTAssertNil(env["DISABLED_FLAG"])

        // 受保护沙箱安全变量禁止被覆盖
        XCTAssertEqual(env["HOME"], layout.homeURL.path)
        XCTAssertNil(env["DYLD_INSERT_LIBRARIES"])

        // 验证直连模式清除宿主代理环境变量
        let directEnv = envBuilder.buildEnvironment(
            for: layout,
            baseEnvironment: ["PATH": "/usr/bin", "HTTP_PROXY": "http://host-proxy:3128", "https_proxy": "http://host-proxy:3128"],
            proxyConfiguration: ProxyConfiguration(mode: .direct)
        )
        XCTAssertNil(directEnv["HTTP_PROXY"])
        XCTAssertNil(directEnv["https_proxy"])

        // 验证变量名合法性与受保护变量校验
        XCTAssertNotNil(SandboxEnvironmentBuilder.validateCustomEnvironmentKey(""))
        XCTAssertNotNil(SandboxEnvironmentBuilder.validateCustomEnvironmentKey("1INVALID"))
        XCTAssertNotNil(SandboxEnvironmentBuilder.validateCustomEnvironmentKey("HOME"))
        XCTAssertNotNil(SandboxEnvironmentBuilder.validateCustomEnvironmentKey("TMPDIR"))
        XCTAssertNotNil(SandboxEnvironmentBuilder.validateCustomEnvironmentKey("DYLD_LIBRARY_PATH"))
        XCTAssertNil(SandboxEnvironmentBuilder.validateCustomEnvironmentKey("MY_CUSTOM_FLAG_1"))
    }

    func testHTTPClientProxySessionConfigurationAndSecretStoreAndLogRedaction() async throws {
        // 1. URLSessionHTTPClient 代理会话配置构建
        let directConfig = URLSessionHTTPClient.makeSessionConfiguration(
            for: ProxyConfiguration(mode: .direct),
            proxyPassword: nil
        )
        XCTAssertGreaterThan(directConfig.timeoutIntervalForRequest, 0)

        let manualConfig = URLSessionHTTPClient.makeSessionConfiguration(
            for: ProxyConfiguration(
                mode: .manual,
                httpProxy: "http://127.0.0.1:7890",
                httpsProxy: "http://127.0.0.1:7890",
                noProxy: "localhost,127.0.0.1",
                username: "alice"
            ),
            proxyPassword: "secret-password"
        )
        XCTAssertGreaterThan(manualConfig.timeoutIntervalForRequest, 0)

        // 2. 内存版 EnvironmentSecretStore 读写删测试
        let store = InMemoryEnvironmentSecretStore()
        try store.saveProxyPassword("proxy-pass-01")
        XCTAssertEqual(try store.loadProxyPassword(), "proxy-pass-01")
        try store.deleteProxyPassword()
        XCTAssertNil(try store.loadProxyPassword())

        let entryID = UUID()
        try store.saveCustomEnvironmentSecret("env-secret-99", for: entryID)
        XCTAssertEqual(try store.loadCustomEnvironmentSecret(for: entryID), "env-secret-99")
        try store.deleteCustomEnvironmentSecret(for: entryID)
        XCTAssertNil(try store.loadCustomEnvironmentSecret(for: entryID))

        // 3. SessionLogWriter 实时脱敏（含 URL 编码代理密码与长短密钥排序替换）
        let tempRoot = try TestFixtures.makeTempDirectory(prefix: "LogRedactTest")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let logsDir = tempRoot.appendingPathComponent("Logs", isDirectory: true)
        let writer = SessionLogWriter(logsDirectoryURL: logsDir)
        let secrets = ["pass", "pass:word/123", "pass%3Aword%2F123", "tok_secret_xyz"]
        let rawLine = "Connecting via http://u:pass%3Aword%2F123@proxy:8080 raw=pass:word/123 token=tok_secret_xyz"
        let redacted = SessionLogWriter.redact(rawLine, secrets: secrets)

        XCTAssertFalse(redacted.contains("pass:word/123"))
        XCTAssertFalse(redacted.contains("pass%3Aword%2F123"))
        XCTAssertFalse(redacted.contains("tok_secret_xyz"))
        XCTAssertTrue(redacted.contains("***"))

        writer.append(
            runID: "session-redact-test",
            timestamp: Date(),
            level: .info,
            source: "test",
            message: redacted
        )
        writer.finishSession(runID: "session-redact-test")
        await writer.flush()
        let logFile = try writer.logFileURL(for: "session-redact-test")
        let persisted = try String(contentsOf: logFile, encoding: .utf8)
        XCTAssertFalse(persisted.contains("tok_secret_xyz"))
        XCTAssertFalse(persisted.contains("pass%3Aword%2F123"))
    }
}
