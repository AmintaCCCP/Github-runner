import Foundation
#if canImport(OSLog)
import OSLog
#endif

/// 核心层运行器标签白名单策略：仅允许 1-64 位 `[A-Za-z0-9._-]`，防止非法标签引发 Shell 或表达式注入。
public enum RunnerLabelPolicy: Sendable {
    public static let minLength = 1
    public static let maxLength = 64

    private static let allowedScalars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"
    )

    /// 校验运行器标签是否合法；合法返回 `nil`，否则返回面向用户的中文错误提示。
    public static func validate(_ rawValue: String) -> String? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "运行器标签不能为空。"
        }
        if rawValue != trimmed {
            return "运行器标签首尾不能包含空格。"
        }
        if trimmed.count > maxLength {
            return "运行器标签长度不能超过 \(maxLength) 个字符。"
        }
        if trimmed.unicodeScalars.contains(where: { !allowedScalars.contains($0) }) {
            return "仅允许使用英文字母、数字、连字符（-）、下划线（_）与点号（.）。"
        }
        return nil
    }

    /// 判断运行器标签是否完全符合白名单规则。
    public static func isValid(_ value: String) -> Bool {
        validate(value) == nil
    }

    /// 若标签合法则返回原值，否则安全回退为默认运行器标签。
    public static func sanitizedOrDefault(
        _ rawValue: String,
        fallback: String = AppSettings.defaultRunnerLabel
    ) -> String {
        if isValid(rawValue) {
            return rawValue
        }
        return isValid(fallback) ? fallback : AppSettings.defaultRunnerLabel
    }
}

public enum HostArchitecture: String, Codable, Equatable, Sendable {
    case arm64
    case x64

    public static var current: HostArchitecture {
        #if arch(arm64)
        return .arm64
        #else
        return .x64
        #endif
    }

    public var actionsRunnerAssetSuffix: String {
        switch self {
        case .arm64: return "osx-arm64"
        case .x64: return "osx-x64"
        }
    }
}

public struct InstalledRunnerBinary: Equatable, Sendable {
    public let version: String
    public let architecture: HostArchitecture
    public let directoryURL: URL

    public var configScriptURL: URL {
        directoryURL.appendingPathComponent("config.sh")
    }

    public var runScriptURL: URL {
        directoryURL.appendingPathComponent("run.sh")
    }

    public init(version: String, architecture: HostArchitecture, directoryURL: URL) {
        self.version = version
        self.architecture = architecture
        self.directoryURL = directoryURL
    }
}

public enum RunnerSessionState: String, Codable, Equatable, Sendable {
    case preparing
    case registering
    case listening
    case runningJob
    case cleaningUp
    case stopping
    case stopped
    case failed

    public var displayTitle: String {
        switch self {
        case .preparing: return "Preparing Sandbox"
        case .registering: return "Registering Ephemeral Runner"
        case .listening: return "Listening for Jobs"
        case .runningJob: return "Running Job"
        case .cleaningUp: return "Cleaning Up"
        case .stopping: return "Stopping"
        case .stopped: return "Stopped"
        case .failed: return "Failed"
        }
    }
}

public struct ActiveRunnerSession: Identifiable, Equatable, Sendable {
    public let id: String
    public let repositoryFullName: String
    public let runnerName: String
    public let sandboxURL: URL
    public let startedAt: Date
    public var state: RunnerSessionState
    public var currentJobName: String?
    public var usingSandboxExec: Bool
    public var lastMessage: String?
    public var isDraining: Bool

    public init(
        id: String,
        repositoryFullName: String,
        runnerName: String,
        sandboxURL: URL,
        startedAt: Date = Date(),
        state: RunnerSessionState = .preparing,
        currentJobName: String? = nil,
        usingSandboxExec: Bool = false,
        lastMessage: String? = nil,
        isDraining: Bool = false
    ) {
        self.id = id
        self.repositoryFullName = repositoryFullName
        self.runnerName = runnerName
        self.sandboxURL = sandboxURL
        self.startedAt = startedAt
        self.state = state
        self.currentJobName = currentJobName
        self.usingSandboxExec = usingSandboxExec
        self.lastMessage = lastMessage
        self.isDraining = isDraining
    }
}

