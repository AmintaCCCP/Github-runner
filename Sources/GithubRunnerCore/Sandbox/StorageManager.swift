import Foundation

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
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return AppStoragePaths(baseURL: appSupport.appendingPathComponent("GithubRunner", isDirectory: true))
    }

    public func ensureDirectoriesExist() throws {
        let fm = FileManager.default
        for url in [baseURL, binariesURL, sandboxesURL, logsURL] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }
}

public final class StorageManager: Sendable {
    public let paths: AppStoragePaths

    public init(paths: AppStoragePaths = .defaultMacOSPaths()) {
        self.paths = paths
    }

    public func computeStorageBreakdown(activeRunIDs: Set<String> = []) -> StorageBreakdown {
        let binariesBytes = directorySize(at: paths.binariesURL)
        let logsBytes = directorySize(at: paths.logsURL)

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
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
                guard values?.isDirectory == true else { continue }
                let runID = url.lastPathComponent
                let size = directorySize(at: url)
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
            sandboxes: sandboxes
        )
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
        let target = paths.sandboxesURL.appendingPathComponent(runID, isDirectory: true)
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
    }

    public func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }

        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }

        var total: Int64 = 0
        if let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: []
        ) {
            for case let fileURL as URL in enumerator {
                if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                   values.isRegularFile == true,
                   let fileSize = values.fileSize {
                    total += Int64(fileSize)
                }
            }
        }
        return total
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
