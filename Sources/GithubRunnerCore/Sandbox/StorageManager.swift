import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 存储路径与运行标识安全校验错误。
public enum StorageSecurityError: Error, LocalizedError, Equatable, Sendable {
    case invalidRunID(String)
    case pathTraversalDetected(runID: String, resolvedPath: String, allowedBasePath: String)
    case symlinkTargetNotAllowed(runID: String, path: String)

    public var errorDescription: String? {
        switch self {
        case .invalidRunID(let runID):
            return "非法的运行标识（runID）：\"\(runID)\"。仅允许以字母或数字开头、长度不超过 128 且仅包含字母、数字、点号、下划线与连字符的单段标识符。"
        case .pathTraversalDetected(let runID, let resolvedPath, let allowedBasePath):
            return "检测到路径越界风险（runID: \(runID)）：解析路径 \(resolvedPath) 超出允许目录 \(allowedBasePath)。"
        case .symlinkTargetNotAllowed(let runID, let path):
            return "拒绝删除符号链接目标（runID: \(runID)）：\(path) 为符号链接，已阻止以防越界删除外部目录。"
        }
    }
}

public struct AppStoragePaths: Equatable, Sendable {
    public let baseURL: URL
    public let binariesURL: URL
    public let sandboxesURL: URL
    public let logsURL: URL

    public init(baseURL: URL) {
        self.baseURL = baseURL
        self.binariesURL = baseURL.appendingPathComponent("Binaries", isDirectory: true)
        self.sandboxesURL = baseURL.appendingPathComponent("Sandboxes", isDirectory: true)
        self.logsURL = baseURL.appendingPathComponent("Logs", isDirectory: true)
    }

    public static func defaultMacOSPaths() -> AppStoragePaths {
        let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches", isDirectory: true)
        return AppStoragePaths(baseURL: cachesDir.appendingPathComponent("GithubRunner", isDirectory: true))
    }

    public func ensureDirectoriesExist() throws {
        let fm = FileManager.default
        for url in [baseURL, binariesURL, sandboxesURL, logsURL] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }
}

public struct DiskSpacePreflightResult: Equatable, Sendable {
    public let isSufficient: Bool
    public let availableBytes: Int64?
    public let requiredBytes: Int64
    public let cleanupResult: CleanupResult?

    public init(
        isSufficient: Bool,
        availableBytes: Int64?,
        requiredBytes: Int64,
        cleanupResult: CleanupResult? = nil
    ) {
        self.isSufficient = isSufficient
        self.availableBytes = availableBytes
        self.requiredBytes = requiredBytes
        self.cleanupResult = cleanupResult
    }
}

public final class StorageManager: Sendable {
    public static let bytesPerGiB: Int64 = 1_073_741_824
    public static let defaultMinFreeDiskSpaceBytes: Int64 = 5 * bytesPerGiB
    public static let maxRunIDLength: Int = 128

    /// 校验运行标识是否为单段安全标识符（匹配 `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`，显式拒绝空串、`.`、`..`、`/`、`\` 与 NUL）。
    public static func isValidRunID(_ runID: String) -> Bool {
        guard !runID.isEmpty,
              runID.count <= maxRunIDLength,
              runID != ".",
              runID != "..",
              !runID.contains("/"),
              !runID.contains("\\"),
              !runID.contains("\0") else {
            return false
        }

        let scalars = runID.unicodeScalars
        guard let first = scalars.first, isASCIIAlphanumeric(first) else {
            return false
        }
        for scalar in scalars.dropFirst() {
            let valid = isASCIIAlphanumeric(scalar)
                || scalar == "."
                || scalar == "_"
                || scalar == "-"
            if !valid {
                return false
            }
        }
        return true
    }

    @discardableResult
    public static func validateRunID(_ runID: String) throws -> String {
        guard isValidRunID(runID) else {
            throw StorageSecurityError.invalidRunID(runID)
        }
        return runID
    }