public enum RepositoryLifecycleState: String, Codable, Equatable, Sendable {
    case active
    case standby
    case queued
    case backingOff
    case draining
    case paused
    case stopped
}

public enum RepositoryFailureKind: String, Codable, Equatable, Sendable {
    case none
    case authExpired
    case repositoryPermissionOrNotFound
    case rateLimited
    case diskSpaceLow
    case transient
}

public struct RepositoryHealthStatus: Identifiable, Codable, Equatable, Sendable {
    public var id: String { repositoryFullName }
    public let repositoryFullName: String
    public var lifecycleState: RepositoryLifecycleState
    public var consecutiveFailures: Int
    public var lastFailureKind: RepositoryFailureKind
    public var lastErrorMessage: String?
    public var nextRetryAt: Date?
    public var updatedAt: Date

    public init(
        repositoryFullName: String,
        lifecycleState: RepositoryLifecycleState = .stopped,
        consecutiveFailures: Int = 0,
        lastFailureKind: RepositoryFailureKind = .none,
        lastErrorMessage: String? = nil,
        nextRetryAt: Date? = nil,
        updatedAt: Date = Date()
    ) {
        self.repositoryFullName = repositoryFullName
        self.lifecycleState = lifecycleState
        self.consecutiveFailures = consecutiveFailures
        self.lastFailureKind = lastFailureKind
        self.lastErrorMessage = lastErrorMessage
        self.nextRetryAt = nextRetryAt
        self.updatedAt = updatedAt
    }
}

public enum CompletedJobStatus: String, Codable, Equatable, Sendable {
    case succeeded
    case failed
    case cancelled
}

public struct CompletedJobRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: String { runID }
    public let runID: String
    public let repositoryFullName: String
    public let runnerName: String
    public let jobName: String?
    public let status: CompletedJobStatus
    public let startedAt: Date
    public let finishedAt: Date
    public let durationSeconds: TimeInterval
    public let exitCode: Int32?
    public let logFileName: String?
    public let actionsURL: URL?
    public let errorMessage: String?

    public init(
        runID: String,
        repositoryFullName: String,
        runnerName: String,
        jobName: String? = nil,
        status: CompletedJobStatus,
        startedAt: Date,
        finishedAt: Date = Date(),
        durationSeconds: TimeInterval? = nil,
        exitCode: Int32? = nil,
        logFileName: String? = nil,
        actionsURL: URL? = nil,
        errorMessage: String? = nil
    ) {
        self.runID = runID
        self.repositoryFullName = repositoryFullName
        self.runnerName = runnerName
        self.jobName = jobName
        self.status = status
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.durationSeconds = durationSeconds ?? max(0, finishedAt.timeIntervalSince(startedAt))
        self.exitCode = exitCode
        self.logFileName = logFileName
        self.actionsURL = actionsURL
        self.errorMessage = errorMessage
    }
}

public struct RunnerRunManifestEntry: Codable, Equatable, Sendable {
    public let runID: String
    public let repositoryFullName: String
    public let runnerName: String
    public let processGroupID: Int32?
    public let startedAt: Date

    public init(
        runID: String,
        repositoryFullName: String,
        runnerName: String,
        processGroupID: Int32? = nil,
        startedAt: Date = Date()
    ) {
        self.runID = runID
        self.repositoryFullName = repositoryFullName
        self.runnerName = runnerName
        self.processGroupID = processGroupID
        self.startedAt = startedAt
    }
}

public struct RunnerRunManifest: Codable, Equatable, Sendable {
    public var enabledRepositories: [String]
    public var activeEntries: [RunnerRunManifestEntry]
    public var updatedAt: Date

    public init(
        enabledRepositories: [String] = [],
        activeEntries: [RunnerRunManifestEntry] = [],
        updatedAt: Date = Date()
    ) {
        self.enabledRepositories = enabledRepositories
        self.activeEntries = activeEntries
        self.updatedAt = updatedAt
    }
}

public enum LogLevel: String, Codable, Equatable, Sendable {
    case info
    case warning
    case error
    case runner
}

