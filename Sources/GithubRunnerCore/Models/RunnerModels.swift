import Foundation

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
        self.runnerLabel = runnerLabel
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
        self.runnerLabel = try container.decodeIfPresent(String.self, forKey: .runnerLabel) ?? AppSettings.defaultRunnerLabel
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
