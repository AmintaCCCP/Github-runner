import Foundation
import RegexBuilder

public enum RunnerBinaryError: Error, LocalizedError, Equatable, Sendable {
    case matchingAssetNotFound(HostArchitecture)
    case missingChecksum
    case untrustedDownloadURL(URL)
    case invalidReleaseMetadata(String)
    case checksumMismatch(expected: String, actual: String)
    case extractionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .matchingAssetNotFound(let arch):
            return "未在官方 actions/runner 发布版本中找到适用于 \(arch.rawValue) 架构的 macOS 安装包。"
        case .missingChecksum:
            return "官方 actions/runner 发布信息缺少有效的 SHA-256 校验和，已拒绝未经校验的安装。"
        case .untrustedDownloadURL(let url):
            return "已拒绝从不受信任的域名下载 actions/runner：\(url.absoluteString)"
        case .invalidReleaseMetadata(let details):
            return "actions/runner 发布元数据无效：\(details)"
        case .checksumMismatch(let expected, let actual):
            return "actions/runner 安装包 SHA-256 校验不一致（期望 \(expected)，实际 \(actual)）。"
        case .extractionFailed(let message):
            return "解压 actions/runner 安装包失败：\(message)"
        }
    }
}

public protocol RunnerBinaryManaging: Sendable {
    func ensureRunnerBinary(
        architecture: HostArchitecture,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> InstalledRunnerBinary

    func ensureRunnerBinary(
        architecture: HostArchitecture,
        onDownloadProgress: (@Sendable (RunnerBinaryDownloadProgress) -> Void)?
    ) async throws -> InstalledRunnerBinary
}

public extension RunnerBinaryManaging {
    func ensureRunnerBinary(
        architecture: HostArchitecture,
        onDownloadProgress: (@Sendable (RunnerBinaryDownloadProgress) -> Void)?
    ) async throws -> InstalledRunnerBinary {
        try await ensureRunnerBinary(architecture: architecture, onProgress: { message in
            onDownloadProgress?(
                RunnerBinaryDownloadProgress(
                    stage: .downloading,
                    message: message
                )
            )
        })
    }
}

public final class RunnerBinaryManager: RunnerBinaryManaging, Sendable {
    private let apiClient: any GitHubAPIClient
    private let httpClient: any HTTPClient
    private let processRunner: any ProcessRunner
    private let storagePaths: AppStoragePaths
    private let retainedVersions: Int
    private let maxDownloadRetries: Int
    private let downloadTimeoutInterval: TimeInterval
    private let sleepNanoseconds: @Sendable (UInt64) async throws -> Void
    private let jitterFactor: @Sendable () -> Double

    public init(
        apiClient: any GitHubAPIClient,
        httpClient: any HTTPClient = URLSessionHTTPClient(),
        processRunner: any ProcessRunner = FoundationProcessRunner(),
        storagePaths: AppStoragePaths = .defaultMacOSPaths(),
        retainedVersions: Int = AppSettings.defaultRetainedBinaryVersions,
        maxDownloadRetries: Int = 3,
        downloadTimeoutInterval: TimeInterval = 300,
        sleepNanoseconds: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(for: .nanoseconds($0)) },
        jitterFactor: @escaping @Sendable () -> Double = { Double.random(in: 0.75...1.25) }
    ) {
        self.apiClient = apiClient
        self.httpClient = httpClient
        self.processRunner = processRunner
        self.storagePaths = storagePaths
        self.retainedVersions = max(1, retainedVersions)
        self.maxDownloadRetries = max(0, maxDownloadRetries)
        self.downloadTimeoutInterval = max(10, downloadTimeoutInterval)
        self.sleepNanoseconds = sleepNanoseconds
        self.jitterFactor = jitterFactor
    }