public struct RunnerLogEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let level: LogLevel
    public let source: String
    public let message: String
    public let runID: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        level: LogLevel,
        source: String,
        message: String,
        runID: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.source = source
        self.message = message
        self.runID = runID
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var runnerLabel: String
    public var useSandboxExec: Bool
    public var autoCleanupAfterJob: Bool
    public var extraReadPaths: [String]
    public var extraWritePaths: [String]
    public var sandboxExecDefaultMigrated: Bool
    public var maxConcurrentRunners: Int
    public var enabledRepoIDs: Set<Int>?
    public var gracefulDrainByDefault: Bool
    public var terminationGracePeriodSeconds: Int
    public var minFreeDiskSpaceGB: Double
    public var maxStorageBudgetGB: Double
    public var sandboxRetentionDays: Int
    public var retainedBinaryVersions: Int

    public static let defaultRunnerLabel = "local-mac-runner"
    public static let actionsVariableName = "LOCAL_RUNNER_ENABLED"
    public static let userDefaultsKey = "com.amintacccp.github-runner.settings"
    public static let defaultMaxConcurrentRunners = 2
    public static let defaultTerminationGracePeriodSeconds = 5
    public static let defaultMinFreeDiskSpaceGB = 5.0
    public static let defaultMaxStorageBudgetGB = 20.0
    public static let defaultSandboxRetentionDays = 7
    public static let defaultRetainedBinaryVersions = 2

    public init(
        runnerLabel: String = AppSettings.defaultRunnerLabel,
        useSandboxExec: Bool = false,
        autoCleanupAfterJob: Bool = true,
        extraReadPaths: [String] = [],
        extraWritePaths: [String] = [],
        sandboxExecDefaultMigrated: Bool = true,
        maxConcurrentRunners: Int = AppSettings.defaultMaxConcurrentRunners,
        enabledRepoIDs: Set<Int>? = nil,
        gracefulDrainByDefault: Bool = true,
        terminationGracePeriodSeconds: Int = AppSettings.defaultTerminationGracePeriodSeconds,
        minFreeDiskSpaceGB: Double = AppSettings.defaultMinFreeDiskSpaceGB,
        maxStorageBudgetGB: Double = AppSettings.defaultMaxStorageBudgetGB,
        sandboxRetentionDays: Int = AppSettings.defaultSandboxRetentionDays,
        retainedBinaryVersions: Int = AppSettings.defaultRetainedBinaryVersions
    ) {
        self.runnerLabel = RunnerLabelPolicy.sanitizedOrDefault(runnerLabel)
        self.useSandboxExec = useSandboxExec
        self.autoCleanupAfterJob = autoCleanupAfterJob
        self.extraReadPaths = extraReadPaths
        self.extraWritePaths = extraWritePaths
        self.sandboxExecDefaultMigrated = sandboxExecDefaultMigrated
        self.maxConcurrentRunners = max(1, min(8, maxConcurrentRunners))
        self.enabledRepoIDs = enabledRepoIDs
        self.gracefulDrainByDefault = gracefulDrainByDefault
        self.terminationGracePeriodSeconds = max(1, terminationGracePeriodSeconds)
        self.minFreeDiskSpaceGB = max(0, minFreeDiskSpaceGB)
        self.maxStorageBudgetGB = max(0, maxStorageBudgetGB)
        self.sandboxRetentionDays = max(1, sandboxRetentionDays)
        self.retainedBinaryVersions = max(1, retainedBinaryVersions)
    }

    private enum CodingKeys: String, CodingKey {
        case runnerLabel
        case useSandboxExec
        case autoCleanupAfterJob
        case extraReadPaths
        case extraWritePaths
        case sandboxExecDefaultMigrated
        case maxConcurrentRunners
        case enabledRepoIDs
        case gracefulDrainByDefault
        case terminationGracePeriodSeconds
        case minFreeDiskSpaceGB
        case maxStorageBudgetGB
        case sandboxRetentionDays
        case retainedBinaryVersions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let decodedRunnerLabel = try container.decodeIfPresent(String.self, forKey: .runnerLabel) {
            if RunnerLabelPolicy.isValid(decodedRunnerLabel) {
                self.runnerLabel = decodedRunnerLabel
            } else {
                Self.logInvalidRunnerLabelFallback(decodedRunnerLabel)
                self.runnerLabel = AppSettings.defaultRunnerLabel
            }
        } else {
            self.runnerLabel = AppSettings.defaultRunnerLabel
        }
        let decodedUseSandboxExec = try container.decodeIfPresent(Bool.self, forKey: .useSandboxExec) ?? false
        self.autoCleanupAfterJob = try container.decodeIfPresent(Bool.self, forKey: .autoCleanupAfterJob) ?? true
        self.extraReadPaths = try container.decodeIfPresent([String].self, forKey: .extraReadPaths) ?? []
        self.extraWritePaths = try container.decodeIfPresent([String].self, forKey: .extraWritePaths) ?? []

        let alreadyMigrated = try container.decodeIfPresent(Bool.self, forKey: .sandboxExecDefaultMigrated) ?? false
        if !alreadyMigrated {
            // One-time upgrade migration: earlier builds persisted `useSandboxExec: true` by default,
            // which causes macOS appleeventsd/Finder to reject osascript (-10004). Reset once to `false`
            // while preserving any future explicit opt-in by the user.
            self.useSandboxExec = false
            self.sandboxExecDefaultMigrated = true
        } else {
            self.useSandboxExec = decodedUseSandboxExec
            self.sandboxExecDefaultMigrated = true
        }

        let decodedConcurrency = try container.decodeIfPresent(Int.self, forKey: .maxConcurrentRunners)
            ?? AppSettings.defaultMaxConcurrentRunners
        self.maxConcurrentRunners = max(1, min(8, decodedConcurrency))
        self.enabledRepoIDs = try container.decodeIfPresent(Set<Int>.self, forKey: .enabledRepoIDs)
        self.gracefulDrainByDefault = try container.decodeIfPresent(Bool.self, forKey: .gracefulDrainByDefault) ?? true
        self.terminationGracePeriodSeconds = max(
            1,
            try container.decodeIfPresent(Int.self, forKey: .terminationGracePeriodSeconds)
                ?? AppSettings.defaultTerminationGracePeriodSeconds
        )
        self.minFreeDiskSpaceGB = max(
            0,
            try container.decodeIfPresent(Double.self, forKey: .minFreeDiskSpaceGB)
                ?? AppSettings.defaultMinFreeDiskSpaceGB
        )
        self.maxStorageBudgetGB = max(
            0,
            try container.decodeIfPresent(Double.self, forKey: .maxStorageBudgetGB)
                ?? AppSettings.defaultMaxStorageBudgetGB
        )
        self.sandboxRetentionDays = max(
            1,
            try container.decodeIfPresent(Int.self, forKey: .sandboxRetentionDays)
                ?? AppSettings.defaultSandboxRetentionDays
        )
        self.retainedBinaryVersions = max(
            1,
            try container.decodeIfPresent(Int.self, forKey: .retainedBinaryVersions)
                ?? AppSettings.defaultRetainedBinaryVersions
        )
    }

    public static func decodeWithMigration(from data: Data) throws -> (settings: AppSettings, didMigrate: Bool) {
        struct MigrationProbe: Decodable {
            let sandboxExecDefaultMigrated: Bool?
        }
        let probe = try JSONDecoder().decode(MigrationProbe.self, from: data)
        let didMigrate = !(probe.sandboxExecDefaultMigrated ?? false)
        let settings = try JSONDecoder().decode(AppSettings.self, from: data)
        return (settings, didMigrate)
    }

    public static func load(
        from defaults: UserDefaults = .standard,
        key: String = AppSettings.userDefaultsKey
    ) -> AppSettings {
        guard let data = defaults.data(forKey: key),
              let result = try? decodeWithMigration(from: data) else {
            return AppSettings()
        }
        if result.didMigrate {
            result.settings.save(to: defaults, key: key)
        }
        return result.settings
    }

    public func save(
        to defaults: UserDefaults = .standard,
        key: String = AppSettings.userDefaultsKey
    ) {
        if let encoded = try? JSONEncoder().encode(self) {
            defaults.set(encoded, forKey: key)
        }
    }

    private static func logInvalidRunnerLabelFallback(_ invalidLabel: String) {
        let preview = invalidLabel
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
        let message = "解码到非法运行器标签“\(preview)”，已安全回退为默认值“\(AppSettings.defaultRunnerLabel)”。"
        #if canImport(OSLog)
        let logger = Logger(subsystem: "com.amintacccp.github-runner", category: "AppSettings")
        logger.warning("\(message, privacy: .public)")
        #else
        FileHandle.standardError.write(Data("[AppSettings] \(message)\n".utf8))
        #endif
    }
}