    /// 校验 `runID` 并解析位于 `baseDirectory` 之内的安全子路径，防止路径穿越或符号链接逃逸。
    public static func resolvedPath(
        forRunID runID: String,
        under baseDirectory: URL,
        isDirectory: Bool = true,
        pathExtension: String? = nil
    ) throws -> URL {
        let validated = try validateRunID(runID)
        let componentName: String
        if let pathExtension, !pathExtension.isEmpty {
            componentName = "\(validated).\(pathExtension)"
        } else {
            componentName = validated
        }

        let candidateURL = baseDirectory.appendingPathComponent(componentName, isDirectory: isDirectory)
        let standardizedBase = normalizePathWithoutTrailingSlash(baseDirectory.standardizedFileURL.path)
        let standardizedCandidate = normalizePathWithoutTrailingSlash(candidateURL.standardizedFileURL.path)
        guard isStrictChildPath(standardizedCandidate, of: standardizedBase) else {
            throw StorageSecurityError.pathTraversalDetected(
                runID: runID,
                resolvedPath: standardizedCandidate,
                allowedBasePath: standardizedBase
            )
        }

        let resolvedBase = normalizePathWithoutTrailingSlash(baseDirectory.resolvingSymlinksInPath().standardizedFileURL.path)
        let resolvedCandidate = normalizePathWithoutTrailingSlash(candidateURL.resolvingSymlinksInPath().standardizedFileURL.path)
        guard isStrictChildPath(resolvedCandidate, of: resolvedBase) else {
            throw StorageSecurityError.pathTraversalDetected(
                runID: runID,
                resolvedPath: resolvedCandidate,
                allowedBasePath: resolvedBase
            )
        }

        return candidateURL
    }

    /// 使用 POSIX `lstat` 检测路径自身是否为符号链接（不跟随链接目标）。
    public static func isSymbolicLink(atPath path: String) -> Bool {
        #if canImport(Darwin) || canImport(Glibc)
        var status = stat()
        guard lstat(path, &status) == 0 else {
            return false
        }
        return (status.st_mode & S_IFMT) == S_IFLNK
        #else
        return false
        #endif
    }

    private static func isASCIIAlphanumeric(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        return (value >= 0x30 && value <= 0x39)
            || (value >= 0x41 && value <= 0x5A)
            || (value >= 0x61 && value <= 0x7A)
    }

