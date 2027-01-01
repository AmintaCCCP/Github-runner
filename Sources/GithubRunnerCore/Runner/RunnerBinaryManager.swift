import Foundation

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
            return "No official macOS actions/runner asset found for architecture \(arch.rawValue)."
        case .missingChecksum:
            return "Official actions/runner release is missing a valid SHA-256 checksum; refusing unverified installation."
        case .untrustedDownloadURL(let url):
            return "Refusing to download actions/runner from untrusted URL: \(url.absoluteString)"
        case .invalidReleaseMetadata(let details):
            return "Invalid actions/runner release metadata: \(details)"
        case .checksumMismatch(let expected, let actual):
            return "actions/runner SHA-256 checksum mismatch (expected \(expected), got \(actual))."
        case .extractionFailed(let message):
            return "Failed to extract actions/runner archive: \(message)"
        }
    }
}

public protocol RunnerBinaryManaging: Sendable {
    func ensureRunnerBinary(
        architecture: HostArchitecture,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> InstalledRunnerBinary
}

public final class RunnerBinaryManager: RunnerBinaryManaging, Sendable {
    private let apiClient: any GitHubAPIClient
    private let httpClient: any HTTPClient
    private let processRunner: any ProcessRunner
    private let storagePaths: AppStoragePaths
    private let retainedVersions: Int

    public init(
        apiClient: any GitHubAPIClient,
        httpClient: any HTTPClient = URLSessionHTTPClient(),
        processRunner: any ProcessRunner = FoundationProcessRunner(),
        storagePaths: AppStoragePaths = .defaultMacOSPaths(),
        retainedVersions: Int = AppSettings.defaultRetainedBinaryVersions
    ) {
        self.apiClient = apiClient
        self.httpClient = httpClient
        self.processRunner = processRunner
        self.storagePaths = storagePaths
        self.retainedVersions = max(1, retainedVersions)
    }