public struct SandboxDirectoryInfo: Identifiable, Equatable, Sendable {
    public var id: String { runID }
    public let runID: String
    public let url: URL
    public let sizeBytes: Int64
    public let modifiedAt: Date?
    public let isActive: Bool

    public init(runID: String, url: URL, sizeBytes: Int64, modifiedAt: Date?, isActive: Bool) {
        self.runID = runID
        self.url = url
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
        self.isActive = isActive
    }
}

public struct StorageBreakdown: Equatable, Sendable {
    public let runnerBinariesBytes: Int64
    public let activeSandboxesBytes: Int64
    public let reclaimableSandboxesBytes: Int64
    public let logsBytes: Int64
    public let sandboxes: [SandboxDirectoryInfo]
    public let volumeAvailableBytes: Int64?

    public var totalBytes: Int64 {
        runnerBinariesBytes + activeSandboxesBytes + reclaimableSandboxesBytes + logsBytes
    }

    public var reclaimableTotalBytes: Int64 {
        reclaimableSandboxesBytes + logsBytes
    }

    public init(
        runnerBinariesBytes: Int64 = 0,
        activeSandboxesBytes: Int64 = 0,
        reclaimableSandboxesBytes: Int64 = 0,
        logsBytes: Int64 = 0,
        sandboxes: [SandboxDirectoryInfo] = [],
        volumeAvailableBytes: Int64? = nil
    ) {
        self.runnerBinariesBytes = runnerBinariesBytes
        self.activeSandboxesBytes = activeSandboxesBytes
        self.reclaimableSandboxesBytes = reclaimableSandboxesBytes
        self.logsBytes = logsBytes
        self.sandboxes = sandboxes
        self.volumeAvailableBytes = volumeAvailableBytes
    }
}