    public func ensureRunnerBinary(
        architecture: HostArchitecture = .current,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> InstalledRunnerBinary {
        try await ensureRunnerBinary(architecture: architecture, onDownloadProgress: { progress in
            onProgress?(progress.message)
        })
    }

    public func ensureRunnerBinary(
        architecture: HostArchitecture = .current,
        onDownloadProgress: (@Sendable (RunnerBinaryDownloadProgress) -> Void)?
    ) async throws -> InstalledRunnerBinary {
        try Task.checkCancellation()
        try storagePaths.ensureDirectoriesExist()

        let emit: @Sendable (RunnerBinaryDownloadProgress) -> Void = { progress in
            onDownloadProgress?(progress)
        }

        emit(
            RunnerBinaryDownloadProgress(
                stage: .checkingRelease,
                message: "正在检查官方 actions/runner 最新版本..."
            )
        )

        let release: GitHubRelease
        do {
            release = try await apiClient.latestActionsRunnerRelease()
        } catch {
            if error is CancellationError {
                emit(RunnerBinaryDownloadProgress(stage: .cancelled, message: "已取消运行器版本检查。"))
                throw error
            }
            if let fallback = fallbackToCachedBinaryIfAvailable(
                architecture: architecture,
                reason: "获取最新版本信息失败（\(error.localizedDescription)）",
                emit: emit
            ) {
                return fallback
            }
            emit(RunnerBinaryDownloadProgress(stage: .failed, message: "获取运行器版本失败：\(error.localizedDescription)"))
            throw error
        }

        let version: String
        let installDir: URL
        do {
            version = try Self.validatedVersion(fromTagName: release.tagName)
            installDir = storagePaths.binariesURL.appendingPathComponent(
                "actions-runner-\(version)-\(architecture.rawValue)",
                isDirectory: true
            )
            try ensureWithinBinariesDirectory(installDir)
        } catch {
            if let fallback = fallbackToCachedBinaryIfAvailable(
                architecture: architecture,
                reason: "发布版本元数据异常（\(error.localizedDescription)）",
                emit: emit
            ) {
                return fallback
            }
            emit(RunnerBinaryDownloadProgress(stage: .failed, message: error.localizedDescription))
            throw error
        }

        let binary = InstalledRunnerBinary(
            version: version,
            architecture: architecture,
            directoryURL: installDir
        )

        let fm = FileManager.default
        if fm.fileExists(atPath: binary.configScriptURL.path) && fm.fileExists(atPath: binary.runScriptURL.path) {
            let removed = (try? Self.cleanRuntimeState(in: installDir)) ?? []
            if !removed.isEmpty {
                emit(
                    RunnerBinaryDownloadProgress(
                        version: version,
                        stage: .checkingRelease,
                        message: "已从本地缓存运行器目录清理 \(removed.count) 项残留运行状态。"
                    )
                )
            }
            emit(
                RunnerBinaryDownloadProgress(
                    version: version,
                    stage: .completed,
                    progressFraction: 1.0,
                    message: "正在使用本地缓存的 actions/runner v\(version)（\(architecture.rawValue)）。"
                )
            )
            return binary
        }

        let asset: GitHubReleaseAsset
        let expectedSHA: String
        do {
            let suffix = architecture.actionsRunnerAssetSuffix
            guard let matched = release.assets.first(where: {
                $0.name.contains(suffix) && $0.name.hasSuffix(".tar.gz")
            }) else {
                throw RunnerBinaryError.matchingAssetNotFound(architecture)
            }
            asset = matched
            try Self.validateAssetName(asset.name)
            guard Self.isTrustedDownloadURL(asset.browserDownloadURL) else {
                throw RunnerBinaryError.untrustedDownloadURL(asset.browserDownloadURL)
            }
            // fail-closed：缺失或无法解析合法 SHA-256 校验和时直接拒绝下载安装
            guard let parsedSHA = extractExpectedSHA256(
                asset: asset,
                releaseBody: release.body,
                architecture: architecture
            ) else {
                throw RunnerBinaryError.missingChecksum
            }
            expectedSHA = parsedSHA
        } catch {
            if let fallback = fallbackToCachedBinaryIfAvailable(
                architecture: architecture,
                reason: "发布包校验元数据不完整（\(error.localizedDescription)）",
                emit: emit
            ) {
                return fallback
            }
            emit(RunnerBinaryDownloadProgress(version: version, stage: .failed, message: error.localizedDescription))
            throw error
        }

        // 使用本地随机 UUID 文件名，严禁将远程 asset.name 直接拼接到本地路径
        let tempArchive = storagePaths.binariesURL.appendingPathComponent("download-\(UUID().uuidString).tar.gz")
        try ensureWithinBinariesDirectory(tempArchive)
        defer { try? fm.removeItem(at: tempArchive) }

        do {
            try await downloadArchiveWithRetry(
                asset: asset,
                version: version,
                destinationURL: tempArchive,
                emit: emit
            )

            try Task.checkCancellation()
            emit(
                RunnerBinaryDownloadProgress(
                    version: version,
                    stage: .verifying,
                    downloadedBytes: asset.size,
                    totalBytes: asset.size > 0 ? asset.size : nil,
                    progressFraction: 1.0,
                    message: "正在分块校验 actions/runner v\(version) 安装包 SHA-256 完整性..."
                )
            )

            let actualSHA = try await SHA256Hasher.hexDigestAsync(ofFileAt: tempArchive)
            guard actualSHA.lowercased() == expectedSHA.lowercased() else {
                throw RunnerBinaryError.checksumMismatch(expected: expectedSHA, actual: actualSHA)
            }

            try Task.checkCancellation()
            let stagingDir = storagePaths.binariesURL.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
            try ensureWithinBinariesDirectory(stagingDir)
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: stagingDir) }

            emit(
                RunnerBinaryDownloadProgress(
                    version: version,
                    stage: .extracting,
                    progressFraction: 1.0,
                    message: "正在解压 actions/runner v\(version) 安装包..."
                )
            )

            let tarResult = try await processRunner.run(
                executablePath: "/usr/bin/tar",
                arguments: ["-xzf", tempArchive.path, "-C", stagingDir.path]
            )
            guard tarResult.isSuccess else {
                throw RunnerBinaryError.extractionFailed(tarResult.stderr)
            }

            try ensureWithinBinariesDirectory(installDir)
            if fm.fileExists(atPath: installDir.path) {
                try fm.removeItem(at: installDir)
            }
            try fm.moveItem(at: stagingDir, to: installDir)

            // 升级后自动裁剪旧版本，默认仅保留最近 2 个版本
            let pruned = pruneOldBinaries(keepingDirectoryName: installDir.lastPathComponent, architecture: architecture)
            if !pruned.isEmpty {
                emit(
                    RunnerBinaryDownloadProgress(
                        version: version,
                        stage: .extracting,
                        progressFraction: 1.0,
                        message: "已自动清理 \(pruned.count) 个旧版 actions/runner：\(pruned.joined(separator: "、"))。"
                    )
                )
            }

            emit(
                RunnerBinaryDownloadProgress(
                    version: version,
                    stage: .completed,
                    progressFraction: 1.0,
                    message: "已安装并就绪 actions/runner v\(version)（\(architecture.rawValue)）。"
                )
            )
            return binary
        } catch {
            try? fm.removeItem(at: tempArchive)
            if error is CancellationError {
                emit(
                    RunnerBinaryDownloadProgress(
                        version: version,
                        stage: .cancelled,
                        message: "已取消下载 actions/runner v\(version)，并清理临时文件。"
                    )
                )
                throw error
            }
            if let fallback = fallbackToCachedBinaryIfAvailable(
                architecture: architecture,
                reason: "下载、校验或解压失败（\(error.localizedDescription)）",
                emit: emit
            ) {
                return fallback
            }
            emit(
                RunnerBinaryDownloadProgress(
                    version: version,
                    stage: .failed,
                    message: "运行器准备失败：\(error.localizedDescription)"
                )
            )
            throw error
        }
    }

    private func downloadArchiveWithRetry(
        asset: GitHubReleaseAsset,
        version: String,
        destinationURL: URL,
        emit: @escaping @Sendable (RunnerBinaryDownloadProgress) -> Void
    ) async throws {
        let maxRetries = self.maxDownloadRetries
        let totalAttempts = maxRetries + 1
        let expectedSize: Int64? = asset.size > 0 ? asset.size : nil
        var lastError: Error?

        for attempt in 1...totalAttempts {
            try Task.checkCancellation()
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try? FileManager.default.removeItem(at: destinationURL)
            }

            let attemptMessage: String
            if attempt == 1 {
                attemptMessage = "正在下载 actions/runner v\(version)（\(asset.name)）..."
            } else {
                attemptMessage = "正在第 \(attempt)/\(totalAttempts) 次重试下载 actions/runner v\(version)..."
            }

            emit(
                RunnerBinaryDownloadProgress(
                    version: version,
                    stage: .downloading,
                    downloadedBytes: 0,
                    totalBytes: expectedSize,
                    progressFraction: 0,
                    retryAttempt: attempt - 1,
                    maxRetryAttempts: maxRetries,
                    message: attemptMessage
                )
            )

            do {
                try await httpClient.downloadToFile(
                    from: asset.browserDownloadURL,
                    to: destinationURL,
                    headers: ["User-Agent": "GithubRunnerMacApp/1.0"],
                    timeoutInterval: downloadTimeoutInterval
                ) { downloaded, reportedTotal in
                    let total = reportedTotal ?? expectedSize
                    let pctText: String
                    if let total, total > 0 {
                        let pct = Int((min(1.0, Double(downloaded) / Double(total)) * 100.0).rounded())
                        pctText = "（\(pct)%）"
                    } else {
                        pctText = ""
                    }
                    emit(
                        RunnerBinaryDownloadProgress(
                            version: version,
                            stage: .downloading,
                            downloadedBytes: downloaded,
                            totalBytes: total,
                            retryAttempt: attempt - 1,
                            maxRetryAttempts: maxRetries,
                            message: "正在下载 actions/runner v\(version)\(pctText)..."
                        )
                    )
                }
                return
            } catch {
                try? FileManager.default.removeItem(at: destinationURL)
                if error is CancellationError {
                    throw error
                }
                lastError = error
                guard attempt < totalAttempts, Self.isTransientDownloadError(error) else {
                    throw error
                }

                let baseSeconds = min(16.0, pow(2.0, Double(attempt - 1)))
                let jitteredSeconds = max(0.2, baseSeconds * jitterFactor())
                let waitSecondsInt = max(1, Int(jitteredSeconds.rounded()))
                emit(
                    RunnerBinaryDownloadProgress(
                        version: version,
                        stage: .downloading,
                        downloadedBytes: 0,
                        totalBytes: expectedSize,
                        progressFraction: 0,
                        retryAttempt: attempt,
                        maxRetryAttempts: maxRetries,
                        message: "下载临时中断，约 \(waitSecondsInt) 秒后进行第 \(attempt + 1)/\(totalAttempts) 次重试..."
                    )
                )
                try await sleepNanoseconds(UInt64(jitteredSeconds * 1_000_000_000))
            }
        }

        throw lastError ?? RunnerBinaryError.extractionFailed("未知下载错误")
    }

    private func fallbackToCachedBinaryIfAvailable(
        architecture: HostArchitecture,
        reason: String,
        emit: @Sendable (RunnerBinaryDownloadProgress) -> Void
    ) -> InstalledRunnerBinary? {
        guard let fallback = findLatestCachedBinary(for: architecture) else {
            return nil
        }
        let removed = (try? Self.cleanRuntimeState(in: fallback.directoryURL)) ?? []
        if !removed.isEmpty {
            emit(
                RunnerBinaryDownloadProgress(
                    version: fallback.version,
                    stage: .fallbackToCache,
                    progressFraction: 1.0,
                    message: "已从本地缓存运行器清理 \(removed.count) 项残留状态。",
                    fallbackReason: reason
                )
            )
        }
        emit(
            RunnerBinaryDownloadProgress(
                version: fallback.version,
                stage: .fallbackToCache,
                progressFraction: 1.0,
                message: "已回退使用本地缓存的 actions/runner v\(fallback.version)（\(architecture.rawValue)）。原因：\(reason)",
                fallbackReason: reason
            )
        )
        return fallback
    }

    /// 区分瞬时网络/服务错误与确定性错误（404、域名不信任、缺少校验和等不重试）。
    public static func isTransientDownloadError(_ error: Error) -> Bool {
        if error is CancellationError || error is RunnerBinaryError {
            return false
        }
        if let apiError = error as? GitHubAPIError {
            switch apiError {
            case .rateLimited:
                return true
            case .httpError(let statusCode, _):
                return statusCode == 429 || (500...599).contains(statusCode)
            case .unauthorized, .missingRequiredScopes, .notFound, .invalidURL, .decodingError:
                return false
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut,
                 .networkConnectionLost,
                 .cannotFindHost,
                 .cannotConnectToHost,
                 .dnsLookupFailed,
                 .notConnectedToInternet,
                 .internationalRoamingOff,
                 .callIsActive,
                 .dataNotAllowed:
                return true
            default:
                return false
            }
        }
        return false
    }

    public func extractExpectedSHA256(asset: GitHubReleaseAsset, releaseBody: String?) -> String? {
        extractExpectedSHA256(asset: asset, releaseBody: releaseBody, architecture: nil)
    }

    public func extractExpectedSHA256(
        asset: GitHubReleaseAsset,
        releaseBody: String?,
        architecture: HostArchitecture?
    ) -> String? {
        if let digest = asset.digest {
            let trimmed = digest.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("sha256:") {
                let hashPart = String(trimmed.dropFirst("sha256:".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if Self.isValidSHA256Hex(hashPart) {
                    return hashPart.lowercased()
                }
            }
        }

        guard let body = releaseBody else { return nil }

        // 优先匹配官方 actions/runner 发布说明中的 <!-- BEGIN SHA <suffix> -->...<!-- END SHA <suffix> --> 块
        let inferredSuffix: String?
        if let architecture {
            inferredSuffix = architecture.actionsRunnerAssetSuffix
        } else if asset.name.contains(HostArchitecture.arm64.actionsRunnerAssetSuffix) {
            inferredSuffix = HostArchitecture.arm64.actionsRunnerAssetSuffix
        } else if asset.name.contains(HostArchitecture.x64.actionsRunnerAssetSuffix) {
            inferredSuffix = HostArchitecture.x64.actionsRunnerAssetSuffix
        } else {
            inferredSuffix = nil
        }

        if let suffix = inferredSuffix {
            let markerRegex = Regex {
                "<!--"
                ZeroOrMore(.whitespace)
                "BEGIN"
                OneOrMore(.whitespace)
                "SHA"
                OneOrMore(.whitespace)
                suffix
                ZeroOrMore(.whitespace)
                "-->"
                ZeroOrMore(.whitespace)
                Capture {
                    Repeat(count: 64) {
                        CharacterClass(.hexDigit)
                    }
                }
                ZeroOrMore(.whitespace)
                "<!--"
                ZeroOrMore(.whitespace)
                "END"
                OneOrMore(.whitespace)
                "SHA"
                OneOrMore(.whitespace)
                suffix
                ZeroOrMore(.whitespace)
                "-->"
            }.ignoresCase()
            if let match = body.firstMatch(of: markerRegex) {
                return String(match.output.1).lowercased()
            }
        }

        // 回退匹配包含 asset.name 且附带 64 位十六进制哈希的行
        for line in body.components(separatedBy: .newlines) where line.contains(asset.name) {
            if let match = line.firstMatch(of: Self.sha256HexRegex) {
                return String(match.output).lowercased()
            }
        }
        return nil
    }

    private static let sha256HexRegex = #/\b[a-fA-F0-9]{64}\b/#

    // MARK: - 安全校验与缓存管理

    public static func isTrustedDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        if host == "github.com" {
            return true
        }
        let trustedSuffix = ".githubusercontent.com"
        return host.hasSuffix(trustedSuffix) && host.count > trustedSuffix.count
    }

    public static func validatedVersion(fromTagName tagName: String) throws -> String {
        let trimmed = tagName.trimmingCharacters(in: .whitespacesAndNewlines)
        let version: String
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            version = String(trimmed.dropFirst())
        } else {
            version = trimmed
        }

        guard !version.isEmpty,
              !version.contains(".."),
              !version.contains("/"),
              !version.contains("\\"),
              version.range(of: #"^[0-9]+(\.[0-9]+)*(-[A-Za-z0-9._-]+)?$"#, options: .regularExpression) != nil else {
            throw RunnerBinaryError.invalidReleaseMetadata("无效的发布版本标签“\(tagName)”")
        }
        return version
    }

    public static func validateAssetName(_ name: String) throws {
        guard !name.isEmpty,
              !name.contains(".."),
              !name.contains("/"),
              !name.contains("\\"),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw RunnerBinaryError.invalidReleaseMetadata("无效的发布安装包文件名“\(name)”")
        }
    }

    private static func isValidSHA256Hex(_ candidate: String) -> Bool {
        candidate.count == 64 && candidate.range(of: #"^[a-fA-F0-9]{64}$"#, options: .regularExpression) != nil
    }

    private func ensureWithinBinariesDirectory(_ targetURL: URL) throws {
        let baseResolved = storagePaths.binariesURL.standardizedFileURL.resolvingSymlinksInPath().path
        let parentResolved = targetURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
        let leafName = targetURL.lastPathComponent
        guard !leafName.isEmpty, leafName != ".", leafName != "..", !leafName.contains("/"), !leafName.contains("\\") else {
            throw RunnerBinaryError.invalidReleaseMetadata("路径超出运行器二进制目录边界：\(targetURL.path)")
        }
        let candidatePath = URL(fileURLWithPath: parentResolved, isDirectory: true)
            .appendingPathComponent(leafName)
            .standardizedFileURL.path
        let expectedPrefix = baseResolved.hasSuffix("/") ? baseResolved : baseResolved + "/"
        guard candidatePath.hasPrefix(expectedPrefix), candidatePath != baseResolved else {
            throw RunnerBinaryError.invalidReleaseMetadata("路径超出运行器二进制目录边界：\(targetURL.path)")
        }
    }

    public func findLatestCachedBinary(for architecture: HostArchitecture) -> InstalledRunnerBinary? {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: storagePaths.binariesURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let archSuffix = "-\(architecture.rawValue)"
        var candidates: [InstalledRunnerBinary] = []
        for url in contents {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            guard values?.isDirectory == true else { continue }
            let name = url.lastPathComponent
            guard name.hasPrefix("actions-runner-"), name.hasSuffix(archSuffix) else { continue }
            let start = name.index(name.startIndex, offsetBy: "actions-runner-".count)
            let end = name.index(name.endIndex, offsetBy: -archSuffix.count)
            guard start < end else { continue }
            let version = String(name[start..<end])
            let binary = InstalledRunnerBinary(version: version, architecture: architecture, directoryURL: url)
            if fm.fileExists(atPath: binary.configScriptURL.path),
               fm.fileExists(atPath: binary.runScriptURL.path) {
                candidates.append(binary)
            }
        }

        return candidates.sorted {
            $0.version.compare($1.version, options: .numeric) == .orderedDescending
        }.first
    }

    @discardableResult
    public func pruneOldBinaries(
        keepingDirectoryName: String,
        architecture: HostArchitecture,
        maxRetained: Int? = nil
    ) -> [String] {
        let storageManager = StorageManager(paths: storagePaths)
        let result = storageManager.pruneOldBinaryDirectories(
            keepingDirectoryName: keepingDirectoryName,
            maxRetainedPerArchitecture: max(1, maxRetained ?? retainedVersions)
        )
        return result.removedNames.filter { $0.hasSuffix("-\(architecture.rawValue)") }
    }

    /// Exact top-level filenames/directories created at runtime by `actions/runner` during
    /// configuration or job execution that must never remain in the shared binary cache.
    private static let exactRuntimeStateNames: Set<String> = [
        ".runner",
        ".credentials",
        ".credentials_rsaparams",
        ".env",
        ".path",
        ".service",
        "_diag",
        "_work"
    ]

    /// Returns true if a top-level entry in an `actions/runner` directory is mutable
    /// configuration or runtime state rather than part of the immutable runner distribution.
    public static func isRuntimeStateItemName(_ name: String) -> Bool {
        if exactRuntimeStateNames.contains(name) {
            return true
        }
        if name.hasPrefix(".runner") || name.hasPrefix(".credentials") || name.hasSuffix(".rsaparams") {
            return true
        }
        return false
    }

    /// Proactively removes any residual `actions/runner` config/runtime state files from a
    /// shared binary cache directory (self-healing caches polluted by older builds).
    @discardableResult
    public static func cleanRuntimeState(in binaryDirectory: URL) throws -> [String] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: binaryDirectory.path) else { return [] }
        let items = try fm.contentsOfDirectory(at: binaryDirectory, includingPropertiesForKeys: nil)
        var removed: [String] = []
        for item in items {
            let name = item.lastPathComponent
            guard isRuntimeStateItemName(name) else { continue }
            do {
                try fm.removeItem(at: item)
                removed.append(name)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // Already removed; safe to ignore.
            }
        }
        return removed.sorted()
    }
}