    public func ensureRunnerBinary(
        architecture: HostArchitecture = .current,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> InstalledRunnerBinary {
        try storagePaths.ensureDirectoriesExist()

        onProgress?("Checking latest official actions/runner release...")
        let release: GitHubRelease
        do {
            release = try await apiClient.latestActionsRunnerRelease()
        } catch {
            // 离线或限流回退：若本地存在有效缓存版本，自动选择最高语义化版本并清理残留状态
            if let fallback = findLatestCachedBinary(for: architecture) {
                let removed = (try? Self.cleanRuntimeState(in: fallback.directoryURL)) ?? []
                if !removed.isEmpty {
                    onProgress?("Cleaned \(removed.count) residual runner state item(s) from offline cached binary.")
                }
                onProgress?("Offline fallback: using cached actions/runner v\(fallback.version) (\(architecture.rawValue)).")
                return fallback
            }
            throw error
        }

        let version = try Self.validatedVersion(fromTagName: release.tagName)
        let installDir = storagePaths.binariesURL.appendingPathComponent(
            "actions-runner-\(version)-\(architecture.rawValue)",
            isDirectory: true
        )
        try ensureWithinBinariesDirectory(installDir)

        let binary = InstalledRunnerBinary(
            version: version,
            architecture: architecture,
            directoryURL: installDir
        )

        let fm = FileManager.default
        if fm.fileExists(atPath: binary.configScriptURL.path) && fm.fileExists(atPath: binary.runScriptURL.path) {
            let removed = (try? Self.cleanRuntimeState(in: installDir)) ?? []
            if !removed.isEmpty {
                onProgress?("Cleaned \(removed.count) residual runner state item(s) from cached binary directory.")
            }
            onProgress?("Using cached actions/runner v\(version) (\(architecture.rawValue)).")
            return binary
        }

        let suffix = architecture.actionsRunnerAssetSuffix
        guard let asset = release.assets.first(where: {
            $0.name.contains(suffix) && $0.name.hasSuffix(".tar.gz")
        }) else {
            throw RunnerBinaryError.matchingAssetNotFound(architecture)
        }

        try Self.validateAssetName(asset.name)

        guard Self.isTrustedDownloadURL(asset.browserDownloadURL) else {
            throw RunnerBinaryError.untrustedDownloadURL(asset.browserDownloadURL)
        }

        // fail-closed：缺失或无法解析合法 SHA-256 校验和时直接拒绝下载安装
        guard let expectedSHA = extractExpectedSHA256(
            asset: asset,
            releaseBody: release.body,
            architecture: architecture
        ) else {
            throw RunnerBinaryError.missingChecksum
        }

        onProgress?("Downloading \(asset.name)...")
        let archiveData = try await httpClient.download(
            from: asset.browserDownloadURL,
            headers: ["User-Agent": "GithubRunnerMacApp/1.0"]
        )

        onProgress?("Verifying SHA-256 checksum...")
        let actualSHA = SHA256Hasher.hexDigest(of: archiveData)
        guard actualSHA.lowercased() == expectedSHA.lowercased() else {
            throw RunnerBinaryError.checksumMismatch(expected: expectedSHA, actual: actualSHA)
        }

        // 使用本地随机 UUID 文件名，严禁将远程 asset.name 直接拼接到本地路径
        let tempArchive = storagePaths.binariesURL.appendingPathComponent("download-\(UUID().uuidString).tar.gz")
        try ensureWithinBinariesDirectory(tempArchive)
        try archiveData.write(to: tempArchive, options: .atomic)
        defer { try? fm.removeItem(at: tempArchive) }

        let stagingDir = storagePaths.binariesURL.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try ensureWithinBinariesDirectory(stagingDir)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        onProgress?("Extracting actions/runner v\(version)...")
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
            onProgress?("Pruned \(pruned.count) obsolete actions/runner version(s): \(pruned.joined(separator: ", ")).")
        }

        onProgress?("Installed actions/runner v\(version) (\(architecture.rawValue)).")
        return binary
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
            let escapedSuffix = NSRegularExpression.escapedPattern(for: suffix)
            let markerPattern = #"<!--\s*BEGIN\s+SHA\s+"# + escapedSuffix + #"\s*-->\s*([a-fA-F0-9]{64})\s*<!--\s*END\s+SHA\s+"# + escapedSuffix + #"\s*-->"#
            if let regex = try? NSRegularExpression(pattern: markerPattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
               let hashRange = Range(match.range(at: 1), in: body) {
                return String(body[hashRange]).lowercased()
            }
        }

        // 回退匹配包含 asset.name 且附带 64 位十六进制哈希的行
        for line in body.components(separatedBy: .newlines) where line.contains(asset.name) {
            let pattern = #"\b([a-fA-F0-9]{64})\b"#
            if let range = line.range(of: pattern, options: .regularExpression) {
                return String(line[range]).lowercased()
            }
        }
        return nil
    }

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
            throw RunnerBinaryError.invalidReleaseMetadata("Invalid release tag '\(tagName)'")
        }
        return version
    }

    public static func validateAssetName(_ name: String) throws {
        guard !name.isEmpty,
              !name.contains(".."),
              !name.contains("/"),
              !name.contains("\\"),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw RunnerBinaryError.invalidReleaseMetadata("Invalid release asset name '\(name)'")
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
            throw RunnerBinaryError.invalidReleaseMetadata("Path escapes binaries directory: \(targetURL.path)")
        }
        let candidatePath = URL(fileURLWithPath: parentResolved, isDirectory: true)
            .appendingPathComponent(leafName)
            .standardizedFileURL.path
        let expectedPrefix = baseResolved.hasSuffix("/") ? baseResolved : baseResolved + "/"
        guard candidatePath.hasPrefix(expectedPrefix), candidatePath != baseResolved else {
            throw RunnerBinaryError.invalidReleaseMetadata("Path escapes binaries directory: \(targetURL.path)")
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