public struct CleanupResult: Equatable, Sendable {
    public let removedSandboxIDs: [String]
    public let skippedActiveSandboxIDs: [String]
    public let reclaimedBytes: Int64
    public let errors: [String]
    public let removedBinaryVersions: [String]

    public init(
        removedSandboxIDs: [String],
        skippedActiveSandboxIDs: [String],
        reclaimedBytes: Int64,
        errors: [String] = [],
        removedBinaryVersions: [String] = []
    ) {
        self.removedSandboxIDs = removedSandboxIDs
        self.skippedActiveSandboxIDs = skippedActiveSandboxIDs
        self.reclaimedBytes = reclaimedBytes
        self.errors = errors
        self.removedBinaryVersions = removedBinaryVersions
    }
}

/// 运行器二进制包下载与安装阶段。
public enum RunnerBinaryDownloadStage: String, Codable, Equatable, Sendable {
    case checkingRelease
    case downloading
    case verifying
    case extracting
    case completed
    case fallbackToCache
    case cancelled
    case failed

    public var displayTitle: String {
        switch self {
        case .checkingRelease: return "正在检查运行器最新版本"
        case .downloading: return "正在下载运行器安装包"
        case .verifying: return "正在校验安装包 SHA-256 完整性"
        case .extracting: return "正在解压运行器安装包"
        case .completed: return "运行器就绪"
        case .fallbackToCache: return "已回退至本地缓存版本"
        case .cancelled: return "已取消下载"
        case .failed: return "下载或校验失败"
        }
    }
}

/// 运行器二进制包结构化下载进度模型。
public struct RunnerBinaryDownloadProgress: Equatable, Sendable {
    public let version: String?
    public let stage: RunnerBinaryDownloadStage
    public let downloadedBytes: Int64
    public let totalBytes: Int64?
    public let progressFraction: Double?
    public let retryAttempt: Int
    public let maxRetryAttempts: Int
    public let message: String
    public let fallbackReason: String?

    public var isInProgress: Bool {
        switch stage {
        case .checkingRelease, .downloading, .verifying, .extracting:
            return true
        case .completed, .fallbackToCache, .cancelled, .failed:
            return false
        }
    }

