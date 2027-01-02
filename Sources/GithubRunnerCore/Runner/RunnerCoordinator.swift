import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 增量日志更新载荷，用于将协调器新增日志以 O(k) 成本推送给 UI，避免全量数组拷贝与相等比较。
public struct RunnerLogDelta: Equatable, Sendable {
    public let revision: UInt64
    public let appendedEntries: [RunnerLogEntry]
    public let wasCleared: Bool

    public init(revision: UInt64, appendedEntries: [RunnerLogEntry] = [], wasCleared: Bool = false) {
        self.revision = revision
        self.appendedEntries = appendedEntries
        self.wasCleared = wasCleared
    }
}

public struct RunnerCoordinatorSnapshot: Equatable, Sendable {
    public let isGlobalSwitchEnabled: Bool
    public let isTransitioning: Bool
    public let installedBinary: InstalledRunnerBinary?
    public let managedRepositories: [Repository]
    public let activeSessions: [ActiveRunnerSession]
    public let logs: [RunnerLogEntry]
    public let repositoryStatuses: [String: RepositoryHealthStatus]
    public let completedJobs: [CompletedJobRecord]
    public let isNetworkOffline: Bool
    public let isDraining: Bool
    public let globalAlertMessage: String?
    public let activeConcurrencyCount: Int
    public let maxConcurrencyLimit: Int
    public let downloadProgress: RunnerBinaryDownloadProgress?
    public let logRevision: UInt64

    public var activeRunIDs: Set<String> {
        Set(activeSessions.filter {
            $0.state != .stopped && $0.state != .failed
        }.map(\.id))
    }

    public init(
        isGlobalSwitchEnabled: Bool = false,
        isTransitioning: Bool = false,
        installedBinary: InstalledRunnerBinary? = nil,
        managedRepositories: [Repository] = [],
        activeSessions: [ActiveRunnerSession] = [],
        logs: [RunnerLogEntry] = [],
        repositoryStatuses: [String: RepositoryHealthStatus] = [:],
        completedJobs: [CompletedJobRecord] = [],
        isNetworkOffline: Bool = false,
        isDraining: Bool = false,
        globalAlertMessage: String? = nil,
        activeConcurrencyCount: Int = 0,
        maxConcurrencyLimit: Int = AppSettings.defaultMaxConcurrentRunners,
        downloadProgress: RunnerBinaryDownloadProgress? = nil,
        logRevision: UInt64 = 0
    ) {
        self.isGlobalSwitchEnabled = isGlobalSwitchEnabled
        self.isTransitioning = isTransitioning
        self.installedBinary = installedBinary
        self.managedRepositories = managedRepositories
        self.activeSessions = activeSessions
        self.logs = logs
        self.repositoryStatuses = repositoryStatuses
        self.completedJobs = completedJobs
        self.isNetworkOffline = isNetworkOffline
        self.isDraining = isDraining
        self.globalAlertMessage = globalAlertMessage
        self.activeConcurrencyCount = activeConcurrencyCount
        self.maxConcurrencyLimit = maxConcurrencyLimit
        self.downloadProgress = downloadProgress
        self.logRevision = logRevision
    }
}

/// 固定容量 O(1) 环形日志缓冲区，避免数组满载后 `removeFirst` 造成的 O(N) 内存搬移。
private struct LogRingBuffer: Sendable {
    let capacity: Int
    private var storage: [RunnerLogEntry] = []
    private var head: Int = 0

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var count: Int { storage.count }
    var isEmpty: Bool { storage.isEmpty }

    mutating func append(_ entry: RunnerLogEntry) {
        if storage.count < capacity {
            storage.append(entry)
        } else {
            storage[head] = entry
            head = (head + 1) % capacity
        }
    }

    mutating func append(contentsOf entries: [RunnerLogEntry]) {
        guard !entries.isEmpty else { return }
        if entries.count >= capacity {
            storage = Array(entries.suffix(capacity))
            head = 0
            return
        }
        for entry in entries {
            append(entry)
        }
    }

    mutating func removeAll() {
        storage.removeAll(keepingCapacity: false)
        head = 0
    }

    func toArray() -> [RunnerLogEntry] {
        guard !storage.isEmpty else { return [] }
        if head == 0 {
            return storage
        }
        var result: [RunnerLogEntry] = []
        result.reserveCapacity(storage.count)
        result.append(contentsOf: storage[head...])
        result.append(contentsOf: storage[..<head])
        return result
    }
}

/// 单个运行器会话的有界 FIFO 输出通道，确保输出严格保序并按批次送入协调器，消除每行派生 Task 的调度风暴。
private final class SessionOutputChannel: @unchecked Sendable {
    private let lock = NSLock()
    private let maxBufferedLines: Int
    private var buffer: [String] = []
    private var head: Int = 0
    private var isClosed: Bool = false
    private var waiter: CheckedContinuation<Void, Never>?

    init(maxBufferedLines: Int = 65_536) {
        self.maxBufferedLines = max(128, maxBufferedLines)
    }

    func enqueue(_ line: String) {
        let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
            guard !isClosed else { return nil }
            if buffer.count - head >= maxBufferedLines {
                head += 1
            }
            buffer.append(line)
            if head >= 1024 && head * 2 >= buffer.count {
                buffer.removeFirst(head)
                head = 0
            }
            let pending = waiter
            waiter = nil
            return pending
        }
        continuation?.resume()
    }

    func close() {
        let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
            isClosed = true
            let pending = waiter
            waiter = nil
            return pending
        }
        continuation?.resume()
    }

    /// 同步出队一批日志行，避免在异步上下文中直接进行手动加解锁。
    private func dequeueBatchSync(maxCount: Int) -> (batch: [String], isClosed: Bool) {
        lock.withLock {
            let available = buffer.count - head
            if available > 0 {
                let take = min(available, maxCount)
                let batch = Array(buffer[head..<(head + take)])
                head += take
                if head == buffer.count {
                    buffer.removeAll(keepingCapacity: true)
                    head = 0
                } else if head >= 1024 && head * 2 >= buffer.count {
                    buffer.removeFirst(head)
                    head = 0
                }
                return (batch, false)
            }
            return ([], isClosed)
        }
    }

    /// 同步注册等待续体；若通道已有可读数据或已关闭则返回 true，由调用方在锁外立即恢复续体。
    private func registerWaiterOrReadySync(_ continuation: CheckedContinuation<Void, Never>) -> Bool {
        lock.withLock {
            let availableNow = buffer.count - head
            if availableNow > 0 || isClosed {
                return true
            }
            waiter = continuation
            return false
        }
    }

    func nextBatch(maxCount: Int = 128) async -> [String] {
        let batchLimit = max(1, maxCount)
        while true {
            let result = dequeueBatchSync(maxCount: batchLimit)
            if !result.batch.isEmpty {
                return result.batch
            }
            if result.isClosed {
                return []
            }

            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if registerWaiterOrReadySync(continuation) {
                    continuation.resume()
                }
            }
        }
    }
}

private enum EphemeralCycleOutcome: Sendable {
    case succeeded
    case cancelled
    case authExpired(String)
    case repositoryFatal(String)
    case rateLimited(message: String, retryAfterSeconds: TimeInterval?, resetAt: Date?)
    case diskSpaceLow(String)
    case transientFailure(String)
}