    private static func normalizePathWithoutTrailingSlash(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private static func isStrictChildPath(_ candidate: String, of base: String) -> Bool {
        if base == "/" {
            return candidate.count > 1 && candidate.hasPrefix("/")
        }
        return candidate.hasPrefix(base + "/")
    }

    public let paths: AppStoragePaths
    private let volumeAvailableBytesProvider: (@Sendable () -> Int64?)?

    public init(
        paths: AppStoragePaths = .defaultMacOSPaths(),
        volumeAvailableBytesProvider: (@Sendable () -> Int64?)? = nil
    ) {
        self.paths = paths
        self.volumeAvailableBytesProvider = volumeAvailableBytesProvider
    }

    public func volumeAvailableBytes() -> Int64? {
        if let volumeAvailableBytesProvider {
            return volumeAvailableBytesProvider()
        }
        let fm = FileManager.default
        var candidate = paths.baseURL
        while !fm.fileExists(atPath: candidate.path) {
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path { break }
            candidate = parent
        }
        #if os(macOS)
        if let values = try? candidate.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
            if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
                return important
            }
            if let capacity = values.volumeAvailableCapacity {
                return Int64(capacity)
            }
        }
        #else
        if let values = try? candidate.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let capacity = values.volumeAvailableCapacity {
            return Int64(capacity)
        }
        #endif
        return nil
    }

    public func computeStorageBreakdown(
        activeRunIDs: Set<String> = [],
        shouldCancel: () -> Bool = { false }
    ) -> StorageBreakdown {
        guard !shouldCancel() else {
            return StorageBreakdown()
        }
        let binariesBytes = directorySize(at: paths.binariesURL, shouldCancel: shouldCancel)
        guard !shouldCancel() else {
            return StorageBreakdown(runnerBinariesBytes: binariesBytes)
        }
        let logsBytes = directorySize(at: paths.logsURL, shouldCancel: shouldCancel)
        guard !shouldCancel() else {
            return StorageBreakdown(runnerBinariesBytes: binariesBytes, logsBytes: logsBytes)
        }

        var activeBytes: Int64 = 0
        var reclaimableBytes: Int64 = 0
        var sandboxes: [SandboxDirectoryInfo] = []

        let fm = FileManager.default
        if let contents = try? fm.contentsOfDirectory(
            at: paths.sandboxesURL,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in contents {
                if shouldCancel() { break }
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
                guard values?.isDirectory == true else { continue }
                let runID = url.lastPathComponent
                let size = directorySize(at: url, shouldCancel: shouldCancel)
                if shouldCancel() { break }
                let isActive = activeRunIDs.contains(runID)
                if isActive {
                    activeBytes += size
                } else {
                    reclaimableBytes += size
                }
                sandboxes.append(
                    SandboxDirectoryInfo(
                        runID: runID,
                        url: url,
                        sizeBytes: size,
                        modifiedAt: values?.contentModificationDate,
                        isActive: isActive
                    )
                )
            }
        }

        sandboxes.sort { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }

        return StorageBreakdown(
            runnerBinariesBytes: binariesBytes,
            activeSandboxesBytes: activeBytes,
            reclaimableSandboxesBytes: reclaimableBytes,
            logsBytes: logsBytes,
            sandboxes: sandboxes,
            volumeAvailableBytes: shouldCancel() ? nil : volumeAvailableBytes()
        )
    }

    /// 启动前磁盘空间预检：当剩余空间低于阈值（默认 5 GB）时先尝试自动回收非活跃沙箱与旧版本二进制。
    public func preflightDiskSpace(
        minFreeBytes: Int64 = StorageManager.defaultMinFreeDiskSpaceBytes,
        activeRunIDs: Set<String> = [],
        currentBinaryDirectoryName: String? = nil,
        retainedBinaryVersions: Int = AppSettings.defaultRetainedBinaryVersions
    ) -> DiskSpacePreflightResult {
        guard minFreeBytes > 0 else {
            return DiskSpacePreflightResult(
                isSufficient: true,
                availableBytes: volumeAvailableBytes(),
                requiredBytes: minFreeBytes
            )
        }
        guard let initialAvailable = volumeAvailableBytes() else {
            return DiskSpacePreflightResult(
                isSufficient: true,
                availableBytes: nil,
                requiredBytes: minFreeBytes
            )
        }
        if initialAvailable >= minFreeBytes {
            return DiskSpacePreflightResult(
                isSufficient: true,
                availableBytes: initialAvailable,
                requiredBytes: minFreeBytes
            )
        }

        // 先按 LRU 回收所有非活跃沙箱并裁剪旧版本二进制
        let cleanup = reclaimByPolicy(
            activeRunIDs: activeRunIDs,
            maxBudgetBytes: 0,
            retentionDays: 0,
            currentBinaryDirectoryName: currentBinaryDirectoryName,
            retainedBinaryVersions: retainedBinaryVersions
        )
        let afterAvailable = volumeAvailableBytes()
        let sufficient = (afterAvailable ?? 0) >= minFreeBytes
        return DiskSpacePreflightResult(
            isSufficient: sufficient,
            availableBytes: afterAvailable,
            requiredBytes: minFreeBytes,
            cleanupResult: cleanup
        )
    }

    /// 按保留天数与空间配额上限自动回收非活跃沙箱（LRU：优先淘汰最旧的非活跃沙箱），并裁剪旧版二进制目录。
    @discardableResult
    public func reclaimByPolicy(
        activeRunIDs: Set<String> = [],
        maxBudgetBytes: Int64,
        retentionDays: Int,
        currentBinaryDirectoryName: String? = nil,
        retainedBinaryVersions: Int = AppSettings.defaultRetainedBinaryVersions,
        now: Date = Date()
    ) -> CleanupResult {
        let fm = FileManager.default
        var removedSandboxes: [String] = []
        var skippedActive: [String] = []
        var removedBinaries: [String] = []
        var reclaimed: Int64 = 0
        var errors: [String] = []

        // 1. 裁剪旧版 actions/runner 二进制目录（保护当前使用版本及最近 N 个版本）
        let pruned = pruneOldBinaryDirectories(
            keepingDirectoryName: currentBinaryDirectoryName,
            maxRetainedPerArchitecture: max(1, retainedBinaryVersions)
        )
        removedBinaries.append(contentsOf: pruned.removedNames)
        reclaimed += pruned.reclaimedBytes
        errors.append(contentsOf: pruned.errors)

        // 2. 单趟枚举 Sandboxes 目录区分活跃与非活跃沙箱（严格跳过符号链接，防止越界删除）
        struct SandboxCandidate {
            let runID: String
            let url: URL
            let modifiedAt: Date?
            var cachedSizeBytes: Int64?
        }

        var inactiveCandidates: [SandboxCandidate] = []
        var activeSandboxURLs: [URL] = []

        if let contents = try? fm.contentsOfDirectory(
            at: paths.sandboxesURL,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in contents {
                // 严格使用 POSIX lstat 跳过符号链接，防止越界扫描或删除外部目录
                guard !Self.isSymbolicLink(atPath: url.path) else { continue }
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey, .isSymbolicLinkKey])
                guard values?.isSymbolicLink != true, values?.isDirectory == true else { continue }
                let runID = url.lastPathComponent
                if activeRunIDs.contains(runID) {
                    skippedActive.append(runID)
                    activeSandboxURLs.append(url)
                } else {
                    inactiveCandidates.append(
                        SandboxCandidate(
                            runID: runID,
                            url: url,
                            modifiedAt: values?.contentModificationDate,
                            cachedSizeBytes: nil
                        )
                    )
                }
            }
        }

        // 按修改时间升序（最旧优先，LRU）
        inactiveCandidates.sort { ($0.modifiedAt ?? .distantPast) < ($1.modifiedAt ?? .distantPast) }

        // 3. 当 retentionDays <= 0（如 preflightDiskSpace）时直接删除全部非活跃沙箱，跳过 binaries/logs/活跃沙箱扫描
        if retentionDays <= 0 {
            for candidate in inactiveCandidates {
                let size = directorySize(at: candidate.url)
                do {
                    try fm.removeItem(at: candidate.url)
                    removedSandboxes.append(candidate.runID)
                    reclaimed += size
                } catch {
                    errors.append("Failed to remove expired sandbox \(candidate.runID): \(error.localizedDescription)")
                }
            }
            return CleanupResult(
                removedSandboxIDs: removedSandboxes,
                skippedActiveSandboxIDs: skippedActive,
                reclaimedBytes: reclaimed,
                errors: errors,
                removedBinaryVersions: removedBinaries
            )
        }

        // 4. retentionDays > 0：先清理超出保留天数的非活跃沙箱
        let cutoffDate = now.addingTimeInterval(-TimeInterval(retentionDays) * 86_400)
        var survivors: [SandboxCandidate] = []
        for var candidate in inactiveCandidates {
            let isExpired = candidate.modifiedAt.map { $0 < cutoffDate } ?? false
            if isExpired {
                let size = directorySize(at: candidate.url)
                do {
                    try fm.removeItem(at: candidate.url)
                    removedSandboxes.append(candidate.runID)
                    reclaimed += size
                } catch {
                    errors.append("Failed to remove expired sandbox \(candidate.runID): \(error.localizedDescription)")
                    candidate.cachedSizeBytes = size
                    survivors.append(candidate)
                }
            } else {
                survivors.append(candidate)
            }
        }

        // 5. 仅当仍有存活非活跃沙箱且启用了配额上限（maxBudgetBytes >= 0）时，按需统计当前真实磁盘占用并按 LRU 淘汰
        if maxBudgetBytes >= 0 && !survivors.isEmpty {
            let binariesBytes = directorySize(at: paths.binariesURL)
            let logsBytes = directorySize(at: paths.logsURL)
            var activeBytes: Int64 = 0
            for activeURL in activeSandboxURLs {
                activeBytes += directorySize(at: activeURL)
            }

            var survivorSizes: [Int64] = []
            survivorSizes.reserveCapacity(survivors.count)
            var totalSurvivorBytes: Int64 = 0
            for candidate in survivors {
                let size = candidate.cachedSizeBytes ?? directorySize(at: candidate.url)
                survivorSizes.append(size)
                totalSurvivorBytes += size
            }

            // 此处 binariesURL 已经反映步骤 1 裁剪后的真实体积，不再对 pruned.reclaimedBytes 二次扣减
            var remainingTotal = binariesBytes + logsBytes + activeBytes + totalSurvivorBytes
            if remainingTotal > maxBudgetBytes {
                for (index, candidate) in survivors.enumerated() {
                    guard remainingTotal > maxBudgetBytes else { break }
                    let size = survivorSizes[index]
                    do {
                        try fm.removeItem(at: candidate.url)
                        removedSandboxes.append(candidate.runID)
                        reclaimed += size
                        remainingTotal = max(0, remainingTotal - size)
                    } catch {
                        errors.append("Failed to reclaim sandbox \(candidate.runID): \(error.localizedDescription)")
                    }
                }
            }
        }

        return CleanupResult(
            removedSandboxIDs: removedSandboxes,
            skippedActiveSandboxIDs: skippedActive,
            reclaimedBytes: reclaimed,
            errors: errors,
            removedBinaryVersions: removedBinaries
        )
    }

    /// 裁剪 `Binaries/` 下旧版本 `actions-runner-<version>-<arch>` 目录，每个架构仅保留最近 `maxRetainedPerArchitecture` 个版本。
    public func pruneOldBinaryDirectories(
        keepingDirectoryName: String? = nil,
        maxRetainedPerArchitecture: Int = AppSettings.defaultRetainedBinaryVersions
    ) -> (removedNames: [String], reclaimedBytes: Int64, errors: [String]) {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: paths.binariesURL,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return ([], 0, [])
        }

        struct Candidate {
            let name: String
            let url: URL
            let version: String
            let arch: String
            let modifiedAt: Date
        }

        var groupedByArch: [String: [Candidate]] = [:]
        for url in contents {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            guard values?.isDirectory == true else { continue }
            let name = url.lastPathComponent
            guard name.hasPrefix("actions-runner-") else { continue }
            let suffix = String(name.dropFirst("actions-runner-".count))
            guard let lastDash = suffix.lastIndex(of: "-") else { continue }
            let version = String(suffix[..<lastDash])
            let arch = String(suffix[suffix.index(after: lastDash)...])
            guard !version.isEmpty, !arch.isEmpty else { continue }
            groupedByArch[arch, default: []].append(
                Candidate(
                    name: name,
                    url: url,
                    version: version,
                    arch: arch,
                    modifiedAt: values?.contentModificationDate ?? .distantPast
                )
            )
        }

        let keepLimit = max(1, maxRetainedPerArchitecture)
        var removedNames: [String] = []
        var reclaimedBytes: Int64 = 0
        var errors: [String] = []

        for (_, candidates) in groupedByArch {
            let sorted = candidates.sorted { lhs, rhs in
                if lhs.name == keepingDirectoryName { return true }
                if rhs.name == keepingDirectoryName { return false }
                let cmp = lhs.version.compare(rhs.version, options: .numeric)
                if cmp != .orderedSame {
                    return cmp == .orderedDescending
                }
                return lhs.modifiedAt > rhs.modifiedAt
            }
            guard sorted.count > keepLimit else { continue }
            for obsolete in sorted.dropFirst(keepLimit) {
                if obsolete.name == keepingDirectoryName { continue }
                let size = directorySize(at: obsolete.url)
                do {
                    try fm.removeItem(at: obsolete.url)
                    removedNames.append(obsolete.name)
                    reclaimedBytes += size
                } catch {
                    errors.append("Failed to prune old runner binary \(obsolete.name): \(error.localizedDescription)")
                }
            }
        }

        return (removedNames.sorted(), reclaimedBytes, errors)
    }

    @discardableResult
    public func cleanupInactiveSandboxes(
        activeRunIDs: Set<String> = [],
        clearLogs: Bool = false
    ) -> CleanupResult {
        let fm = FileManager.default
        var removed: [String] = []
        var skipped: [String] = []
        var reclaimed: Int64 = 0
        var errors: [String] = []

        if let contents = try? fm.contentsOfDirectory(
            at: paths.sandboxesURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in contents {
                let runID = url.lastPathComponent
                if activeRunIDs.contains(runID) {
                    skipped.append(runID)
                    continue
                }
                let size = directorySize(at: url)
                do {
                    try fm.removeItem(at: url)
                    removed.append(runID)
                    reclaimed += size
                } catch {
                    errors.append("Failed to remove sandbox \(runID): \(error.localizedDescription)")
                }
            }
        }

        if clearLogs, let logFiles = try? fm.contentsOfDirectory(at: paths.logsURL, includingPropertiesForKeys: nil) {
            for file in logFiles {
                let baseName = file.deletingPathExtension().lastPathComponent
                if activeRunIDs.contains(baseName) {
                    continue
                }
                let size = directorySize(at: file)
                do {
                    try fm.removeItem(at: file)
                    reclaimed += size
                } catch {
                    errors.append("Failed to remove log \(file.lastPathComponent): \(error.localizedDescription)")
                }
            }
        }

        return CleanupResult(
            removedSandboxIDs: removed,
            skippedActiveSandboxIDs: skipped,
            reclaimedBytes: reclaimed,
            errors: errors
        )
    }

    public func removeSandbox(runID: String) throws {
        let validated = try Self.validateRunID(runID)
        let rawTarget = paths.sandboxesURL.appendingPathComponent(validated, isDirectory: true)
        if Self.isSymbolicLink(atPath: rawTarget.path) {
            throw StorageSecurityError.symlinkTargetNotAllowed(runID: runID, path: rawTarget.path)
        }
        let safeTarget = try Self.resolvedPath(
            forRunID: validated,
            under: paths.sandboxesURL,
            isDirectory: true
        )
        if FileManager.default.fileExists(atPath: safeTarget.path) {
            try FileManager.default.removeItem(at: safeTarget)
        }
    }

    // MARK: - 后台异步清理与统计（避免阻塞主线程或协调器 actor）

    public func removeSandboxAsync(runID: String) async throws {
        let storage = self
        try await Task.detached(priority: .utility) {
            try storage.removeSandbox(runID: runID)
        }.value
    }

    public func computeStorageBreakdownAsync(activeRunIDs: Set<String> = []) async -> StorageBreakdown {
        let storage = self
        let worker = Task.detached(priority: .utility) {
            storage.computeStorageBreakdown(activeRunIDs: activeRunIDs, shouldCancel: { Task.isCancelled })
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    @discardableResult
    public func cleanupInactiveSandboxesAsync(
        activeRunIDs: Set<String> = [],
        clearLogs: Bool = false
    ) async -> CleanupResult {
        let storage = self
        return await Task.detached(priority: .utility) {
            storage.cleanupInactiveSandboxes(activeRunIDs: activeRunIDs, clearLogs: clearLogs)
        }.value
    }

    @discardableResult
    public func reclaimByPolicyAsync(
        activeRunIDs: Set<String> = [],
        maxBudgetBytes: Int64,
        retentionDays: Int,
        currentBinaryDirectoryName: String? = nil,
        retainedBinaryVersions: Int = AppSettings.defaultRetainedBinaryVersions
    ) async -> CleanupResult {
        let storage = self
        return await Task.detached(priority: .utility) {
            storage.reclaimByPolicy(
                activeRunIDs: activeRunIDs,
                maxBudgetBytes: maxBudgetBytes,
                retentionDays: retentionDays,
                currentBinaryDirectoryName: currentBinaryDirectoryName,
                retainedBinaryVersions: retainedBinaryVersions
            )
        }.value
    }

    // MARK: - 按运行 ID 日志文件、轮转与状态持久化

    public func logFileURL(for runID: String) throws -> URL {
        try Self.resolvedPath(
            forRunID: runID,
            under: paths.logsURL,
            isDirectory: false,
            pathExtension: "log"
        )
    }

    public var completedJobsFileURL: URL {
        paths.baseURL.appendingPathComponent("completed-jobs.json", isDirectory: false)
    }

    public var runManifestFileURL: URL {
        paths.baseURL.appendingPathComponent("run-manifest.json", isDirectory: false)
    }

    /// 轮转非活跃会话日志文件，确保文件数量与总字节数不超过配额。
    @discardableResult
    public func rotateLogFiles(
        activeRunIDs: Set<String> = [],
        maxFiles: Int = 50,
        maxTotalBytes: Int64 = 100 * 1_048_576
    ) -> [String] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: paths.logsURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        struct LogEntry {
            let url: URL
            let runID: String
            let modifiedAt: Date
            let sizeBytes: Int64
            let isActive: Bool
        }

        var entries: [LogEntry] = []
        for url in files where url.pathExtension == "log" {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let runID = url.deletingPathExtension().lastPathComponent
            entries.append(
                LogEntry(
                    url: url,
                    runID: runID,
                    modifiedAt: values?.contentModificationDate ?? .distantPast,
                    sizeBytes: directorySize(at: url),
                    isActive: activeRunIDs.contains(runID)
                )
            )
        }

        // 最旧优先淘汰
        entries.sort { $0.modifiedAt < $1.modifiedAt }

        var remainingCount = entries.count
        var remainingBytes = entries.reduce(Int64(0)) { $0 + $1.sizeBytes }
        var removed: [String] = []

        for entry in entries {
            guard remainingCount > maxFiles || remainingBytes > maxTotalBytes else { break }
            guard !entry.isActive else { continue }
            if (try? fm.removeItem(at: entry.url)) != nil {
                removed.append(entry.url.lastPathComponent)
                remainingCount -= 1
                remainingBytes = max(0, remainingBytes - entry.sizeBytes)
            }
        }
        return removed
    }

    public func saveCompletedJobs(_ records: [CompletedJobRecord]) {
        try? paths.ensureDirectoriesExist()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(records) {
            try? data.write(to: completedJobsFileURL, options: .atomic)
        }
    }

    public func loadCompletedJobs() -> [CompletedJobRecord] {
        guard let data = try? Data(contentsOf: completedJobsFileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([CompletedJobRecord].self, from: data)) ?? []
    }

    public func saveRunManifest(_ manifest: RunnerRunManifest) {
        try? paths.ensureDirectoriesExist()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(manifest) {
            try? data.write(to: runManifestFileURL, options: .atomic)
        }
    }

    /// 读取启动对账清单并过滤含非法 `runID` 的条目，同时返回被丢弃的非法 `runID` 列表以供记录警告日志。
    public func loadRunManifestWithDroppedCount() -> (manifest: RunnerRunManifest, droppedInvalidRunIDs: [String])? {
        guard let data = try? Data(contentsOf: runManifestFileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var manifest = try? decoder.decode(RunnerRunManifest.self, from: data) else { return nil }

        var validEntries: [RunnerRunManifestEntry] = []
        var droppedInvalidRunIDs: [String] = []
        for entry in manifest.activeEntries {
            if Self.isValidRunID(entry.runID) {
                validEntries.append(entry)
            } else {
                droppedInvalidRunIDs.append(entry.runID)
            }
        }
        manifest.activeEntries = validEntries
        return (manifest, droppedInvalidRunIDs)
    }

    public func loadRunManifest() -> RunnerRunManifest? {
        loadRunManifestWithDroppedCount()?.manifest
    }

    public func clearRunManifest() {
        try? FileManager.default.removeItem(at: runManifestFileURL)
    }

    /// 优先基于 APFS 实际分配块（`totalFileAllocatedSizeKey` / `fileAllocatedSizeKey`）统计体积，
    /// 在不支持分配块属性的平台上自动回退至逻辑文件大小 `fileSizeKey`，并支持协作式取消提前中止遍历。
    public func directorySize(at url: URL, shouldCancel: () -> Bool = { false }) -> Int64 {
        guard !shouldCancel() else { return 0 }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }

        let sizeKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .fileSizeKey
        ]

        if !isDir.boolValue {
            if let values = try? url.resourceValues(forKeys: sizeKeys) {
                return allocatedSize(from: values)
            }
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }

        var total: Int64 = 0
        if let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: Array(sizeKeys),
            options: []
        ) {
            for case let fileURL as URL in enumerator {
                if shouldCancel() { break }
                if let values = try? fileURL.resourceValues(forKeys: sizeKeys),
                   values.isRegularFile == true,
                   values.isSymbolicLink != true {
                    total += allocatedSize(from: values)
                }
            }
        }
        return total
    }

    private func allocatedSize(from values: URLResourceValues) -> Int64 {
        if let totalAllocated = values.totalFileAllocatedSize {
            return Int64(totalAllocated)
        }
        if let fileAllocated = values.fileAllocatedSize {
            return Int64(fileAllocated)
        }
        if let logicalSize = values.fileSize {
            return Int64(logicalSize)
        }
        return 0
    }

    /// 线程安全复用的静态字节格式化器，消除高频 SwiftUI 重绘与并发 actor 调用中的逐次对象堆分配，
    /// 并确保 macOS 与 Linux 全平台在 0/KB/MB/GB/TB 边界上的输出与原 `ByteCountFormatter` 100% 一致。
    private final class LockedByteCountFormatter: @unchecked Sendable {
        private let lock = NSLock()
        private let formatter: ByteCountFormatter

        init() {
            let fmt = ByteCountFormatter()
            fmt.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
            fmt.countStyle = .file
            self.formatter = fmt
        }

        func string(fromByteCount bytes: Int64) -> String {
            lock.lock()
            defer { lock.unlock() }
            return formatter.string(fromByteCount: bytes)
        }
    }

    private static let sharedByteCountFormatter = LockedByteCountFormatter()

    public static func formatBytes(_ bytes: Int64) -> String {
        sharedByteCountFormatter.string(fromByteCount: bytes)
    }
}