    public init(
        version: String? = nil,
        stage: RunnerBinaryDownloadStage,
        downloadedBytes: Int64 = 0,
        totalBytes: Int64? = nil,
        progressFraction: Double? = nil,
        retryAttempt: Int = 0,
        maxRetryAttempts: Int = 0,
        message: String,
        fallbackReason: String? = nil
    ) {
        self.version = version
        self.stage = stage
        self.downloadedBytes = max(0, downloadedBytes)
        self.totalBytes = totalBytes
        if let progressFraction {
            self.progressFraction = min(1.0, max(0.0, progressFraction))
        } else if let totalBytes, totalBytes > 0 {
            self.progressFraction = min(1.0, max(0.0, Double(max(0, downloadedBytes)) / Double(totalBytes)))
        } else {
            self.progressFraction = nil
        }
        self.retryAttempt = max(0, retryAttempt)
        self.maxRetryAttempts = max(0, maxRetryAttempts)
        self.message = message
        self.fallbackReason = fallbackReason
    }
}

/// 跨平台无障碍中文摘要纯函数格式化器（供 macOS UI 与 Linux 单元测试共同复用）。
public enum AccessibilityCopyFormatter {
    /// 生成菜单栏图标的动态中文无障碍状态值。
    public static func menuBarStatusValue(
        isAuthenticated: Bool,
        isGlobalSwitchEnabled: Bool,
        isDraining: Bool = false,
        isNetworkOffline: Bool = false,
        activeSessionCount: Int = 0,
        runningJobCount: Int = 0,
        queuedRepositoryCount: Int = 0,
        hasGlobalAlert: Bool = false,
        downloadProgress: RunnerBinaryDownloadProgress? = nil
    ) -> String {
        guard isAuthenticated else {
            return "未登录 GitHub"
        }
        if hasGlobalAlert {
            return "需要处理全局告警"
        }
        if isNetworkOffline {
            return "网络已断开，等待恢复"
        }
        if let downloadProgress, downloadProgress.isInProgress {
            if let fraction = downloadProgress.progressFraction {
                let pct = Int((fraction * 100).rounded())
                return "\(downloadProgress.stage.displayTitle)，已完成 \(pct)%"
            }
            return downloadProgress.stage.displayTitle
        }
        if isDraining {
            return "正在优雅排空，剩余 \(max(runningJobCount, activeSessionCount)) 个作业"
        }
        if !isGlobalSwitchEnabled {
            return "本地运行器已关闭"
        }
        if runningJobCount > 0 {
            if queuedRepositoryCount > 0 {
                return "正在执行 \(runningJobCount) 个作业，另有 \(queuedRepositoryCount) 个仓库排队等待槽位"
            }
            return "正在执行 \(runningJobCount) 个作业"
        }
        if activeSessionCount > 0 {
            return "运行器启动中，共 \(activeSessionCount) 个活跃会话"
        }
        if queuedRepositoryCount > 0 {
            return "已有 \(queuedRepositoryCount) 个仓库排队等待并发槽位"
        }
        return "已开启，按需待命中"
    }

    /// 生成存储分布条的中文无障碍摘要。
    public static func storageDistributionSummary(breakdown: StorageBreakdown) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        let total = formatter.string(fromByteCount: breakdown.totalBytes)
        let binaries = formatter.string(fromByteCount: breakdown.runnerBinariesBytes)
        let active = formatter.string(fromByteCount: breakdown.activeSandboxesBytes)
        let reclaimable = formatter.string(fromByteCount: breakdown.reclaimableSandboxesBytes)
        let logs = formatter.string(fromByteCount: breakdown.logsBytes)
        var summary = "总占用 \(total)，其中运行器二进制 \(binaries)，活跃沙箱 \(active)，可回收沙箱 \(reclaimable)，运行日志 \(logs)"
        if let available = breakdown.volumeAvailableBytes {
            summary += "，磁盘可用空间 \(formatter.string(fromByteCount: available))"
        }
        return summary
    }

    /// 生成单项存储分类卡片的中文无障碍标签。
    public static func storageCategoryAccessibilityValue(
        title: String,
        bytes: Int64,
        totalBytes: Int64
    ) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        let sizeText = formatter.string(fromByteCount: bytes)
        let pct = totalBytes > 0 ? Int((Double(bytes) / Double(totalBytes) * 100.0).rounded()) : 0
        return "\(title)，占用 \(sizeText)，约占总空间的 \(pct)%"
    }
}
