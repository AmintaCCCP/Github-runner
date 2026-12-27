import Foundation

public enum RunnerBinaryError: Error, LocalizedError, Equatable, Sendable {
    case matchingAssetNotFound(HostArchitecture)
    case checksumMismatch(expected: String, actual: String)
    case extractionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .matchingAssetNotFound(let arch):
            return "No official macOS actions/runner asset found for architecture \(arch.rawValue)."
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

    public init(
        apiClient: any GitHubAPIClient,
        httpClient: any HTTPClient = URLSessionHTTPClient(),
        processRunner: any ProcessRunner = FoundationProcessRunner(),
        storagePaths: AppStoragePaths = .defaultMacOSPaths()
    ) {
        self.apiClient = apiClient
        self.httpClient = httpClient
        self.processRunner = processRunner
        self.storagePaths = storagePaths
    }

    public func ensureRunnerBinary(
        architecture: HostArchitecture = .current,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> InstalledRunnerBinary {
        try storagePaths.ensureDirectoriesExist()

        onProgress?("Checking latest official actions/runner release...")
        let release = try await apiClient.latestActionsRunnerRelease()
        let version = release.tagName.trimmingCharacters(in: CharacterSet(charactersIn: "v"))
        let installDir = storagePaths.binariesURL.appendingPathComponent(
            "actions-runner-\(version)-\(architecture.rawValue)",
            isDirectory: true
        )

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

        onProgress?("Downloading \(asset.name)...")
        let archiveData = try await httpClient.download(
            from: asset.browserDownloadURL,
            headers: ["User-Agent": "GithubRunnerMacApp/1.0"]
        )

        // Verify SHA-256 digest if GitHub release asset provides one or release notes list it
        if let expectedSHA = extractExpectedSHA256(asset: asset, releaseBody: release.body) {
            onProgress?("Verifying SHA-256 checksum...")
            let actualSHA = SHA256Hasher.hexDigest(of: archiveData)
            guard actualSHA.lowercased() == expectedSHA.lowercased() else {
                throw RunnerBinaryError.checksumMismatch(expected: expectedSHA, actual: actualSHA)
            }
        }

        let tempArchive = storagePaths.binariesURL.appendingPathComponent("\(asset.name).download")
        try archiveData.write(to: tempArchive, options: .atomic)
        defer { try? fm.removeItem(at: tempArchive) }

        let stagingDir = storagePaths.binariesURL.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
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

        if fm.fileExists(atPath: installDir.path) {
            try fm.removeItem(at: installDir)
        }
        try fm.moveItem(at: stagingDir, to: installDir)

        onProgress?("Installed actions/runner v\(version) (\(architecture.rawValue)).")
        return binary
    }

    public func extractExpectedSHA256(asset: GitHubReleaseAsset, releaseBody: String?) -> String? {
        if let digest = asset.digest {
            let cleaned = digest.replacingOccurrences(of: "sha256:", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.count == 64 {
                return cleaned
            }
        }

        guard let body = releaseBody else { return nil }
        // GitHub actions/runner release notes include lines like:
        // <!-- BEGIN SHA osx-arm64 -->deadbeef...<!-- END SHA osx-arm64 -->
        // or `actions-runner-osx-arm64-2.x.y.tar.gz` paired with a 64-hex hash
        for line in body.components(separatedBy: .newlines) where line.contains(asset.name) {
            let pattern = #"\b([a-fA-F0-9]{64})\b"#
            if let range = line.range(of: pattern, options: .regularExpression) {
                return String(line[range])
            }
        }
        return nil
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