public actor RunnerCoordinator {
    private var apiClient: any GitHubAPIClient
    private var binaryManager: any RunnerBinaryManaging
    private let processRunner: any ProcessRunner
    private var storageManager: StorageManager
    private let sandboxBuilder: SandboxEnvironmentBuilder
    private let seatbeltBuilder: SeatbeltProfileBuilder
    private let secretStore: (any EnvironmentSecretStore)?
    private let architecture: HostArchitecture
    private let sandboxExecPath: String
    private let maxLogEntries: Int
    private let maxCyclesPerRepo: Int? // 供确定性测试使用的可选循环上限
    private let outputFlushIntervalNanoseconds: UInt64
    private let maxAPIConcurrency: Int
    private let maxConsecutiveFailures: Int
    private let maxCompletedJobs: Int
    private let sleepNanoseconds: @Sendable (UInt64) async throws -> Void
    private let jitterFactor: @Sendable () -> Double
    private let networkMonitor: (any NetworkPathMonitoring)?
    private let slotPool: ConcurrencySlotPool
    private var sessionLogWriter: SessionLogWriter
    private let processGroupOwnershipVerifier: @Sendable (Int32, RunnerRunManifestEntry) -> Bool
    private let processGroupSignalSender: @Sendable (Int32, Int32) -> Int32
    private let onDemandPollingEnabled: Bool
    private let onDemandPollIntervalNanoseconds: UInt64

    private var settings: AppSettings
    private var isGlobalSwitchEnabled = false
    private var isTransitioning = false
    private var isDraining = false
    private var isNetworkOffline = false
    private var globalAlertMessage: String?
    private var installedBinary: InstalledRunnerBinary?
    private var downloadProgress: RunnerBinaryDownloadProgress?
    private var binaryDownloadTask: Task<InstalledRunnerBinary, Error>?
    private var lastDownloadProgressEmitTime: Date = .distantPast
    private var managedRepositories: [Repository] = []
    private var activeSessions: [String: ActiveRunnerSession] = [:]
    private var activeHandles: [String: any RunningProcessHandle] = [:]
    private var activeCachePathsByRunID: [String: Set<String>] = [:]
    private var activeSlotIndexByRunID: [String: Int] = [:]
    private var activeSessionSecrets: [String: [String]] = [:]
    private var manuallyCancelledRunIDs: Set<String> = []
    private var repoLoopTasks: [String: Task<Void, Never>] = [:]
    private var onDemandSchedulerTask: Task<Void, Never>?
    private var reconciliationTask: Task<Void, Never>?
    private var repoETags: [String: String] = [:]
    private var dispatchedJobIDs: [String: Set<Int>] = [:]
    private var repoRateLimitCounts: [String: Int] = [:]
    private var repoCompletedCycleCounts: [String: Int] = [:]
    private var roundRobinCursor: Int = 0
    private var repositoryStatuses: [String: RepositoryHealthStatus] = [:]
    private var completedJobs: [CompletedJobRecord] = []
    private var activeConcurrencyCount: Int = 0
    private var logBuffer: LogRingBuffer
    private var logRevision: UInt64 = 0
    private var pendingLogDeltaEntries: [RunnerLogEntry] = []
    private var hasPendingLogClear: Bool = false
    private var onStateChange: (@Sendable (RunnerCoordinatorSnapshot) -> Void)?
    private var onLogUpdate: (@Sendable (RunnerLogDelta) -> Void)?
    private var pendingSnapshotFlushTask: Task<Void, Never>?
    private var hasPendingSnapshot = false
    private var runManifestPersistenceTask: Task<Void, Never>?

    private static let normalRecycleIntervalNanoseconds: UInt64 = 200_000_000
    private static let defaultOnDemandPollIntervalNanoseconds: UInt64 = 5_000_000_000
    private static let maxBackoffSeconds: Double = 60.0
    private static let minRateLimitBackoffSeconds: Double = 5.0
    private static let maxRateLimitBackoffSeconds: Double = 900.0
    private static let maxConsecutiveRateLimits: Int = 8

    public init(
        apiClient: any GitHubAPIClient,
        binaryManager: any RunnerBinaryManaging,
        processRunner: any ProcessRunner = FoundationProcessRunner(),
        storageManager: StorageManager = StorageManager(),
        sandboxBuilder: SandboxEnvironmentBuilder = SandboxEnvironmentBuilder(),
        seatbeltBuilder: SeatbeltProfileBuilder = SeatbeltProfileBuilder(),
        secretStore: (any EnvironmentSecretStore)? = nil,
        settings: AppSettings = AppSettings(),
        architecture: HostArchitecture = .current,
        sandboxExecPath: String = "/usr/bin/sandbox-exec",
        maxLogEntries: Int = 5000,
        maxCyclesPerRepo: Int? = nil,
        outputFlushIntervalNanoseconds: UInt64 = 150_000_000,
        maxAPIConcurrency: Int = 6,
        maxConsecutiveFailures: Int = 5,
        maxCompletedJobs: Int = 50,
        sleepNanoseconds: (@Sendable (UInt64) async throws -> Void)? = nil,
        jitterFactor: (@Sendable () -> Double)? = nil,
        networkMonitor: (any NetworkPathMonitoring)? = nil,
        processGroupOwnershipVerifier: (@Sendable (Int32, RunnerRunManifestEntry) -> Bool)? = nil,
        processGroupSignalSender: (@Sendable (Int32, Int32) -> Int32)? = nil,
        onDemandPollingEnabled: Bool = false,
        onDemandPollIntervalNanoseconds: UInt64 = 5_000_000_000
    ) {
        self.apiClient = apiClient
        self.binaryManager = binaryManager
        self.processRunner = processRunner
        self.storageManager = storageManager
        self.sandboxBuilder = sandboxBuilder
        self.seatbeltBuilder = seatbeltBuilder
        self.secretStore = secretStore
        self.settings = settings
        self.architecture = architecture
        self.sandboxExecPath = sandboxExecPath
        self.maxLogEntries = max(1, maxLogEntries)
        self.logBuffer = LogRingBuffer(capacity: max(1, maxLogEntries))
        self.maxCyclesPerRepo = maxCyclesPerRepo
        self.outputFlushIntervalNanoseconds = outputFlushIntervalNanoseconds
        self.maxAPIConcurrency = max(1, maxAPIConcurrency)
        self.maxConsecutiveFailures = max(1, maxConsecutiveFailures)
        self.maxCompletedJobs = max(1, maxCompletedJobs)
        self.sleepNanoseconds = sleepNanoseconds ?? { ns in
            try await Task.sleep(for: .nanoseconds(ns))
        }
        self.jitterFactor = jitterFactor ?? {
            Double.random(in: 0.8...1.2)
        }
        self.networkMonitor = networkMonitor
        self.slotPool = ConcurrencySlotPool(limit: settings.maxConcurrentRunners)
        self.sessionLogWriter = SessionLogWriter(logsDirectoryURL: storageManager.paths.logsURL)
        let storagePaths = storageManager.paths
        self.processGroupOwnershipVerifier = processGroupOwnershipVerifier ?? { pgid, entry in
            Self.defaultVerifyRunnerProcessGroupOwnership(
                pgid: pgid,
                entry: entry,
                storagePaths: storagePaths
            )
        }
        self.processGroupSignalSender = processGroupSignalSender ?? { pgid, signal in
            #if canImport(Darwin) || canImport(Glibc)
            return kill(-pgid, signal)
            #else
            return -1
            #endif
        }
        self.onDemandPollingEnabled = onDemandPollingEnabled
        self.onDemandPollIntervalNanoseconds = max(10_000_000, onDemandPollIntervalNanoseconds)
        self.completedJobs = Array(storageManager.loadCompletedJobs().prefix(max(1, maxCompletedJobs)))
    }

    public func setStateChangeHandler(_ handler: (@Sendable (RunnerCoordinatorSnapshot) -> Void)?) {
        self.onStateChange = handler
        emitSnapshot()
    }

    /// 注册增量日志更新回调；注册后协调器仅推送增量 `RunnerLogDelta`，快照不再携带全量日志数组。
    public func setLogUpdateHandler(_ handler: (@Sendable (RunnerLogDelta) -> Void)?) {
        self.onLogUpdate = handler
        pendingLogDeltaEntries.removeAll(keepingCapacity: false)
        hasPendingLogClear = false
        if let handler {
            handler(RunnerLogDelta(
                revision: logRevision,
                appendedEntries: logBuffer.toArray(),
                wasCleared: true
            ))
        }
    }

    public func updateSettings(_ newSettings: AppSettings) {
        let previousSettings = self.settings
        self.settings = newSettings
        let newLimit = newSettings.maxConcurrentRunners
        Task { await slotPool.updateLimit(newLimit) }

        if isGlobalSwitchEnabled && !isTransitioning && !isDraining && previousSettings.enabledRepoIDs != newSettings.enabledRepoIDs {
            let previousTask = reconciliationTask
            reconciliationTask = Task { [weak self] in
                await previousTask?.value
                await self?.reconcileEnabledRepositoriesIfNeeded(
                    previousSettings: previousSettings,
                    newSettings: newSettings
                )
            }
        }
    }

    /// 根据最新 `enabledRepoIDs` 增量调和单个仓库的启停状态（支持在运行时动态切换单仓开关而无需重启全局开关）。
    public func reconcileEnabledRepositoriesIfNeeded(
        previousSettings: AppSettings,
        newSettings: AppSettings
    ) async {
        guard isGlobalSwitchEnabled && !isTransitioning && !isDraining else { return }

        let newlyDisabledRepos = managedRepositories.filter { repo in
            previousSettings.isRepositoryEnabled(repo.id) && !newSettings.isRepositoryEnabled(repo.id)
        }
        let newlyEnabledRepos = managedRepositories.filter { repo in
            !previousSettings.isRepositoryEnabled(repo.id) && newSettings.isRepositoryEnabled(repo.id)
        }
        guard !newlyDisabledRepos.isEmpty || !newlyEnabledRepos.isEmpty else { return }

        if !newlyDisabledRepos.isEmpty {
            appendLog(
                .info,
                source: "协调器",
                message: "正在为 \(newlyDisabledRepos.count) 个仓库停用本地运行器并回切云端..."
            )
            for repo in newlyDisabledRepos {
                repoLoopTasks.removeValue(forKey: repo.fullName)?.cancel()
                repoETags.removeValue(forKey: repo.fullName)
                dispatchedJobIDs.removeValue(forKey: repo.fullName)
                repoRateLimitCounts.removeValue(forKey: repo.fullName)
            }

            _ = await setLocalRunnerVariableConcurrently(
                for: newlyDisabledRepos,
                enabled: false,
                stopOnFirstError: false
            )

            let disabledNames = Set(newlyDisabledRepos.map(\.fullName))
            var idleSessionsToStop: [ActiveRunnerSession] = []
            var idleHandlesToAwait: [(session: ActiveRunnerSession, handle: any RunningProcessHandle)] = []

            for session in activeSessions.values where disabledNames.contains(session.repositoryFullName) {
                if session.state == .runningJob {
                    if var updated = activeSessions[session.id] {
                        updated.isDraining = true
                        activeSessions[session.id] = updated
                    }
                    repositoryStatuses[session.repositoryFullName] = RepositoryHealthStatus(
                        repositoryFullName: session.repositoryFullName,
                        lifecycleState: .draining
                    )
                } else {
                    manuallyCancelledRunIDs.insert(session.id)
                    idleSessionsToStop.append(session)
                    if let handle = activeHandles.removeValue(forKey: session.id) {
                        handle.terminate()
                        idleHandlesToAwait.append((session, handle))
                    }
                    if var updated = activeSessions[session.id] {
                        updated.state = .stopping
                        updated.isDraining = false
                        activeSessions[session.id] = updated
                    }
                }
            }
            emitSnapshot()

            if !idleHandlesToAwait.isEmpty {
                let graceNanoseconds = UInt64(min(max(1, settings.terminationGracePeriodSeconds), 5)) * 1_000_000_000
                _ = await terminateHandlesConcurrently(idleHandlesToAwait, gracePeriodNanoseconds: graceNanoseconds)
            }
            if !idleSessionsToStop.isEmpty {
                await cleanupSessionsConcurrently(idleSessionsToStop, autoCleanup: settings.autoCleanupAfterJob)
                for session in idleSessionsToStop {
                    manuallyCancelledRunIDs.remove(session.id)
                    let repoObj = managedRepositories.first { $0.fullName == session.repositoryFullName }
                    recordCompletedJob(
                        session: session,
                        status: .cancelled,
                        exitCode: nil,
                        actionsURL: session.actionsURL ?? repoObj.map { $0.htmlURL.appendingPathComponent("actions") },
                        errorMessage: "已停用该仓库的本地运行器开关"
                    )
                    activeSessions.removeValue(forKey: session.id)
                    releaseSessionRuntimeTracking(for: session.id)
                }
            }

            for repo in newlyDisabledRepos {
                let hasDrainingSession = activeSessions.values.contains { $0.repositoryFullName == repo.fullName }
                if !hasDrainingSession {
                    repositoryStatuses[repo.fullName] = RepositoryHealthStatus(
                        repositoryFullName: repo.fullName,
                        lifecycleState: .stopped
                    )
                }
            }
        }

        if !newlyEnabledRepos.isEmpty {
            appendLog(
                .info,
                source: "协调器",
                message: "正在为 \(newlyEnabledRepos.count) 个仓库启用本地运行器..."
            )
            let (succeededRepos, _) = await setLocalRunnerVariableConcurrently(
                for: newlyEnabledRepos,
                enabled: true,
                stopOnFirstError: false
            )
            let initialLifecycle: RepositoryLifecycleState = onDemandPollingEnabled ? .standby : .active
            for repo in succeededRepos {
                repositoryStatuses[repo.fullName] = RepositoryHealthStatus(
                    repositoryFullName: repo.fullName,
                    lifecycleState: initialLifecycle
                )
                if !onDemandPollingEnabled, let binary = installedBinary {
                    startEphemeralLoop(for: repo, binary: binary)
                }
            }
        }

        if onDemandPollingEnabled, let binary = installedBinary {
            let enabledRepos = managedRepositories.filter { settings.isRepositoryEnabled($0.id) }
            if enabledRepos.isEmpty {
                onDemandSchedulerTask?.cancel()
                onDemandSchedulerTask = nil
            } else {
                startOnDemandScheduler(for: enabledRepos, binary: binary)
            }
        }

        persistRunManifest()
        emitSnapshot()
    }

    /// 精确停止单个活跃运行器会话，不影响其他会话或全局运行器总开关。
    public func stopSession(runID: String, forceKill: Bool = false) async {
        guard var session = activeSessions[runID] else { return }
        manuallyCancelledRunIDs.insert(runID)
        session.state = .stopping
        session.isDraining = false
        activeSessions[runID] = session

        let actionLabel = forceKill ? "强制终止" : "手动停止"
        appendLog(.warning, source: session.repositoryFullName, message: "正在\(actionLabel)运行器会话 \(runID)...", runID: runID)
        emitSnapshot()

        if let handle = activeHandles.removeValue(forKey: runID) {
            let graceNanoseconds: UInt64 = forceKill
                ? 0
                : UInt64(min(max(1, settings.terminationGracePeriodSeconds), 5)) * 1_000_000_000
            _ = await handle.terminateGracefully(gracePeriodNanoseconds: graceNanoseconds)
        }
    }

    /// 检查指定运行 ID 是否仍存在落盘日志文件（用于日志回放降级提示）。
    public func hasPersistedLogFile(forRunID runID: String) -> Bool {
        guard let fileURL = try? storageManager.logFileURL(for: runID) else {
            return false
        }
        return FileManager.default.fileExists(atPath: fileURL.path)
    }

    /// 安全切换存储根目录（仅当不存在活跃会话时允许切换，同步更新存储管理器、二进制管理器与日志写入器）。
    @discardableResult
    public func updateStorage(
        storageManager newStorageManager: StorageManager,
        binaryManager newBinaryManager: any RunnerBinaryManaging
    ) -> Bool {
        guard activeSessions.isEmpty else { return false }
        self.storageManager = newStorageManager
        self.binaryManager = newBinaryManager
        self.sessionLogWriter = SessionLogWriter(logsDirectoryURL: newStorageManager.paths.logsURL)
        self.installedBinary = nil
        self.completedJobs = Array(newStorageManager.loadCompletedJobs().prefix(max(1, maxCompletedJobs)))
        emitSnapshot()
        return true
    }

    /// 代理配置变更后同步更新控制面 `GitHubAPIClient` 与 `RunnerBinaryManager`。
    public func updateNetworkClients(
        apiClient newAPIClient: any GitHubAPIClient,
        binaryManager newBinaryManager: any RunnerBinaryManaging
    ) {
        self.apiClient = newAPIClient
        self.binaryManager = newBinaryManager
    }

    /// 返回当前所有活跃作业正在使用的托管型持久化缓存路径集合（用于清理保护）。
    public func activePersistentCachePaths() -> Set<String> {
        var result: Set<String> = []
        for paths in activeCachePathsByRunID.values {
            result.formUnion(paths)
        }
        return result
    }

    /// 取消正在进行的 actions/runner 二进制包下载任务。
    public func cancelBinaryDownload() {
        guard let task = binaryDownloadTask else { return }
        task.cancel()
        binaryDownloadTask = nil
        downloadProgress = RunnerBinaryDownloadProgress(
            stage: .cancelled,
            message: "已取消运行器安装包下载。"
        )
        appendLog(.warning, source: "协调器", message: "用户已取消运行器二进制包下载。")
        emitSnapshot()
    }

    public func snapshot() -> RunnerCoordinatorSnapshot {
        makeSnapshot(includeLogs: true)
    }

    private func makeSnapshot(includeLogs: Bool) -> RunnerCoordinatorSnapshot {
        RunnerCoordinatorSnapshot(
            isGlobalSwitchEnabled: isGlobalSwitchEnabled,
            isTransitioning: isTransitioning,
            installedBinary: installedBinary,
            managedRepositories: managedRepositories,
            activeSessions: activeSessions.values.sorted { $0.startedAt > $1.startedAt },
            logs: includeLogs ? logBuffer.toArray() : [],
            repositoryStatuses: repositoryStatuses,
            completedJobs: completedJobs,
            isNetworkOffline: isNetworkOffline,
            isDraining: isDraining,
            globalAlertMessage: globalAlertMessage,
            activeConcurrencyCount: activeConcurrencyCount,
            maxConcurrencyLimit: settings.maxConcurrentRunners,
            downloadProgress: downloadProgress,
            logRevision: logRevision
        )
    }

    public func enableGlobalSwitch(managedRepositories repos: [Repository]) async throws {
        guard !isTransitioning else { return }
        isTransitioning = true
        isDraining = false
        globalAlertMessage = nil
        downloadProgress = nil
        managedRepositories = repos
        repoETags.removeAll()
        dispatchedJobIDs.removeAll()
        repoRateLimitCounts.removeAll()
        repoCompletedCycleCounts.removeAll()
        roundRobinCursor = 0
        emitSnapshot()

        defer {
            isTransitioning = false
            binaryDownloadTask = nil
            emitSnapshot()
        }

        let targetRepos = repos.filter { settings.isRepositoryEnabled($0.id) }

        appendLog(.info, source: "协调器", message: "正在为 \(targetRepos.count) 个已接管仓库开启本地 macOS 运行器模式...")

        let arch = architecture
        let manager = binaryManager
        let task = Task<InstalledRunnerBinary, Error> { [weak self] in
            guard let coordinator = self else {
                throw CancellationError()
            }
            return try await manager.ensureRunnerBinary(architecture: arch, onDownloadProgress: { progress in
                Task { await coordinator.handleBinaryDownloadProgress(progress) }
            })
        }
        binaryDownloadTask = task

        let binary: InstalledRunnerBinary
        do {
            binary = try await task.value
        } catch {
            binaryDownloadTask = nil
            if error is CancellationError {
                downloadProgress = RunnerBinaryDownloadProgress(
                    stage: .cancelled,
                    message: "已取消运行器安装包下载。"
                )
            } else {
                downloadProgress = RunnerBinaryDownloadProgress(
                    stage: .failed,
                    message: error.localizedDescription
                )
            }
            throw error
        }
        binaryDownloadTask = nil
        installedBinary = binary

        // 受限并发批量写入 LOCAL_RUNNER_ENABLED=true；若任一仓库失败则自动回滚所有已成功仓库
        let (succeededRepos, firstError) = await setLocalRunnerVariableConcurrently(
            for: targetRepos,
            enabled: true,
            stopOnFirstError: true
        )

        if let firstError {
            if !succeededRepos.isEmpty {
                appendLog(
                    .warning,
                    source: "协调器",
                    message: "部分仓库开启失败，正在为已成功的 \(succeededRepos.count) 个仓库回滚 \(AppSettings.actionsVariableName)=false..."
                )
                _ = await setLocalRunnerVariableConcurrently(
                    for: succeededRepos,
                    enabled: false,
                    stopOnFirstError: false
                )
            }
            globalAlertMessage = firstError.localizedDescription
            throw firstError
        }

        isGlobalSwitchEnabled = true
        let initialLifecycle: RepositoryLifecycleState = onDemandPollingEnabled ? .standby : .active
        for repo in targetRepos {
            repositoryStatuses[repo.fullName] = RepositoryHealthStatus(
                repositoryFullName: repo.fullName,
                lifecycleState: initialLifecycle
            )
        }
        persistRunManifest()
        emitSnapshot()

        if onDemandPollingEnabled {
            startOnDemandScheduler(for: targetRepos, binary: binary)
        } else {
            for repo in targetRepos {
                startEphemeralLoop(for: repo, binary: binary)
            }
        }
    }

    public func disableGlobalSwitch() async {
        binaryDownloadTask?.cancel()
        binaryDownloadTask = nil
        guard isGlobalSwitchEnabled || isDraining || onDemandSchedulerTask != nil || !repoLoopTasks.isEmpty || !activeHandles.isEmpty || !activeSessions.isEmpty else {
            return
        }
        isTransitioning = true
        isGlobalSwitchEnabled = false
        isDraining = false
        globalAlertMessage = nil
        downloadProgress = nil
        emitSnapshot()

        appendLog(.info, source: "协调器", message: "正在关闭本地 macOS 运行器模式并回切至 GitHub 云端运行器...")

        // 1. 立即取消按需调度器与全部仓库循环任务（包括处于退避休眠或排队中的任务）
        cancelSchedulingAndLoops()

        // 2. 受限并发重置全部已接管仓库的 LOCAL_RUNNER_ENABLED=false，让新作业立即路由回云端
        _ = await setLocalRunnerVariableConcurrently(
            for: managedRepositories,
            enabled: false,
            stopOnFirstError: false
        )

        // 3. 先同步向全部活跃进程组发送 SIGTERM 并合并发射一次快照
        let sessionsToStop = Array(activeSessions.values)
        var handlesToAwait: [(session: ActiveRunnerSession, handle: any RunningProcessHandle)] = []
        for session in sessionsToStop {
            if let handle = activeHandles.removeValue(forKey: session.id) {
                handle.terminate()
                handlesToAwait.append((session, handle))
            }
            if var updated = activeSessions[session.id] {
                updated.state = .stopping
                updated.isDraining = false
                activeSessions[session.id] = updated
            }
        }
        emitSnapshot()

        // 4. 并发等待全部进程组优雅退出，超时后升级 SIGKILL（宽限期控制在退出预算内）
        let graceSeconds = min(max(1, settings.terminationGracePeriodSeconds), 5)
        let graceNanoseconds = UInt64(graceSeconds) * 1_000_000_000
        let exitCodesByRunID = await terminateHandlesConcurrently(
            handlesToAwait,
            gracePeriodNanoseconds: graceNanoseconds
        )

        // 5. 待进程彻底退出后，受限并发执行 GitHub API 注销与后台沙箱清理
        let autoCleanup = settings.autoCleanupAfterJob
        await cleanupSessionsConcurrently(sessionsToStop, autoCleanup: autoCleanup)

        // 6. 记录已取消作业历史并更新仓库状态
        for session in sessionsToStop {
            let repoObj = managedRepositories.first { $0.fullName == session.repositoryFullName }
            recordCompletedJob(
                session: session,
                status: .cancelled,
                exitCode: exitCodesByRunID[session.id],
                actionsURL: repoObj.map { $0.htmlURL.appendingPathComponent("actions") },
                errorMessage: nil
            )
            activeSessions.removeValue(forKey: session.id)
        }

        for repo in managedRepositories {
            repositoryStatuses[repo.fullName] = RepositoryHealthStatus(
                repositoryFullName: repo.fullName,
                lifecycleState: .stopped
            )
        }
        activeConcurrencyCount = 0
        await clearRunManifestSerialized()
        let activeIDs = Set(activeSessions.keys)
        let storage = storageManager
        Task.detached(priority: .utility) {
            storage.rotateLogFiles(activeRunIDs: activeIDs)
        }

        isTransitioning = false
        emitSnapshot()
        appendLog(.info, source: "Coordinator", message: "Local runner stopped cleanly. All workflows now route to GitHub cloud runners.")
    }

    /// 优雅排空停止模式：立即将云端变量切回 false 并终止空闲监听会话，但等待正在执行作业（.runningJob）的会话自然完成。
    public func drainAndStop() async {
        binaryDownloadTask?.cancel()
        binaryDownloadTask = nil
        guard isGlobalSwitchEnabled || onDemandSchedulerTask != nil || !repoLoopTasks.isEmpty || !activeSessions.isEmpty else {
            return
        }
        isTransitioning = true
        isGlobalSwitchEnabled = false
        isDraining = true
        emitSnapshot()

        appendLog(.info, source: "协调器", message: "正在进入优雅排空模式：新作业将立即回切云端，在途本地作业完成后自动停止...")

        // 1. 取消按需调度与后续循环，避免当前作业结束后继续注册新运行器
        cancelSchedulingAndLoops()

        // 2. 并发将所有已接管仓库切回云端
        _ = await setLocalRunnerVariableConcurrently(
            for: managedRepositories,
            enabled: false,
            stopOnFirstError: false
        )

        // 3. 区分空闲会话（立即停止）与运行中作业会话（标记排空并等待自然退出）
        let allSessions = Array(activeSessions.values)
        var idleSessions: [ActiveRunnerSession] = []
        var idleHandles: [(session: ActiveRunnerSession, handle: any RunningProcessHandle)] = []
        var drainingHandles: [(session: ActiveRunnerSession, handle: any RunningProcessHandle)] = []

        for session in allSessions {
            if session.state == .runningJob {
                if var updated = activeSessions[session.id] {
                    updated.isDraining = true
                    activeSessions[session.id] = updated
                }
                if var status = repositoryStatuses[session.repositoryFullName] {
                    status.lifecycleState = .draining
                    status.updatedAt = Date()
                    repositoryStatuses[session.repositoryFullName] = status
                }
                if let handle = activeHandles[session.id] {
                    drainingHandles.append((session, handle))
                }
            } else {
                idleSessions.append(session)
                if let handle = activeHandles.removeValue(forKey: session.id) {
                    handle.terminate()
                    idleHandles.append((session, handle))
                }
                if var updated = activeSessions[session.id] {
                    updated.state = .stopping
                    activeSessions[session.id] = updated
                }
            }
        }
        emitSnapshot()

        // 4. 立即清理空闲会话
        let graceNanoseconds = UInt64(min(max(1, settings.terminationGracePeriodSeconds), 5)) * 1_000_000_000
        let idleExitCodes = await terminateHandlesConcurrently(idleHandles, gracePeriodNanoseconds: graceNanoseconds)
        await cleanupSessionsConcurrently(idleSessions, autoCleanup: settings.autoCleanupAfterJob)
        for session in idleSessions {
            let repoObj = managedRepositories.first { $0.fullName == session.repositoryFullName }
            recordCompletedJob(
                session: session,
                status: .cancelled,
                exitCode: idleExitCodes[session.id],
                actionsURL: repoObj.map { $0.htmlURL.appendingPathComponent("actions") },
                errorMessage: nil
            )
            activeSessions.removeValue(forKey: session.id)
        }
        emitSnapshot()

        // 5. 等待所有处于排空中的在途作业自然退出
        if !drainingHandles.isEmpty {
            await withTaskGroup(of: Void.self) { group in
                for item in drainingHandles {
                    group.addTask {
                        _ = await item.handle.waitUntilExit()
                    }
                }
            }
        }

        // 若排空期间未被强制停机接管，则收尾状态
        if isDraining {
            for repo in managedRepositories {
                repositoryStatuses[repo.fullName] = RepositoryHealthStatus(
                    repositoryFullName: repo.fullName,
                    lifecycleState: .stopped
                )
            }
            isDraining = false
            isTransitioning = false
            await clearRunManifestSerialized()
            emitSnapshot()
            appendLog(.info, source: "Coordinator", message: "Graceful drain completed. All local jobs finished cleanly.")
        }
    }

    /// 手动恢复已暂停或退避中的单个仓库循环。
    public func retryRepository(_ repositoryFullName: String) async {
        guard isGlobalSwitchEnabled,
              let binary = installedBinary,
              let repo = managedRepositories.first(where: { $0.fullName == repositoryFullName }) else {
            return
        }
        repoRateLimitCounts[repositoryFullName] = 0
        dispatchedJobIDs[repositoryFullName] = []
        repositoryStatuses[repositoryFullName] = RepositoryHealthStatus(
            repositoryFullName: repositoryFullName,
            lifecycleState: onDemandPollingEnabled ? .standby : .active,
            consecutiveFailures: 0,
            lastFailureKind: .none,
            lastErrorMessage: nil,
            nextRetryAt: nil
        )
        globalAlertMessage = nil
        emitSnapshot()
        appendLog(.info, source: repositoryFullName, message: "正在手动重试本地运行器调度...")
        if onDemandPollingEnabled {
            // 若曾暂停并将变量切回 false，先恢复云端开关变量
            _ = try? await apiClient.upsertActionsVariable(
                owner: repo.owner.login,
                repo: repo.name,
                name: AppSettings.actionsVariableName,
                value: "true"
            )
            if onDemandSchedulerTask == nil {
                let targetRepos = managedRepositories.filter { settings.isRepositoryEnabled($0.id) }
                startOnDemandScheduler(for: targetRepos, binary: binary)
            }
        } else {
            startEphemeralLoop(for: repo, binary: binary)
        }
    }

    /// 启动幂等对账：清理上次异常退出遗留的孤儿进程组、残留沙箱、离线自托管 Runner 及卡死的云端开关。
    public func reconcileOnStartup(managedRepositories repos: [Repository]) async {
        guard let loaded = storageManager.loadRunManifestWithDroppedCount() else { return }
        let manifest = loaded.manifest
        for droppedRunID in loaded.droppedInvalidRunIDs {
            appendLog(
                .warning,
                source: "Coordinator",
                message: "启动对账已丢弃含非法 runID 的清单条目（拒绝清理与进程终止）：\(droppedRunID)"
            )
        }

        appendLog(.info, source: "Coordinator", message: "Reconciling previous run manifest (\(manifest.activeEntries.count) session(s), \(manifest.enabledRepositories.count) repo(s))...")

        let currentActiveIDs = Set(activeSessions.keys)

        // 1. 清理残留进程组与孤儿沙箱
        for entry in manifest.activeEntries where !currentActiveIDs.contains(entry.runID) {
            guard StorageManager.isValidRunID(entry.runID) else {
                appendLog(
                    .warning,
                    source: "Coordinator",
                    message: "启动对账跳过非法 runID 条目：\(entry.runID)"
                )
                continue
            }

            #if canImport(Darwin) || canImport(Glibc)
            if let pgid = entry.processGroupID, pgid > 0, pgid != getpgrp() {
                if processGroupOwnershipVerifier(pgid, entry) {
                    // 仅当目标进程组存活且已核实归属于本应用 actions/runner 进程时发送 SIGTERM
                    if processGroupSignalSender(pgid, 0) == 0 {
                        _ = processGroupSignalSender(pgid, SIGTERM)
                    }
                } else {
                    appendLog(
                        .warning,
                        source: "Coordinator",
                        message: "启动对账拒绝向进程组 \(pgid)（runID: \(entry.runID)）发送 SIGTERM：未通过当前用户与 actions/runner 进程归属校验。"
                    )
                }
            }
            #endif

            do {
                try await storageManager.removeSandboxAsync(runID: entry.runID)
            } catch {
                appendLog(
                    .warning,
                    source: "Coordinator",
                    message: "启动对账清理孤儿沙箱 \(entry.runID) 被拒绝或失败：\(error.localizedDescription)"
                )
            }

            try? await Self.deregisterRemoteRunner(
                apiClient: apiClient,
                repositoryFullName: entry.repositoryFullName,
                runnerName: entry.runnerName,
                offlineOnly: true
            )
        }

        // 2. 当全局开关未开启时，将清单中开启过本地模式的仓库复位为 LOCAL_RUNNER_ENABLED=false
        if !isGlobalSwitchEnabled {
            let repoLookup = Dictionary(uniqueKeysWithValues: repos.map { ($0.fullName, $0) })
            let reposToReset = manifest.enabledRepositories.compactMap { repoLookup[$0] }
            if !reposToReset.isEmpty {
                _ = await setLocalRunnerVariableConcurrently(
                    for: reposToReset,
                    enabled: false,
                    stopOnFirstError: false
                )
            }
            await clearRunManifestSerialized()
        }
        appendLog(.info, source: "Coordinator", message: "Startup reconciliation completed.")
    }

    /// 校验目标进程组是否归属当前用户且包含本应用对应沙箱的 `actions/runner` 进程（防止清单篡改或 PID 复用误杀宿主机进程）。
    public nonisolated static func defaultVerifyRunnerProcessGroupOwnership(
        pgid: Int32,
        entry: RunnerRunManifestEntry,
        storagePaths: AppStoragePaths
    ) -> Bool {
        guard pgid > 0,
              StorageManager.isValidRunID(entry.runID),
              let expectedSandboxURL = try? StorageManager.resolvedPath(
                  forRunID: entry.runID,
                  under: storagePaths.sandboxesURL,
                  isDirectory: true
              ) else {
            return false
        }

        #if os(macOS)
        guard pgid != getpgrp() else { return false }
        let currentUID = getuid()

        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PGRP, pgid]
        var bufferSize = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &bufferSize, nil, 0) == 0,
              bufferSize > 0 else {
            return false
        }

        let procCount = max(1, (bufferSize / MemoryLayout<kinfo_proc>.stride) + 4)
        var procs = Array(repeating: kinfo_proc(), count: procCount)
        var actualSize = procCount * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &procs, &actualSize, nil, 0) == 0 else {
            return false
        }

        let actualCount = actualSize / MemoryLayout<kinfo_proc>.stride
        guard actualCount > 0 else { return false }

        var matchedRunnerProcess = false
        for index in 0..<actualCount {
            let proc = procs[index]
            let pid = proc.kp_proc.p_pid
            guard pid > 0 else { continue }

            // 严禁向包含其他用户进程的进程组发送信号
            let effectiveUID = proc.kp_eproc.e_ucred.cr_uid
            let realUID = proc.kp_eproc.e_pcred.p_ruid
            guard effectiveUID == currentUID || realUID == currentUID else {
                return false
            }

            var pathBuffer = [CChar](repeating: 0, count: 4096)
            let pathLength = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
            let executablePath = pathLength > 0 ? String(cString: pathBuffer) : ""
            let arguments = readProcessArgumentsMacOS(pid: pid)

            if matchesRunnerProcess(
                executablePath: executablePath,
                arguments: arguments,
                expectedSandboxPath: expectedSandboxURL.path
            ) {
                matchedRunnerProcess = true
            }
        }
        return matchedRunnerProcess
        #else
        return false
        #endif
    }

    /// 核实进程可执行路径或命令行参数是否归属于指定沙箱内的 `actions/runner`（如 `Runner.Listener` / `run.sh`）。
    public nonisolated static func matchesRunnerProcess(
        executablePath: String,
        arguments: [String],
        expectedSandboxPath: String
    ) -> Bool {
        let prefixes = SandboxPathNormalizer.canonicalPrefixes(for: expectedSandboxPath)
        guard !prefixes.isEmpty else { return false }

        func isUnderSandbox(_ rawPath: String) -> Bool {
            guard !rawPath.isEmpty else { return false }
            let standardized = URL(fileURLWithPath: rawPath).standardizedFileURL.path
            return prefixes.contains { prefix in
                standardized == prefix || standardized.hasPrefix(prefix + "/")
            }
        }

        let runnerMarkers = ["Runner.Listener", "Runner.Worker", "run.sh", "config.sh"]
        if isUnderSandbox(executablePath) {
            let lastName = URL(fileURLWithPath: executablePath).lastPathComponent
            if runnerMarkers.contains(lastName) || executablePath.contains("/runner/") {
                return true
            }
        }

        for arg in arguments where isUnderSandbox(arg) {
            let lastName = URL(fileURLWithPath: arg).lastPathComponent
            if runnerMarkers.contains(lastName) || lastName == "profile.sb" || arg.contains("/runner/") {
                return true
            }
        }

        return false
    }

    #if os(macOS)
    private nonisolated static func readProcessArgumentsMacOS(pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else {
            return []
        }

        var buffer = [UInt8](repeating: 0, count: size)
        var actualSize = size
        guard sysctl(&mib, UInt32(mib.count), &buffer, &actualSize, nil, 0) == 0,
              actualSize > MemoryLayout<Int32>.size else {
            return []
        }

        let argc: Int32 = buffer.withUnsafeBytes { raw in
            raw.loadUnaligned(as: Int32.self)
        }
        guard argc > 0 else { return [] }

        var index = MemoryLayout<Int32>.size
        // 跳过 exec_path 及其后的连续 NUL 填充字节
        while index < actualSize && buffer[index] != 0 {
            index += 1
        }
        while index < actualSize && buffer[index] == 0 {
            index += 1
        }

        var arguments: [String] = []
        arguments.reserveCapacity(Int(argc))
        for _ in 0..<argc {
            guard index < actualSize else { break }
            let start = index
            while index < actualSize && buffer[index] != 0 {
                index += 1
            }
            if index > start, let arg = String(bytes: buffer[start..<index], encoding: .utf8) {
                arguments.append(arg)
            }
            if index < actualSize && buffer[index] == 0 {
                index += 1
            }
        }
        return arguments
    }
    #endif

    public func shutdownForAppTermination() async {
        appendLog(.info, source: "Coordinator", message: "App terminating — performing graceful runner shutdown...")
        await disableGlobalSwitch()
    }

    public func clearLogs() {
        logBuffer.removeAll()
        logRevision &+= 1
        pendingLogDeltaEntries.removeAll(keepingCapacity: false)
        hasPendingLogClear = true
        emitSnapshot()
    }

    /// 导出指定运行 ID 的完整落盘日志，或导出当前内存日志文本。
    public func exportLogs(forRunID runID: String? = nil) async throws -> String {
        await sessionLogWriter.flush()
        let currentLogs = logBuffer.toArray()
        if let runID {
            let fileURL = try storageManager.logFileURL(for: runID)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                return try String(contentsOf: fileURL, encoding: .utf8)
            }
            return currentLogs
                .filter { $0.runID == runID }
                .map { "[\($0.level.rawValue.uppercased())] [\($0.source)] \($0.message)" }
                .joined(separator: "\n")
        }
        return currentLogs
            .map { "[\($0.level.rawValue.uppercased())] [\($0.source)] \($0.message)" }
            .joined(separator: "\n")
    }

    // MARK: - 下载进度节流与按需作业调度

    private func handleBinaryDownloadProgress(_ progress: RunnerBinaryDownloadProgress) {
        let previousStage = downloadProgress?.stage
        downloadProgress = progress

        let now = Date()
        let stageChanged = previousStage != progress.stage
        if stageChanged || progress.stage != .downloading {
            let level: LogLevel = progress.stage == .failed ? .error : (progress.stage == .fallbackToCache || progress.stage == .cancelled ? .warning : .info)
            appendLogEntry(level, source: "二进制管理", message: progress.message, runID: nil)
            lastDownloadProgressEmitTime = now
            emitSnapshot()
        } else if now.timeIntervalSince(lastDownloadProgressEmitTime) >= 0.15 {
            lastDownloadProgressEmitTime = now
            emitSnapshot()
        }
    }

    private func startOnDemandScheduler(for repos: [Repository], binary: InstalledRunnerBinary) {
        onDemandSchedulerTask?.cancel()
        onDemandSchedulerTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let enabled = await self.isGlobalSwitchEnabled
                if !enabled { break }

                if let monitor = self.networkMonitor, !monitor.isSatisfied {
                    if let first = repos.first {
                        await self.markNetworkOffline(true, repoFullName: first.fullName)
                    }
                    do {
                        try await monitor.waitUntilSatisfied()
                    } catch {
                        break
                    }
                    if let first = repos.first {
                        await self.markNetworkOffline(false, repoFullName: first.fullName)
                    }
                }

                let stillSupported = await self.runOnDemandDiscoveryRound(repos: repos, binary: binary)
                if !stillSupported {
                    // API 桩不支持按需排队作业查询时，自动回退为标准按仓循环
                    for repo in repos {
                        await self.startEphemeralLoop(for: repo, binary: binary)
                    }
                    return
                }

                if await self.hasReachedMaxCyclesForAllRepos(repos) {
                    break
                }

                do {
                    try await self.sleepNanoseconds(self.onDemandPollIntervalNanoseconds)
                } catch {
                    break
                }
            }
        }
    }

    private func hasReachedMaxCyclesForAllRepos(_ repos: [Repository]) -> Bool {
        guard let maxCycles = maxCyclesPerRepo, !repos.isEmpty else { return false }
        return repos.allSatisfy { (repoCompletedCycleCounts[$0.fullName] ?? 0) >= maxCycles }
    }

    /// 公平轮询已接管仓库的排队作业：空闲仓库零进程/零槽位/零令牌，仅发现匹配标签的排队作业后按需启动单次临时运行器。
    private func runOnDemandDiscoveryRound(repos: [Repository], binary: InstalledRunnerBinary) async -> Bool {
        guard isGlobalSwitchEnabled && !repos.isEmpty else { return true }
        let count = repos.count
        let startIndex = roundRobinCursor % count
        roundRobinCursor = (roundRobinCursor + 1) % count
        let orderedRepos = (0..<count).map { repos[(startIndex + $0) % count] }

        for repo in orderedRepos {
            guard isGlobalSwitchEnabled && !Task.isCancelled else { return true }
            if let maxCycles = maxCyclesPerRepo, (repoCompletedCycleCounts[repo.fullName] ?? 0) >= maxCycles {
                continue
            }
            if repoLoopTasks[repo.fullName] != nil {
                continue
            }
            if let status = repositoryStatuses[repo.fullName] {
                if status.lifecycleState == .paused {
                    continue
                }
                if status.lifecycleState == .backingOff,
                   let retryAt = status.nextRetryAt,
                   retryAt > Date() {
                    continue
                }
            }

            do {
                let poll = try await apiClient.listQueuedWorkflowJobs(
                    owner: repo.owner.login,
                    repo: repo.name,
                    ifNoneMatch: repoETags[repo.fullName]
                )
                if !poll.isSupported {
                    return false
                }
                if let etag = poll.etag {
                    repoETags[repo.fullName] = etag
                }
                repoRateLimitCounts[repo.fullName] = 0

                if poll.notModified {
                    continue
                }

                let requiredLabel = settings.runnerLabel.lowercased()
                let matchingJobs = poll.jobs.filter { job in
                    job.labels.contains { $0.lowercased() == requiredLabel }
                }

                let currentQueuedIDs = Set(matchingJobs.map(\.id))
                var dispatched = dispatchedJobIDs[repo.fullName] ?? []
                dispatched.formIntersection(currentQueuedIDs)

                if let nextJob = matchingJobs.first(where: { !dispatched.contains($0.id) }) {
                    dispatched.insert(nextJob.id)
                    dispatchedJobIDs[repo.fullName] = dispatched
                    updateRepositoryStatus(
                        repo.fullName,
                        lifecycleState: .queued,
                        consecutiveFailures: 0,
                        failureKind: .none,
                        errorMessage: nil,
                        nextRetryAt: nil
                    )
                    launchOnDemandSingleCycle(for: repo, binary: binary, targetJob: nextJob)
                } else {
                    dispatchedJobIDs[repo.fullName] = dispatched
                    if repositoryStatuses[repo.fullName]?.lifecycleState != .standby {
                        updateRepositoryStatus(
                            repo.fullName,
                            lifecycleState: .standby,
                            consecutiveFailures: 0,
                            failureKind: .none,
                            errorMessage: nil,
                            nextRetryAt: nil
                        )
                    }
                }
            } catch is CancellationError {
                return true
            } catch {
                let outcome = classifyFailure(error, sanitizedMessage: error.localizedDescription)
                await handleOnDemandFailure(outcome: outcome, for: repo)
                if !isGlobalSwitchEnabled {
                    return true
                }
            }
        }
        return true
    }

    private func launchOnDemandSingleCycle(
        for repo: Repository,
        binary: InstalledRunnerBinary,
        targetJob: QueuedActionsJob
    ) {
        repoLoopTasks[repo.fullName]?.cancel()
        repoLoopTasks[repo.fullName] = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.runSingleEphemeralCycle(for: repo, binary: binary, targetJob: targetJob)
            await self.finishOnDemandSingleCycle(for: repo, jobID: targetJob.id, outcome: outcome)
        }
    }

    private func finishOnDemandSingleCycle(
        for repo: Repository,
        jobID: Int,
        outcome: EphemeralCycleOutcome
    ) async {
        repoLoopTasks.removeValue(forKey: repo.fullName)
        repoCompletedCycleCounts[repo.fullName, default: 0] += 1

        guard isGlobalSwitchEnabled && !Task.isCancelled else { return }
        switch outcome {
        case .succeeded:
            repoRateLimitCounts[repo.fullName] = 0
            updateRepositoryStatus(
                repo.fullName,
                lifecycleState: .standby,
                consecutiveFailures: 0,
                failureKind: .none,
                errorMessage: nil,
                nextRetryAt: nil
            )
        case .cancelled:
            dispatchedJobIDs[repo.fullName]?.remove(jobID)
            if settings.isRepositoryEnabled(repo.id) {
                updateRepositoryStatus(
                    repo.fullName,
                    lifecycleState: .standby,
                    consecutiveFailures: 0,
                    failureKind: .none,
                    errorMessage: nil,
                    nextRetryAt: nil
                )
            } else {
                updateRepositoryStatus(
                    repo.fullName,
                    lifecycleState: .stopped,
                    consecutiveFailures: 0,
                    failureKind: .none,
                    errorMessage: nil,
                    nextRetryAt: nil
                )
            }
        default:
            dispatchedJobIDs[repo.fullName]?.remove(jobID)
            await handleOnDemandFailure(outcome: outcome, for: repo)
        }
    }

    /// 统一表达单次运行器周期失败后的状态转移结果，供按需调度与常驻循环复用。
    private enum FailureTransition {
        case noOp
        case stopLoop
        case backingOff(delaySeconds: Double, consecutiveFailures: Int, consecutiveRateLimits: Int)
    }

    /// 统一处理 5 类失败结果的状态转移、熔断与退避计算，保持副作用顺序一致。
    private func applyFailureOutcome(
        _ outcome: EphemeralCycleOutcome,
        for repo: Repository,
        consecutiveFailures: Int,
        consecutiveRateLimits: Int
    ) async -> FailureTransition {
        switch outcome {
        case .succeeded, .cancelled:
            return .noOp
        case .authExpired(let message):
            // 401 鉴权失效：立即熔断全部仓库，避免高频无效请求
            await handleGlobalAuthFailure(sourceRepo: repo.fullName, message: message)
            return .stopLoop
        case .repositoryFatal(let message):
            // 403(非限流)/404：仅暂停当前仓库并切回云端，不影响其他健康仓库
            await pauseRepositoryAndFallbackToCloud(
                repo: repo,
                failureKind: .repositoryPermissionOrNotFound,
                consecutiveFailures: consecutiveFailures + 1,
                message: message
            )
            return .stopLoop
        case .diskSpaceLow(let message):
            // 磁盘空间不足且回收后仍低于阈值：立即暂停避免 200ms 满盘空转
            await pauseRepositoryAndFallbackToCloud(
                repo: repo,
                failureKind: .diskSpaceLow,
                consecutiveFailures: consecutiveFailures + 1,
                message: message
            )
            return .stopLoop
        case .rateLimited(let message, let retryAfterSeconds, let resetAt):
            let updatedRateLimits = consecutiveRateLimits + 1
            if updatedRateLimits >= Self.maxConsecutiveRateLimits {
                await pauseRepositoryAndFallbackToCloud(
                    repo: repo,
                    failureKind: .rateLimited,
                    consecutiveFailures: consecutiveFailures,
                    message: message
                )
                return .stopLoop
            }
            let delaySeconds = computeRateLimitBackoffSeconds(
                retryAfterSeconds: retryAfterSeconds,
                resetAt: resetAt
            )
            updateRepositoryStatus(
                repo.fullName,
                lifecycleState: .backingOff,
                consecutiveFailures: consecutiveFailures,
                failureKind: .rateLimited,
                errorMessage: message,
                nextRetryAt: Date().addingTimeInterval(delaySeconds)
            )
            return .backingOff(
                delaySeconds: delaySeconds,
                consecutiveFailures: consecutiveFailures,
                consecutiveRateLimits: updatedRateLimits
            )
        case .transientFailure(let message):
            let updatedFailures = consecutiveFailures + 1
            if updatedFailures >= maxConsecutiveFailures {
                await pauseRepositoryAndFallbackToCloud(
                    repo: repo,
                    failureKind: .transient,
                    consecutiveFailures: updatedFailures,
                    message: message
                )
                return .stopLoop
            }
            let delaySeconds = computeBackoffSeconds(consecutiveFailures: updatedFailures, isLongBackoff: false)
            updateRepositoryStatus(
                repo.fullName,
                lifecycleState: .backingOff,
                consecutiveFailures: updatedFailures,
                failureKind: .transient,
                errorMessage: message,
                nextRetryAt: Date().addingTimeInterval(delaySeconds)
            )
            return .backingOff(
                delaySeconds: delaySeconds,
                consecutiveFailures: updatedFailures,
                consecutiveRateLimits: consecutiveRateLimits
            )
        }
    }

    /// 统一取消按需调度器与全部仓库循环，并清空轮询 ETag、已派发作业与限流计数状态。
    private func cancelSchedulingAndLoops() {
        onDemandSchedulerTask?.cancel()
        onDemandSchedulerTask = nil
        for (_, task) in repoLoopTasks {
            task.cancel()
        }
        repoLoopTasks.removeAll()
        repoETags.removeAll()
        dispatchedJobIDs.removeAll()
        repoRateLimitCounts.removeAll()
    }

    private func handleOnDemandFailure(outcome: EphemeralCycleOutcome, for repo: Repository) async {
        let currentFailures = repositoryStatuses[repo.fullName]?.consecutiveFailures ?? 0
        let currentRateLimits = repoRateLimitCounts[repo.fullName] ?? 0
        if case .rateLimited = outcome {
            repoRateLimitCounts[repo.fullName] = currentRateLimits + 1
        }
        let transition = await applyFailureOutcome(
            outcome,
            for: repo,
            consecutiveFailures: currentFailures,
            consecutiveRateLimits: currentRateLimits
        )
        if case .backingOff(_, _, let updatedRateLimits) = transition {
            repoRateLimitCounts[repo.fullName] = updatedRateLimits
        }
    }

    // MARK: - Ephemeral Runner Loop

    private func startEphemeralLoop(for repo: Repository, binary: InstalledRunnerBinary) {
        repoLoopTasks[repo.fullName]?.cancel()
        repoLoopTasks[repo.fullName] = Task { [weak self] in
            guard let self else { return }
            var completedCycles = 0
            var consecutiveFailures = 0
            var consecutiveRateLimits = 0

            while !Task.isCancelled {
                let enabled = await self.isGlobalSwitchEnabled
                if !enabled { break }

                if let maxCycles = self.maxCyclesPerRepo, completedCycles >= maxCycles {
                    break
                }

                // 若网络不可达，暂停轮询直到网络恢复
                if let monitor = self.networkMonitor, !monitor.isSatisfied {
                    await self.markNetworkOffline(true, repoFullName: repo.fullName)
                    do {
                        try await monitor.waitUntilSatisfied()
                    } catch {
                        break
                    }
                    await self.markNetworkOffline(false, repoFullName: repo.fullName)
                    consecutiveFailures = 0
                }

                let outcome = await self.runSingleEphemeralCycle(for: repo, binary: binary)
                completedCycles += 1

                let stillEnabled = await self.isGlobalSwitchEnabled
                if !stillEnabled || Task.isCancelled { break }

                switch outcome {
                case .succeeded:
                    consecutiveFailures = 0
                    consecutiveRateLimits = 0
                    await self.updateRepositoryStatus(
                        repo.fullName,
                        lifecycleState: .active,
                        consecutiveFailures: 0,
                        failureKind: .none,
                        errorMessage: nil,
                        nextRetryAt: nil
                    )
                    do {
                        try await self.sleepNanoseconds(Self.normalRecycleIntervalNanoseconds)
                    } catch {
                        return
                    }

                case .cancelled:
                    return

                case .authExpired, .repositoryFatal, .diskSpaceLow, .rateLimited, .transientFailure:
                    let transition = await self.applyFailureOutcome(
                        outcome,
                        for: repo,
                        consecutiveFailures: consecutiveFailures,
                        consecutiveRateLimits: consecutiveRateLimits
                    )
                    switch transition {
                    case .noOp:
                        break
                    case .stopLoop:
                        return
                    case .backingOff(let delaySeconds, let updatedFailures, let updatedRateLimits):
                        consecutiveFailures = updatedFailures
                        consecutiveRateLimits = updatedRateLimits
                        do {
                            try await self.sleepNanoseconds(UInt64(delaySeconds * 1_000_000_000))
                        } catch {
                            return
                        }
                    }
                }
            }
        }
    }

    private nonisolated func computeBackoffSeconds(consecutiveFailures: Int, isLongBackoff: Bool) -> Double {
        let baseSeconds: Double
        if isLongBackoff {
            baseSeconds = Self.maxBackoffSeconds
        } else {
            let exponent = min(max(0, consecutiveFailures - 1), 6)
            baseSeconds = min(pow(2.0, Double(exponent)), Self.maxBackoffSeconds)
        }
        let jittered = baseSeconds * max(0.1, jitterFactor())
        return min(jittered, Self.maxBackoffSeconds)
    }

    private nonisolated func computeRateLimitBackoffSeconds(
        retryAfterSeconds: TimeInterval?,
        resetAt: Date?,
        now: Date = Date()
    ) -> Double {
        let rawSeconds: Double
        if let retryAfterSeconds {
            rawSeconds = retryAfterSeconds
        } else if let resetAt {
            rawSeconds = resetAt.timeIntervalSince(now)
        } else {
            rawSeconds = Self.maxBackoffSeconds
        }
        return min(Self.maxRateLimitBackoffSeconds, max(Self.minRateLimitBackoffSeconds, rawSeconds))
    }

    private func runSingleEphemeralCycle(
        for repo: Repository,
        binary: InstalledRunnerBinary,
        targetJob: QueuedActionsJob? = nil
    ) async -> EphemeralCycleOutcome {
        let shortID = String(UUID().uuidString.prefix(8)).lowercased()
        let runID = "run-\(Int(Date().timeIntervalSince1970))-\(shortID)"
        let runnerName = "mac-local-\(repo.name)-\(shortID)"
        let cycleStartedAt = Date()
        let actionsURL = targetJob?.htmlURL ?? repo.htmlURL.appendingPathComponent("actions")

        var createdSandboxLayout: SandboxLayout?
        var acquiredSlot = false
        var sensitiveSecrets: [String] = []

        func releaseSlotIfNeeded() async {
            if acquiredSlot {
                acquiredSlot = false
                await slotPool.release()
                activeConcurrencyCount = await slotPool.currentInUse
            }
        }

        do {
            // 1. 启动前磁盘剩余空间预检（后台执行，避免阻塞 actor）
            let minFreeBytes = Int64(settings.minFreeDiskSpaceGB * Double(StorageManager.bytesPerGiB))
            let currentActiveIDs = Set(activeSessions.keys)
            let binaryDirName = binary.directoryURL.lastPathComponent
            let retainedBinaries = settings.retainedBinaryVersions
            let storage = storageManager
            let preflight = await Task.detached(priority: .utility) {
                storage.preflightDiskSpace(
                    minFreeBytes: minFreeBytes,
                    activeRunIDs: currentActiveIDs,
                    currentBinaryDirectoryName: binaryDirName,
                    retainedBinaryVersions: retainedBinaries
                )
            }.value

            if !preflight.isSufficient {
                let msg: String
                if preflight.isVolumeOffline {
                    msg = "目标外置存储卷当前已离线或未挂载，已阻止启动新作业。请重新接入磁盘卷或在设置中恢复默认本地存储路径。"
                } else {
                    let availText = preflight.availableBytes.map(StorageManager.formatBytes) ?? "未知"
                    let reqText = StorageManager.formatBytes(preflight.requiredBytes)
                    msg = "磁盘可用空间不足（当前可用 \(availText)，至少需要 \(reqText)）。请先清理存储空间后重试。"
                }
                appendLog(.error, source: repo.fullName, message: msg, runID: runID)
                return .diskSpaceLow(msg)
            }

            // 2. 先获取全局并发槽位（超限时进入 .queued 排队状态），避免排队期间提前申请注册令牌导致过期
            let currentInUse = await slotPool.currentInUse
            if currentInUse >= settings.maxConcurrentRunners {
                updateRepositoryStatus(
                    repo.fullName,
                    lifecycleState: .queued,
                    consecutiveFailures: repositoryStatuses[repo.fullName]?.consecutiveFailures ?? 0,
                    failureKind: .none,
                    errorMessage: nil,
                    nextRetryAt: nil
                )
            }
            try await slotPool.acquire()
            acquiredSlot = true
            let slotIndex = allocateSlotIndex(for: runID)
            activeConcurrencyCount = await slotPool.currentInUse

            guard isGlobalSwitchEnabled && !Task.isCancelled else {
                releaseSessionRuntimeTracking(for: runID)
                await releaseSlotIfNeeded()
                return .cancelled
            }

            // 3. 拿到并发槽位后再申请短期注册令牌，并在验证凭据与网络可达后创建沙箱与复制 Runner 二进制
            let regToken = try await apiClient.createRegistrationToken(owner: repo.owner.login, repo: repo.name)
            sensitiveSecrets.append(regToken.token)

            let resolvedSecrets = loadRuntimeSecretsForCurrentSettings()
            sensitiveSecrets.append(contentsOf: resolvedSecrets.redactionSecrets)
            activeSessionSecrets[runID] = sensitiveSecrets

            guard isGlobalSwitchEnabled && !Task.isCancelled else {
                releaseSessionRuntimeTracking(for: runID)
                await releaseSlotIfNeeded()
                return .cancelled
            }

            // 4. 在后台工具执行器上创建沙箱、持久化缓存目录、检查 sandbox-exec、写入 Seatbelt 策略并复制 Runner 目录，不阻塞 actor
            let appStorageRootURL = storageManager.paths.baseURL
            let sandboxesURL = storageManager.paths.sandboxesURL
            let sharedCacheRootURL = storageManager.paths.sharedCacheURL
            let sbBuilder = sandboxBuilder
            let seatBuilder = seatbeltBuilder
            let execPathCheck = sandboxExecPath
            let currentSettings = settings
            let binaryDirURL = binary.directoryURL
            let cacheContext = PersistentCacheContext(
                sharedCacheRootURL: sharedCacheRootURL,
                settings: currentSettings.persistentCache,
                repositoryIdentifier: repo.fullName,
                concurrencySlotIndex: slotIndex
            )

            let prepared = try await Task.detached(priority: .utility) { () -> (layout: SandboxLayout, canUseSandboxExec: Bool, cleanedCacheItems: [String], enabledCachePaths: [String]) in
                let layout = try sbBuilder.createSandbox(under: sandboxesURL, runID: runID)
                let enabledCacheURLs = try cacheContext.ensureEnabledDirectoriesExist()
                let enabledCachePaths = enabledCacheURLs.map(\.path)
                let canUse = currentSettings.useSandboxExec && FileManager.default.isExecutableFile(atPath: execPathCheck)
                if canUse {
                    let seatbeltConfig = SeatbeltProfileConfiguration(
                        sandboxRoot: layout.rootURL,
                        runnerBinaryDirectory: binaryDirURL,
                        allowNetwork: true,
                        extraReadPaths: currentSettings.extraReadPaths,
                        extraWritePaths: currentSettings.extraWritePaths,
                        appStorageRoot: appStorageRootURL,
                        allowedPersistentCachePaths: enabledCachePaths
                    )
                    try seatBuilder.writeProfile(for: seatbeltConfig, to: layout.seatbeltProfileURL)
                }
                let cleaned = try Self.stageRunnerDirectoryOffActor(from: binaryDirURL, to: layout.runnerWorkingURL)
                return (layout, canUse, cleaned, enabledCachePaths)
            }.value

            createdSandboxLayout = prepared.layout
            let layout = prepared.layout
            let canUseSandboxExec = prepared.canUseSandboxExec
            activeCachePathsByRunID[runID] = Set(prepared.enabledCachePaths)

            if !prepared.cleanedCacheItems.isEmpty {
                appendLog(
                    .info,
                    source: "Coordinator",
                    message: "Removed \(prepared.cleanedCacheItems.count) residual state item(s) from shared runner cache (\(prepared.cleanedCacheItems.joined(separator: ", "))).",
                    runID: runID
                )
            }

            if settings.useSandboxExec && !canUseSandboxExec {
                appendLog(.warning, source: repo.fullName, message: "sandbox-exec not available at \(sandboxExecPath); falling back to directory-isolated execution.", runID: runID)
            }

            // 挂起点后二次检查开关状态，避免停机竞态写入僵尸会话
            guard isGlobalSwitchEnabled && !Task.isCancelled else {
                if settings.autoCleanupAfterJob {
                    try? await storageManager.removeSandboxAsync(runID: runID)
                }
                releaseSessionRuntimeTracking(for: runID)
                await releaseSlotIfNeeded()
                return .cancelled
            }

            var session = ActiveRunnerSession(
                id: runID,
                repositoryFullName: repo.fullName,
                runnerName: runnerName,
                sandboxURL: layout.rootURL,
                startedAt: cycleStartedAt,
                state: .registering,
                usingSandboxExec: canUseSandboxExec,
                actionsURL: actionsURL
            )
            activeSessions[runID] = session
            updateRepositoryStatus(
                repo.fullName,
                lifecycleState: .active,
                consecutiveFailures: 0,
                failureKind: .none,
                errorMessage: nil,
                nextRetryAt: nil
            )
            emitSnapshot()

            // 5. 构造净化后的沙箱环境变量（合并持久化缓存、安全工具链、代理与自定义环境变量）；注册令牌通过环境变量 + stdin 传递，严禁通过命令行 --token 明文暴露
            let runEnv = sandboxBuilder.buildEnvironment(
                for: layout,
                persistentCache: cacheContext,
                proxyConfiguration: currentSettings.proxyConfiguration,
                proxyPassword: resolvedSecrets.proxyPassword,
                customEnvironmentVariables: currentSettings.customEnvironmentVariables,
                secretValues: resolvedSecrets.customSecretValues
            )
            var configEnv = runEnv
            configEnv["ACTIONS_RUNNER_INPUT_TOKEN"] = regToken.token

            let configResult = try await processRunner.run(
                executablePath: layout.runnerWorkingURL.appendingPathComponent("config.sh").path,
                arguments: [
                    "--url", repo.htmlURL.absoluteString,
                    "--name", runnerName,
                    "--labels", settings.runnerLabel,
                    "--work", layout.workURL.path,
                    "--ephemeral",
                    "--unattended",
                    "--replace"
                ],
                workingDirectory: layout.runnerWorkingURL,
                environment: configEnv,
                standardInput: Data((regToken.token + "\n").utf8)
            )

            guard configResult.isSuccess else {
                let sanitizedStderr = SessionLogWriter.redact(configResult.stderr, secrets: sensitiveSecrets)
                throw NSError(
                    domain: "RunnerCoordinator",
                    code: Int(configResult.exitCode),
                    userInfo: [NSLocalizedDescriptionKey: "config.sh failed: \(sanitizedStderr)"]
                )
            }

            let cancelledBeforeSpawn = manuallyCancelledRunIDs.remove(runID) != nil
            guard isGlobalSwitchEnabled && !Task.isCancelled && !cancelledBeforeSpawn else {
                await deregisterRunnerIfNeeded(session: session)
                if settings.autoCleanupAfterJob {
                    try? await storageManager.removeSandboxAsync(runID: runID)
                }
                if cancelledBeforeSpawn {
                    recordCompletedJob(
                        session: session,
                        status: .cancelled,
                        exitCode: nil,
                        actionsURL: actionsURL,
                        errorMessage: "用户已手动停止该会话"
                    )
                }
                activeSessions.removeValue(forKey: runID)
                releaseSessionRuntimeTracking(for: runID)
                await releaseSlotIfNeeded()
                emitSnapshot()
                return .cancelled
            }

            session.state = .listening
            activeSessions[runID] = session
            emitSnapshot()
            appendLog(.info, source: repo.fullName, message: "Ephemeral runner \(runnerName) listening (sandbox-exec: \(canUseSandboxExec ? "ON" : "OFF"))", runID: runID)

            let runScript = layout.runnerWorkingURL.appendingPathComponent("run.sh").path
            let (execPath, execArgs): (String, [String]) = canUseSandboxExec
                ? (sandboxExecPath, ["-f", layout.seatbeltProfileURL.path, runScript])
                : (runScript, [])

            let outputChannel = SessionOutputChannel()
            let repoFullName = repo.fullName
            let outputConsumerTask = Task { [weak self] in
                while true {
                    let batch = await outputChannel.nextBatch(maxCount: 128)
                    if batch.isEmpty { break }
                    await self?.handleRunnerOutputBatch(runID: runID, repoFullName: repoFullName, lines: batch)
                }
            }
            defer { outputChannel.close() }

            let handle: any RunningProcessHandle
            do {
                handle = try processRunner.spawn(
                    executablePath: execPath,
                    arguments: execArgs,
                    workingDirectory: layout.runnerWorkingURL,
                    environment: runEnv
                ) { line in
                    outputChannel.enqueue(line)
                }
            } catch {
                outputChannel.close()
                await outputConsumerTask.value
                throw error
            }

            activeHandles[runID] = handle
            persistRunManifest()
            let exitCode = await handle.waitUntilExit()
            activeHandles.removeValue(forKey: runID)
            outputChannel.close()
            await outputConsumerTask.value

            appendLog(.info, source: repo.fullName, message: "Ephemeral runner \(runnerName) exited with code \(exitCode).", runID: runID)

            let finalSessionState = activeSessions[runID] ?? session
            let wasManuallyCancelled = manuallyCancelledRunIDs.remove(runID) != nil
            if var finished = activeSessions[runID] {
                finished.state = .cleaningUp
                activeSessions[runID] = finished
                emitSnapshot()
            }

            if wasManuallyCancelled {
                await deregisterRunnerIfNeeded(session: finalSessionState)
            }

            if settings.autoCleanupAfterJob {
                try? await storageManager.removeSandboxAsync(runID: runID)
                appendLog(.info, source: repo.fullName, message: "Cleaned up ephemeral sandbox \(runID).", runID: runID)
            }
            sessionLogWriter.finishSession(runID: runID)

            let wasStoppedExternally = wasManuallyCancelled || (!isGlobalSwitchEnabled && !finalSessionState.isDraining)
            let jobStatus: CompletedJobStatus = wasManuallyCancelled
                ? .cancelled
                : (exitCode == 0 ? .succeeded : (wasStoppedExternally ? .cancelled : .failed))
            let errorText: String?
            if wasManuallyCancelled {
                errorText = "用户已手动停止该会话"
            } else if exitCode == 0 {
                errorText = nil
            } else {
                errorText = "Runner exited with code \(exitCode)"
            }
            recordCompletedJob(
                session: finalSessionState,
                status: jobStatus,
                exitCode: exitCode,
                actionsURL: actionsURL,
                errorMessage: errorText
            )

            activeSessions.removeValue(forKey: runID)
            releaseSessionRuntimeTracking(for: runID)
            if finalSessionState.isDraining && !settings.isRepositoryEnabled(repo.id) {
                repositoryStatuses[repo.fullName] = RepositoryHealthStatus(
                    repositoryFullName: repo.fullName,
                    lifecycleState: .stopped
                )
            }
            persistRunManifest()
            await releaseSlotIfNeeded()

            let activeIDs = Set(activeSessions.keys)
            let storageForRotate = storageManager
            Task.detached(priority: .utility) {
                storageForRotate.rotateLogFiles(activeRunIDs: activeIDs)
            }

            emitSnapshot()

            if wasManuallyCancelled {
                return .cancelled
            }
            if exitCode == 0 || finalSessionState.isDraining || !isGlobalSwitchEnabled {
                return .succeeded
            }
            return .transientFailure("Ephemeral runner exited with code \(exitCode)")
        } catch is CancellationError {
            sessionLogWriter.finishSession(runID: runID)
            if createdSandboxLayout != nil, settings.autoCleanupAfterJob {
                try? await storageManager.removeSandboxAsync(runID: runID)
            }
            activeHandles.removeValue(forKey: runID)
            activeSessions.removeValue(forKey: runID)
            releaseSessionRuntimeTracking(for: runID)
            await releaseSlotIfNeeded()
            emitSnapshot()
            return .cancelled
        } catch {
            let sanitizedError = SessionLogWriter.redact(error.localizedDescription, secrets: sensitiveSecrets)
            appendLog(.error, source: repo.fullName, message: "Runner cycle \(runID) error: \(sanitizedError)", runID: runID)
            sessionLogWriter.finishSession(runID: runID)

            let failedSession = activeSessions[runID] ?? ActiveRunnerSession(
                id: runID,
                repositoryFullName: repo.fullName,
                runnerName: runnerName,
                sandboxURL: createdSandboxLayout?.rootURL ?? storageManager.paths.sandboxesURL.appendingPathComponent(runID, isDirectory: true),
                startedAt: cycleStartedAt,
                state: .failed,
                usingSandboxExec: settings.useSandboxExec,
                lastMessage: sanitizedError,
                actionsURL: actionsURL
            )

            if var existing = activeSessions[runID] {
                existing.state = .failed
                existing.lastMessage = sanitizedError
                activeSessions[runID] = existing
                emitSnapshot()
            }

            recordCompletedJob(
                session: failedSession,
                status: .failed,
                exitCode: nil,
                actionsURL: actionsURL,
                errorMessage: sanitizedError
            )

            if createdSandboxLayout != nil, settings.autoCleanupAfterJob {
                try? await storageManager.removeSandboxAsync(runID: runID)
            }
            activeHandles.removeValue(forKey: runID)
            activeSessions.removeValue(forKey: runID)
            releaseSessionRuntimeTracking(for: runID)
            await releaseSlotIfNeeded()
            emitSnapshot()

            return classifyFailure(error, sanitizedMessage: sanitizedError)
        }
    }

    private func classifyFailure(_ error: Error, sanitizedMessage: String) -> EphemeralCycleOutcome {
        if let apiError = error as? GitHubAPIError {
            switch apiError {
            case .unauthorized, .missingRequiredScopes:
                return .authExpired(sanitizedMessage)
            case .notFound:
                return .repositoryFatal(sanitizedMessage)
            case .rateLimited(_, _, let retryAfterSeconds, let resetAt):
                return .rateLimited(
                    message: sanitizedMessage,
                    retryAfterSeconds: retryAfterSeconds,
                    resetAt: resetAt
                )
            case .httpError(let statusCode, let message):
                if statusCode == 401 {
                    return .authExpired(sanitizedMessage)
                }
                if statusCode == 429 {
                    return .rateLimited(message: sanitizedMessage, retryAfterSeconds: nil, resetAt: nil)
                }
                if statusCode == 403 {
                    let lower = message.lowercased()
                    if lower.contains("rate limit") || lower.contains("secondary rate") || lower.contains("abuse") {
                        return .rateLimited(message: sanitizedMessage, retryAfterSeconds: nil, resetAt: nil)
                    }
                    return .repositoryFatal(sanitizedMessage)
                }
                if statusCode == 404 {
                    return .repositoryFatal(sanitizedMessage)
                }
                return .transientFailure(sanitizedMessage)
            case .invalidURL, .decodingError:
                return .transientFailure(sanitizedMessage)
            }
        }
        return .transientFailure(sanitizedMessage)
    }

    private func handleGlobalAuthFailure(sourceRepo: String, message: String) async {
        globalAlertMessage = "GitHub 身份认证已过期或权限不足：\(message)"
        appendLog(.error, source: "协调器", message: "在 \(sourceRepo) 检测到 401 鉴权失效，正在立即熔断全部仓库并复位运行器状态。")

        isGlobalSwitchEnabled = false
        isDraining = false

        // 取消按需调度器与全部仓库循环，避免 401 令牌风暴
        cancelSchedulingAndLoops()

        // 终止并等待所有仍在运行的活跃子进程退出，清空会话与持久化清单
        let sessionsToStop = Array(activeSessions.values)
        var handlesToAwait: [(session: ActiveRunnerSession, handle: any RunningProcessHandle)] = []
        for session in sessionsToStop {
            if let handle = activeHandles.removeValue(forKey: session.id) {
                handle.terminate()
                handlesToAwait.append((session, handle))
            }
        }
        if !handlesToAwait.isEmpty {
            let graceNanoseconds = UInt64(min(max(1, settings.terminationGracePeriodSeconds), 3)) * 1_000_000_000
            _ = await terminateHandlesConcurrently(handlesToAwait, gracePeriodNanoseconds: graceNanoseconds)
        }
        if settings.autoCleanupAfterJob {
            for session in sessionsToStop {
                try? await storageManager.removeSandboxAsync(runID: session.id)
            }
        }
        activeSessions.removeAll()
        activeConcurrencyCount = 0
        await clearRunManifestSerialized()

        for repo in managedRepositories {
            repositoryStatuses[repo.fullName] = RepositoryHealthStatus(
                repositoryFullName: repo.fullName,
                lifecycleState: .paused,
                consecutiveFailures: (repositoryStatuses[repo.fullName]?.consecutiveFailures ?? 0) + 1,
                lastFailureKind: .authExpired,
                lastErrorMessage: message,
                nextRetryAt: nil
            )
        }
        emitSnapshot()
    }

    private func pauseRepositoryAndFallbackToCloud(
        repo: Repository,
        failureKind: RepositoryFailureKind,
        consecutiveFailures: Int,
        message: String
    ) async {
        appendLog(.warning, source: repo.fullName, message: "Circuit breaker paused runner loop (\(failureKind.rawValue)): \(message)")
        repositoryStatuses[repo.fullName] = RepositoryHealthStatus(
            repositoryFullName: repo.fullName,
            lifecycleState: .paused,
            consecutiveFailures: consecutiveFailures,
            lastFailureKind: failureKind,
            lastErrorMessage: message,
            nextRetryAt: nil
        )
        emitSnapshot()

        // 尽力将该仓库切回云端，避免工作流无限期等待本地运行器
        do {
            try await apiClient.upsertActionsVariable(
                owner: repo.owner.login,
                repo: repo.name,
                name: AppSettings.actionsVariableName,
                value: "false"
            )
            appendLog(.info, source: repo.fullName, message: "Reset \(AppSettings.actionsVariableName)=false after pausing repository.")
        } catch {
            appendLog(.warning, source: repo.fullName, message: "Could not reset \(AppSettings.actionsVariableName)=false on paused repo: \(error.localizedDescription)")
        }
    }

    private func markNetworkOffline(_ offline: Bool, repoFullName: String) {
        if isNetworkOffline != offline {
            isNetworkOffline = offline
            appendLog(
                offline ? .warning : .info,
                source: "Coordinator",
                message: offline ? "Network offline detected; pausing runner polling until connectivity returns." : "Network connectivity restored; resuming runner polling."
            )
        }
        if offline {
            updateRepositoryStatus(
                repoFullName,
                lifecycleState: .backingOff,
                consecutiveFailures: repositoryStatuses[repoFullName]?.consecutiveFailures ?? 0,
                failureKind: .transient,
                errorMessage: "Waiting for network connectivity",
                nextRetryAt: nil
            )
        }
    }

    private func updateRepositoryStatus(
        _ repoFullName: String,
        lifecycleState: RepositoryLifecycleState,
        consecutiveFailures: Int,
        failureKind: RepositoryFailureKind,
        errorMessage: String?,
        nextRetryAt: Date?
    ) {
        repositoryStatuses[repoFullName] = RepositoryHealthStatus(
            repositoryFullName: repoFullName,
            lifecycleState: lifecycleState,
            consecutiveFailures: consecutiveFailures,
            lastFailureKind: failureKind,
            lastErrorMessage: errorMessage,
            nextRetryAt: nextRetryAt,
            updatedAt: Date()
        )
        emitSnapshot()
    }

    private func handleRunnerOutputBatch(runID: String, repoFullName: String, lines: [String]) {
        guard !lines.isEmpty else { return }
        let now = Date()
        let redactionSecrets = collectRedactionSecrets(for: runID)
        var entries: [RunnerLogEntry] = []
        entries.reserveCapacity(lines.count)

        var detectedJobName: String?
        for rawLine in lines {
            let line = redactionSecrets.isEmpty ? rawLine : SessionLogWriter.redact(rawLine, secrets: redactionSecrets)
            let entry = RunnerLogEntry(timestamp: now, level: .runner, source: repoFullName, message: line, runID: runID)
            entries.append(entry)
            if line.contains("Running job:"), let range = line.range(of: "Running job:") {
                detectedJobName = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
        }

        logBuffer.append(contentsOf: entries)
        logRevision &+= 1
        if onLogUpdate != nil {
            pendingLogDeltaEntries.append(contentsOf: entries)
            if pendingLogDeltaEntries.count > maxLogEntries {
                pendingLogDeltaEntries.removeFirst(pendingLogDeltaEntries.count - maxLogEntries)
            }
        }
        sessionLogWriter.appendBatch(runID: runID, entries: entries)

        guard var session = activeSessions[runID] else {
            scheduleCoalescedSnapshot()
            return
        }
        let previousState = session.state
        let previousJobName = session.currentJobName
        session.lastMessage = lines.last
        if let detectedJobName {
            session.state = .runningJob
            session.currentJobName = detectedJobName
        }
        activeSessions[runID] = session

        if session.state != previousState || session.currentJobName != previousJobName {
            emitSnapshot()
        } else {
            scheduleCoalescedSnapshot()
        }
    }

    /// 统一通过 GitHub REST API 注销远端自托管运行器，供启动对账、单会话结束与并发清理共同复用。
    private nonisolated static func deregisterRemoteRunner(
        apiClient: any GitHubAPIClient,
        repositoryFullName: String,
        runnerName: String,
        offlineOnly: Bool
    ) async throws {
        let parts = repositoryFullName.split(separator: "/")
        guard parts.count == 2 else { return }
        let owner = String(parts[0])
        let repo = String(parts[1])

        let runners = try await apiClient.listSelfHostedRunners(owner: owner, repo: repo)
        if offlineOnly {
            for runner in runners where runner.name == runnerName && runner.status.lowercased() == "offline" {
                try? await apiClient.deleteSelfHostedRunner(owner: owner, repo: repo, runnerID: runner.id)
            }
        } else if let match = runners.first(where: { $0.name == runnerName }) {
            try await apiClient.deleteSelfHostedRunner(owner: owner, repo: repo, runnerID: match.id)
        }
    }

    /// 统一通过 GitHub REST API 注销临时运行器，彻底消除在宿主机无沙箱执行沙箱内 `config.sh` 的风险。
    private func deregisterRunnerIfNeeded(session: ActiveRunnerSession) async {
        do {
            try await Self.deregisterRemoteRunner(
                apiClient: apiClient,
                repositoryFullName: session.repositoryFullName,
                runnerName: session.runnerName,
                offlineOnly: false
            )
        } catch {
            appendLog(.warning, source: session.repositoryFullName, message: "Best-effort API deregistration for \(session.runnerName): \(error.localizedDescription)", runID: session.id)
        }
    }

    // MARK: - Concurrency Orchestration Helpers

    private func setLocalRunnerVariableConcurrently(
        for repos: [Repository],
        enabled: Bool,
        stopOnFirstError: Bool
    ) async -> (succeeded: [Repository], firstError: Error?) {
        guard !repos.isEmpty else { return ([], nil) }
        let value = enabled ? "true" : "false"
        let api = apiClient
        let maxConcurrency = maxAPIConcurrency

        var succeeded: [Repository] = []
        var firstError: Error?

        await withTaskGroup(of: (Repository, Result<Void, Error>).self) { group in
            var iterator = repos.makeIterator()

            func enqueueNext() {
                guard firstError == nil || !stopOnFirstError,
                      let repo = iterator.next() else { return }
                group.addTask {
                    do {
                        try await api.upsertActionsVariable(
                            owner: repo.owner.login,
                            repo: repo.name,
                            name: AppSettings.actionsVariableName,
                            value: value
                        )
                        return (repo, .success(()))
                    } catch {
                        return (repo, .failure(error))
                    }
                }
            }

            for _ in 0..<min(maxConcurrency, repos.count) {
                enqueueNext()
            }

            while let (repo, result) = await group.next() {
                switch result {
                case .success:
                    succeeded.append(repo)
                    let suffix = enabled ? "" : " (cloud fallback active)"
                    appendLog(.info, source: repo.fullName, message: "Set \(AppSettings.actionsVariableName)=\(value)\(suffix)")
                case .failure(let error):
                    let level: LogLevel = enabled ? .error : .warning
                    appendLog(level, source: repo.fullName, message: "Failed to set \(AppSettings.actionsVariableName)=\(value): \(error.localizedDescription)")
                    if firstError == nil {
                        firstError = error
                        if stopOnFirstError {
                            group.cancelAll()
                        }
                    }
                }
                if firstError == nil || !stopOnFirstError {
                    enqueueNext()
                }
            }
        }

        return (succeeded, firstError)
    }

    private func terminateHandlesConcurrently(
        _ items: [(session: ActiveRunnerSession, handle: any RunningProcessHandle)],
        gracePeriodNanoseconds: UInt64
    ) async -> [String: Int32] {
        guard !items.isEmpty else { return [:] }
        var results: [String: Int32] = [:]
        await withTaskGroup(of: (String, Int32).self) { group in
            for item in items {
                group.addTask {
                    let code = await item.handle.terminateGracefully(gracePeriodNanoseconds: gracePeriodNanoseconds)
                    return (item.session.id, code)
                }
            }
            for await (runID, code) in group {
                results[runID] = code
            }
        }
        return results
    }

    private func cleanupSessionsConcurrently(
        _ sessions: [ActiveRunnerSession],
        autoCleanup: Bool
    ) async {
        guard !sessions.isEmpty else { return }
        let api = apiClient
        let storage = storageManager
        let maxConcurrency = maxAPIConcurrency

        await withTaskGroup(of: (ActiveRunnerSession, String?).self) { group in
            var iterator = sessions.makeIterator()

            func enqueueNext() {
                guard let session = iterator.next() else { return }
                group.addTask {
                    var warningMessage: String?
                    do {
                        try await Self.deregisterRemoteRunner(
                            apiClient: api,
                            repositoryFullName: session.repositoryFullName,
                            runnerName: session.runnerName,
                            offlineOnly: false
                        )
                    } catch {
                        warningMessage = "Best-effort API deregistration for \(session.runnerName): \(error.localizedDescription)"
                    }
                    if autoCleanup {
                        try? await storage.removeSandboxAsync(runID: session.id)
                    }
                    return (session, warningMessage)
                }
            }

            for _ in 0..<min(maxConcurrency, sessions.count) {
                enqueueNext()
            }

            while let (session, warning) = await group.next() {
                if let warning {
                    appendLog(.warning, source: session.repositoryFullName, message: warning, runID: session.id)
                }
                enqueueNext()
            }
        }
    }

    /// Stages an isolated per-run copy of the `actions/runner` distribution into `targetDir`.
    ///
    /// We intentionally copy/clone entries instead of symlinking from `binaryDir` because
    /// `actions/runner` (`config.sh` / `bin/Runner.Listener`) resolves symlinks via
    /// `AppContext.BaseDirectory` back to the shared cache directory and writes `.runner` /
    /// `.credentials*` there, causing subsequent ephemeral runs or concurrent repos to fail
    /// with "Cannot configure the runner because it is already configured."
    ///
    /// On macOS APFS, `FileManager.default.copyItem(at:to:)` automatically performs fast
    /// copy-on-write APFS clones with near-zero extra disk usage. On Linux, it performs a
    /// standard recursive copy.
    internal func stageRunnerDirectory(from binaryDir: URL, to targetDir: URL) async throws {
        let cleaned = try await Task.detached(priority: .utility) {
            try Self.stageRunnerDirectoryOffActor(from: binaryDir, to: targetDir)
        }.value

        if !cleaned.isEmpty {
            appendLog(
                .info,
                source: "Coordinator",
                message: "Removed \(cleaned.count) residual state item(s) from shared runner cache (\(cleaned.joined(separator: ", ")))."
            )
        }
    }

    private nonisolated static func stageRunnerDirectoryOffActor(from binaryDir: URL, to targetDir: URL) throws -> [String] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: binaryDir.path) else { return [] }

        // Self-heal any residual config/runtime state left in the shared binary cache by older builds.
        let cleaned = (try? RunnerBinaryManager.cleanRuntimeState(in: binaryDir)) ?? []

        if !fm.fileExists(atPath: targetDir.path) {
            try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        }

        let items = try fm.contentsOfDirectory(at: binaryDir, includingPropertiesForKeys: nil)
        for item in items {
            let name = item.lastPathComponent
            // Never copy mutable runner configuration or runtime state into a fresh sandbox.
            if RunnerBinaryManager.isRuntimeStateItemName(name) {
                continue
            }
            let dest = targetDir.appendingPathComponent(name)
            if !fm.fileExists(atPath: dest.path) {
                try fm.copyItem(at: item, to: dest)
            }
        }
        return cleaned
    }

    private func recordCompletedJob(
        session: ActiveRunnerSession,
        status: CompletedJobStatus,
        exitCode: Int32?,
        actionsURL: URL?,
        errorMessage: String?
    ) {
        let record = CompletedJobRecord(
            runID: session.id,
            repositoryFullName: session.repositoryFullName,
            runnerName: session.runnerName,
            jobName: session.currentJobName,
            status: status,
            startedAt: session.startedAt,
            finishedAt: Date(),
            exitCode: exitCode,
            logFileName: "\(session.id).log",
            actionsURL: actionsURL,
            errorMessage: errorMessage
        )
        completedJobs.removeAll { $0.runID == record.runID }
        completedJobs.insert(record, at: 0)
        if completedJobs.count > maxCompletedJobs {
            completedJobs.removeLast(completedJobs.count - maxCompletedJobs)
        }
        let snapshotRecords = completedJobs
        let storage = storageManager
        Task.detached(priority: .utility) {
            storage.saveCompletedJobs(snapshotRecords)
        }
    }

    private func persistRunManifest() {
        let storage = storageManager
        guard isGlobalSwitchEnabled || !activeSessions.isEmpty else {
            let previousTask = runManifestPersistenceTask
            previousTask?.cancel()
            runManifestPersistenceTask = Task.detached(priority: .utility) {
                await previousTask?.value
                storage.clearRunManifest()
            }
            return
        }
        let entries = activeSessions.values.map { session in
            RunnerRunManifestEntry(
                runID: session.id,
                repositoryFullName: session.repositoryFullName,
                runnerName: session.runnerName,
                processGroupID: activeHandles[session.id]?.processGroupIdentifier,
                startedAt: session.startedAt
            )
        }
        let manifest = RunnerRunManifest(
            enabledRepositories: isGlobalSwitchEnabled
                ? managedRepositories.filter { settings.isRepositoryEnabled($0.id) }.map(\.fullName)
                : [],
            activeEntries: entries,
            updatedAt: Date()
        )
        let previousTask = runManifestPersistenceTask
        runManifestPersistenceTask = Task.detached(priority: .utility) {
            await previousTask?.value
            guard !Task.isCancelled else { return }
            storage.saveRunManifest(manifest)
        }
    }

    private func clearRunManifestSerialized() async {
        let previousTask = runManifestPersistenceTask
        previousTask?.cancel()
        runManifestPersistenceTask = nil
        await previousTask?.value
        storageManager.clearRunManifest()
    }

    private func allocateSlotIndex(for runID: String) -> Int {
        let used = Set(activeSlotIndexByRunID.values)
        var candidate = 0
        while used.contains(candidate) {
            candidate += 1
        }
        activeSlotIndexByRunID[runID] = candidate
        return candidate
    }

    private func releaseSessionRuntimeTracking(for runID: String) {
        activeCachePathsByRunID.removeValue(forKey: runID)
        activeSlotIndexByRunID.removeValue(forKey: runID)
        activeSessionSecrets.removeValue(forKey: runID)
    }

    private func loadRuntimeSecretsForCurrentSettings() -> (
        proxyPassword: String?,
        customSecretValues: [UUID: String],
        redactionSecrets: [String]
    ) {
        guard let secretStore else {
            return (nil, [:], [])
        }
        var redactionSecrets: [String] = []
        let proxyPassword = (try? secretStore.loadProxyPassword()) ?? nil
        if let proxyPassword, !proxyPassword.isEmpty {
            redactionSecrets.append(proxyPassword)
            if let encoded = proxyPassword.addingPercentEncoding(withAllowedCharacters: .urlPasswordAllowed),
               !encoded.isEmpty,
               encoded != proxyPassword {
                redactionSecrets.append(encoded)
            }
        }

        var customSecretValues: [UUID: String] = [:]
        for entry in settings.customEnvironmentVariables where entry.isEnabled && entry.isSecret {
            if let value = (try? secretStore.loadCustomEnvironmentSecret(for: entry.id)) ?? nil, !value.isEmpty {
                customSecretValues[entry.id] = value
                redactionSecrets.append(value)
            }
        }
        return (proxyPassword, customSecretValues, redactionSecrets)
    }

    private func collectRedactionSecrets(for runID: String?) -> [String] {
        var secrets: [String] = []
        if let runID, let sessionSecrets = activeSessionSecrets[runID] {
            secrets.append(contentsOf: sessionSecrets)
        } else {
            for values in activeSessionSecrets.values {
                secrets.append(contentsOf: values)
            }
        }
        return secrets
    }

    private func appendLogEntry(_ level: LogLevel, source: String, message: String, runID: String? = nil) {
        let redactionSecrets = collectRedactionSecrets(for: runID)
        let sanitizedMessage = redactionSecrets.isEmpty
            ? message
            : SessionLogWriter.redact(message, secrets: redactionSecrets)
        let entry = RunnerLogEntry(level: level, source: source, message: sanitizedMessage, runID: runID)
        logBuffer.append(entry)
        logRevision &+= 1
        if onLogUpdate != nil {
            pendingLogDeltaEntries.append(entry)
            if pendingLogDeltaEntries.count > maxLogEntries {
                pendingLogDeltaEntries.removeFirst(pendingLogDeltaEntries.count - maxLogEntries)
            }
        }
        if let runID {
            sessionLogWriter.append(
                runID: runID,
                timestamp: entry.timestamp,
                level: level,
                source: source,
                message: sanitizedMessage
            )
        }
    }

    private func appendLog(_ level: LogLevel, source: String, message: String, runID: String? = nil) {
        appendLogEntry(level, source: source, message: message, runID: runID)
        scheduleCoalescedSnapshot()
    }

    private func flushPendingLogDeltaIfNeeded() {
        guard let onLogUpdate else { return }
        guard hasPendingLogClear || !pendingLogDeltaEntries.isEmpty else { return }
        let delta = RunnerLogDelta(
            revision: logRevision,
            appendedEntries: pendingLogDeltaEntries,
            wasCleared: hasPendingLogClear
        )
        pendingLogDeltaEntries.removeAll(keepingCapacity: true)
        hasPendingLogClear = false
        onLogUpdate(delta)
    }

    private func emitSnapshot() {
        pendingSnapshotFlushTask?.cancel()
        pendingSnapshotFlushTask = nil
        hasPendingSnapshot = false
        flushPendingLogDeltaIfNeeded()
        onStateChange?(makeSnapshot(includeLogs: onLogUpdate == nil))
    }

    private func scheduleCoalescedSnapshot() {
        hasPendingSnapshot = true
        if outputFlushIntervalNanoseconds == 0 {
            emitSnapshot()
            return
        }
        guard pendingSnapshotFlushTask == nil else { return }
        let interval = outputFlushIntervalNanoseconds
        pendingSnapshotFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .nanoseconds(interval))
            guard !Task.isCancelled else { return }
            await self?.flushPendingSnapshotIfNeeded()
        }
    }

    private func flushPendingSnapshotIfNeeded() {
        pendingSnapshotFlushTask = nil
        guard hasPendingSnapshot else { return }
        hasPendingSnapshot = false
        flushPendingLogDeltaIfNeeded()
        onStateChange?(makeSnapshot(includeLogs: onLogUpdate == nil))
    }
}
