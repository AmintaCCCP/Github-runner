import AppKit
import Foundation
import SwiftUI
import GithubRunnerCore

public enum SidebarItem: String, CaseIterable, Identifiable, Sendable {
    case dashboard = "仪表盘"
    case repositories = "仓库"
    case storage = "存储与沙箱"
    case logs = "活动日志"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .dashboard: return "gauge.with.dots.needle.33percent"
        case .repositories: return "folder.badge.gearshape"
        case .storage: return "internaldrive"
        case .logs: return "terminal"
        }
    }
}

public enum RepoFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case macOS = "macOS 工作流"
    case managed = "已接管"

    public var id: String { rawValue }
}

public struct TakeoverPreviewContext: Identifiable {
    public let id = UUID()
    public let repository: Repository
    public let workflow: DiscoveredWorkflow
    public let patchResult: WorkflowPatchResult
    /// 预先按行切分的 Diff 文本，避免 SwiftUI 每次重绘重新切分字符串。
    public let diffLines: [String]

    public init(
        repository: Repository,
        workflow: DiscoveredWorkflow,
        patchResult: WorkflowPatchResult
    ) {
        self.repository = repository
        self.workflow = workflow
        self.patchResult = patchResult
        self.diffLines = patchResult.diff.components(separatedBy: .newlines)
    }
}

@MainActor
public final class LogStore: ObservableObject {
    @Published public private(set) var entries: [RunnerLogEntry] = []
    @Published public var pendingFilter: String?
    public var onRequestClear: (@MainActor () async -> Void)?

    private let maxEntries: Int
    private var lastAppliedRevision: UInt64 = 0

    public init(maxEntries: Int = 5000) {
        self.maxEntries = max(1, maxEntries)
    }

    /// 以 O(k) 增量追加方式应用来自协调器的日志增量，避免全量数组拷贝与 O(N) 相等比较。
    public func applyDelta(_ delta: RunnerLogDelta) {
        if delta.wasCleared {
            guard delta.revision == 0 || delta.revision >= lastAppliedRevision else { return }
            let trimmed = delta.appendedEntries.count > maxEntries
                ? Array(delta.appendedEntries.suffix(maxEntries))
                : delta.appendedEntries
            entries = trimmed
            lastAppliedRevision = delta.revision
            return
        }
        guard delta.revision > lastAppliedRevision || lastAppliedRevision == 0 else { return }
        lastAppliedRevision = delta.revision
        guard !delta.appendedEntries.isEmpty else { return }
        if delta.appendedEntries.count >= maxEntries {
            entries = Array(delta.appendedEntries.suffix(maxEntries))
        } else {
            entries.append(contentsOf: delta.appendedEntries)
            if entries.count > maxEntries {
                entries.removeFirst(entries.count - maxEntries)
            }
        }
    }

    public func update(_ newEntries: [RunnerLogEntry], revision: UInt64? = nil) {
        if let revision, revision > 0, revision <= lastAppliedRevision {
            return
        }
        guard entries != newEntries else {
            if let revision {
                lastAppliedRevision = revision
            }
            return
        }
        entries = newEntries.count > maxEntries ? Array(newEntries.suffix(maxEntries)) : newEntries
        if let revision {
            lastAppliedRevision = revision
        }
    }

    public func clear() {
        lastAppliedRevision = 0
        guard !entries.isEmpty else { return }
        entries = []
    }

    /// 供 LogsView 直接触发清空，同时清理本地列表与 RunnerCoordinator 日志缓冲，无需订阅 AppState。
    public func requestClear() async {
        if let onRequestClear {
            await onRequestClear()
        } else {
            clear()
        }
    }
}

private struct SampleSeatbeltCacheKey: Equatable, Sendable {
    let useSandboxExec: Bool
    let extraReadPaths: [String]
    let extraWritePaths: [String]
    let basePath: String
    let sandboxesPath: String
    let binariesPath: String
}

@MainActor
public final class AppState: ObservableObject {
    public let logStore = LogStore()

    // 导航与筛选单一数据源
    @Published public var selectedSection: SidebarItem? = .dashboard
    @Published public var selectedRepoFilter: RepoFilter = .all

    // 认证与启动恢复
    @Published public var currentUser: GitHubUser?
    @Published public private(set) var isRestoringSession = true
    @Published public private(set) var hasSavedToken = false
    @Published public var isAuthenticating = false
    @Published public var authError: String?
    @Published public var authErrorDetails: [String] = []
    @Published public var authErrorAction: ErrorRecoveryAction?

    // 仓库与工作流发现
    @Published public var repoStates: [RepositoryWorkflowState] = []
    @Published public var repoInspectionFailures: [RepositoryInspectionFailure] = []
    @Published public var searchQuery = ""
    @Published public var isLoadingRepos = false
    @Published public private(set) var isLoadingMoreRepos = false
    @Published public private(set) var isLookingUpRepo = false
    @Published public private(set) var hasMoreRepositories = false
    @Published public var repoError: String?
    @Published public var repoErrorDetails: [String] = []

    // 日志跨页筛选联动
    @Published public var pendingLogFilter: String?

    // 工作流接管 PR
    @Published public var takeoverPreview: TakeoverPreviewContext?
    @Published public var isCreatingPR = false
    @Published public var takeoverError: String?
    @Published public var takeoverErrorDetails: [String] = []
    @Published public var lastCreatedPR: PullRequestSummary?

    // 运行器协调器状态
    @Published public var coordinatorSnapshot = RunnerCoordinatorSnapshot()
    @Published public var globalSwitchError: String?
    @Published public var globalSwitchErrorDetails: [String] = []
    @Published public var globalSwitchErrorAction: ErrorRecoveryAction?

    // 存储与清理状态
    @Published public var storageBreakdown = StorageBreakdown()
    @Published public var lastCleanupResult: CleanupResult?
    @Published public private(set) var isCleaningStorage = false
    @Published public private(set) var sampleSeatbeltProfile: String = ""
    @Published public private(set) var isLoadingSampleSeatbeltProfile = false

    // 访达自动化权限
    @Published public private(set) var finderAutomationStatus: FinderAutomationStatus = .unknown
    @Published public private(set) var isRequestingFinderAutomation = false

    // 系统集成：防休眠、电源守卫、登录自启与系统通知
    @Published public private(set) var isPreventingSleep = false
    @Published public private(set) var powerStatus = PowerStatus()
    @Published public private(set) var autoPausedReason: String?
    @Published public private(set) var isPowerGuardManuallyOverridden = false
    @Published public private(set) var launchAtLoginStatus: LaunchAtLoginStatus = .notRegistered
    @Published public var launchAtLoginError: String?
    @Published public var launchAtLoginErrorDetails: [String] = []
    @Published public private(set) var notificationPermissionStatus: NotificationPermissionStatus = .unknown

    @Published public var settings: AppSettings {
        didSet {
            saveSettings()
            if oldValue.useSandboxExec != settings.useSandboxExec
                || oldValue.extraReadPaths != settings.extraReadPaths
                || oldValue.extraWritePaths != settings.extraWritePaths {
                cachedSeatbeltProfileKey = nil
                if !sampleSeatbeltProfile.isEmpty || isLoadingSampleSeatbeltProfile {
                    refreshSampleSeatbeltProfileIfNeeded()
                }
            }
            if let coordinator {
                let updated = settings
                Task { await coordinator.updateSettings(updated) }
            }
        }
    }

    @Published public var integrationPreferences: AppIntegrationPreferences {
        didSet {
            integrationPreferences.save()
            syncSleepAssertion()
            evaluatePowerGuard()
        }
    }

    private let tokenStore: any TokenStore
    private let ghCLIProvider: GHCLIAuthProvider
    private let storageManager: StorageManager
    private let seatbeltBuilder = SeatbeltProfileBuilder()
    private let settingsKey = AppSettings.userDefaultsKey
    private let powerAssertionManager = PowerAssertionManager()
    private let notificationManager = NotificationManager.shared

    private var apiClient: (any GitHubAPIClient)?
    private var takeoverService: WorkflowTakeoverService?
    private var coordinator: RunnerCoordinator?
    private var storageRefreshTask: Task<Void, Never>?
    private var cleanupTask: Task<Void, Never>?
    private var periodicReclaimTask: Task<Void, Never>?
    private var autoResumeTask: Task<Void, Never>?
    private var powerGuardTask: Task<Void, Never>?
    private var repoRefreshTask: Task<Void, Never>?
    private var seatbeltProfileTask: Task<Void, Never>?
    private var cachedSeatbeltProfileKey: SampleSeatbeltCacheKey?

    private var hasAttemptedLaunchRestore = false
    private var isManualStopping = false
    private var previousSessionsByID: [String: ActiveRunnerSession] = [:]
    private var nextRepoPage: Int?
    private var repoRefreshGeneration: UInt64 = 0
    private var sleepCycleGeneration: UInt64 = 0

    public init(
        tokenStore: any TokenStore = KeychainTokenStore(),
        ghCLIProvider: GHCLIAuthProvider = GHCLIAuthProvider(),
        storageManager: StorageManager = StorageManager()
    ) {
        self.tokenStore = tokenStore
        self.ghCLIProvider = ghCLIProvider
        self.storageManager = storageManager
        self.settings = AppSettings.load(from: .standard, key: settingsKey)
        self.integrationPreferences = AppIntegrationPreferences.load()
        self.powerStatus = powerAssertionManager.currentPowerStatus
        self.launchAtLoginStatus = LaunchAtLoginManager.currentStatus()

        logStore.onRequestClear = { [weak self] in
            await self?.clearLogs()
        }

        configurePowerCallbacks()
        refreshStorage()
        Task { [weak self] in
            await self?.refreshNotificationStatus()
        }
    }

    public var isAuthenticated: Bool {
        currentUser != nil
    }

    public var filteredRepoStates: [RepositoryWorkflowState] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return repoStates.filter { state in
            switch selectedRepoFilter {
            case .all:
                break
            case .macOS:
                guard state.hasMacOSWorkflows else { return false }
            case .managed:
                guard state.hasManagedWorkflows else { return false }
            }
            if query.isEmpty { return true }
            return state.repository.fullName.localizedCaseInsensitiveContains(query)
                || (state.repository.description?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    public var managedRepositories: [Repository] {
        repoStates.filter(\.hasManagedWorkflows).map(\.repository)
    }

    public var storageBasePath: String {
        storageManager.paths.baseURL.path
    }

    private func currentSampleSeatbeltCacheKey() -> SampleSeatbeltCacheKey {
        SampleSeatbeltCacheKey(
            useSandboxExec: settings.useSandboxExec,
            extraReadPaths: settings.extraReadPaths,
            extraWritePaths: settings.extraWritePaths,
            basePath: storageManager.paths.baseURL.path,
            sandboxesPath: storageManager.paths.sandboxesURL.path,
            binariesPath: storageManager.paths.binariesURL.path
        )
    }

    /// 按需在后台线程生成并缓存 Seatbelt 示例策略文本，避免视图刷新时在主线程同步执行路径规范化与磁盘探测。
    public func refreshSampleSeatbeltProfileIfNeeded() {
        let key = currentSampleSeatbeltCacheKey()
        if cachedSeatbeltProfileKey == key && !sampleSeatbeltProfile.isEmpty {
            return
        }

        seatbeltProfileTask?.cancel()
        isLoadingSampleSeatbeltProfile = true

        let builder = seatbeltBuilder
        let sandboxesURL = storageManager.paths.sandboxesURL
        let binariesURL = storageManager.paths.binariesURL
        let baseURL = storageManager.paths.baseURL
        let extraReadPaths = settings.extraReadPaths
        let extraWritePaths = settings.extraWritePaths

        seatbeltProfileTask = Task.detached(priority: .userInitiated) { [weak self] in
            let sampleSandbox = sandboxesURL.appendingPathComponent("run-example", isDirectory: true)
            let sampleBinary = binariesURL.appendingPathComponent("actions-runner", isDirectory: true)
            let profile = builder.buildProfile(
                for: SeatbeltProfileConfiguration(
                    sandboxRoot: sampleSandbox,
                    runnerBinaryDirectory: sampleBinary,
                    allowNetwork: true,
                    extraReadPaths: extraReadPaths,
                    extraWritePaths: extraWritePaths,
                    appStorageRoot: baseURL
                )
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                guard self.currentSampleSeatbeltCacheKey() == key else { return }
                self.sampleSeatbeltProfile = profile
                self.cachedSeatbeltProfileKey = key
                self.isLoadingSampleSeatbeltProfile = false
            }
        }
    }

    // MARK: - 导航辅助

    public func navigateToRepositories(filter: RepoFilter? = nil) {
        if let filter {
            selectedRepoFilter = filter
        }
        selectedSection = .repositories
    }

    public func navigateToStorage() {
        selectedSection = .storage
    }

    public func navigateToLogs(filter: String? = nil) {
        if let filter, !filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            pendingLogFilter = filter
            logStore.pendingFilter = filter
        }
        selectedSection = .logs
    }

    public func handleRecoveryAction(_ action: ErrorRecoveryAction) {
        switch action {
        case .retry:
            if isAuthenticated {
                Task { await setGlobalSwitch(true) }
            } else {
                Task { await retryRestoreSession() }
            }
        case .reauthenticate:
            if isAuthenticated {
                Task { await signOut() }
            } else {
                authError = nil
                authErrorDetails = []
                authErrorAction = nil
            }
        case .openSettings:
            openAutomationPrivacySettings()
        case .openStorage:
            navigateToStorage()
        case .openLogs:
            navigateToLogs()
        case .openGitHubTokenPage:
            if let url = URL(string: "https://github.com/settings/tokens/new?scopes=repo,workflow&description=GithubRunner") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    // MARK: - 认证与会话恢复

    public func restoreSessionOnLaunch() async {
        guard !hasAttemptedLaunchRestore else { return }
        hasAttemptedLaunchRestore = true
        await performSessionRestore()
    }

    public func retryRestoreSession() async {
        await performSessionRestore()
    }

    private func performSessionRestore() async {
        isRestoringSession = true
        defer { isRestoringSession = false }

        guard let savedToken = try? tokenStore.loadToken(), !savedToken.isEmpty else {
            hasSavedToken = false
            return
        }
        hasSavedToken = true
        await authenticate(token: savedToken, persist: false)

        if isAuthenticated,
           integrationPreferences.autoEnableRunnersOnLaunch,
           !managedRepositories.isEmpty {
            if let pauseReason = powerPauseReason(for: powerStatus) {
                autoPausedReason = pauseReason
            } else {
                await setGlobalSwitch(true)
            }
        }
    }

    public func authenticate(token: String, persist: Bool = true) async {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            authError = "请输入 GitHub 个人访问令牌（PAT）。"
            authErrorDetails = []
            authErrorAction = nil
            return
        }

        isAuthenticating = true
        authError = nil
        authErrorDetails = []
        authErrorAction = nil
        defer { isAuthenticating = false }

        let client = DefaultGitHubAPIClient(token: trimmed)
        do {
            let user = try await client.validateToken()
            if persist {
                try tokenStore.saveToken(trimmed)
                hasSavedToken = true
            }
            self.apiClient = client
            self.takeoverService = WorkflowTakeoverService(apiClient: client)

            let binaryManager = RunnerBinaryManager(
                apiClient: client,
                storagePaths: storageManager.paths
            )
            let newCoordinator = RunnerCoordinator(
                apiClient: client,
                binaryManager: binaryManager,
                storageManager: storageManager,
                settings: settings,
                networkMonitor: SystemNetworkPathMonitor(),
                onDemandPollingEnabled: true
            )
            await newCoordinator.setLogUpdateHandler { [weak self] delta in
                Task { @MainActor [weak self] in
                    self?.logStore.applyDelta(delta)
                }
            }
            await newCoordinator.setStateChangeHandler { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    self?.applyCoordinatorSnapshot(snapshot)
                }
            }
            self.coordinator = newCoordinator
            self.currentUser = user
            self.previousSessionsByID = [:]

            await refreshRepositories()
            await newCoordinator.reconcileOnStartup(managedRepositories: managedRepositories)
            startPeriodicReclaimTask()
        } catch {
            let mapped = SemanticCopy.mapError(error, fallback: "连接 GitHub 失败，请检查访问令牌后重试。")
            authError = mapped.message
            authErrorDetails = mapped.technicalDetails
            authErrorAction = mapped.recoveryAction
        }
    }

    public func importFromGHCLI() async {
        isAuthenticating = true
        authError = nil
        authErrorDetails = []
        authErrorAction = nil
        do {
            let token = try await ghCLIProvider.detectToken()
            isAuthenticating = false
            await authenticate(token: token, persist: true)
        } catch {
            isAuthenticating = false
            let mapped = SemanticCopy.mapError(error, fallback: "从本地 GitHub CLI 导入令牌失败。")
            authError = mapped.message
            authErrorDetails = mapped.technicalDetails
            authErrorAction = mapped.recoveryAction
        }
    }

    public func signOut() async {
        isManualStopping = true
        repoRefreshGeneration &+= 1
        sleepCycleGeneration &+= 1
        repoRefreshTask?.cancel()
        repoRefreshTask = nil
        seatbeltProfileTask?.cancel()
        seatbeltProfileTask = nil
        cachedSeatbeltProfileKey = nil
        sampleSeatbeltProfile = ""
        isLoadingSampleSeatbeltProfile = false
        periodicReclaimTask?.cancel()
        periodicReclaimTask = nil
        powerGuardTask?.cancel()
        powerGuardTask = nil
        autoResumeTask?.cancel()
        autoResumeTask = nil
        autoPausedReason = nil
        isPowerGuardManuallyOverridden = false
        powerAssertionManager.releaseAssertionIfNeeded()
        isPreventingSleep = false

        if let coordinator {
            await coordinator.disableGlobalSwitch()
        }
        try? tokenStore.deleteToken()
        hasSavedToken = false
        currentUser = nil
        apiClient = nil
        takeoverService = nil
        coordinator = nil
        repoStates = []
        repoInspectionFailures = []
        nextRepoPage = nil
        hasMoreRepositories = false
        isLoadingRepos = false
        isLoadingMoreRepos = false
        isLookingUpRepo = false
        previousSessionsByID = [:]
        coordinatorSnapshot = RunnerCoordinatorSnapshot()
        logStore.clear()
        authError = nil
        authErrorDetails = []
        authErrorAction = nil
        globalSwitchError = nil
        globalSwitchErrorDetails = []
        globalSwitchErrorAction = nil
        repoError = nil
        repoErrorDetails = []
        pendingLogFilter = nil
        isManualStopping = false
    }

    // MARK: - 仓库与工作流发现（分页加载、有界并发、SHA 缓存与直达查询）

    public func refreshRepositories() async {
        guard apiClient != nil, takeoverService != nil else { return }
        repoRefreshTask?.cancel()
        repoRefreshGeneration &+= 1
        let generation = repoRefreshGeneration

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.executeRefreshRepositories(generation: generation)
        }
        repoRefreshTask = task
        await task.value
    }

    private func executeRefreshRepositories(generation: UInt64) async {
        guard let apiClient, let takeoverService else { return }
        isLoadingRepos = true
        repoError = nil
        repoErrorDetails = []
        defer {
            if generation == repoRefreshGeneration {
                isLoadingRepos = false
            }
        }

        do {
            let page = try await apiClient.listRepositoriesPage(page: 1, perPage: 40)
            guard !Task.isCancelled, generation == repoRefreshGeneration else { return }

            let cachedByID = Dictionary(uniqueKeysWithValues: repoStates.map { ($0.repository.id, $0) })
            let batchResult = await takeoverService.inspectRepositories(
                page.repositories,
                cachedStatesByRepoID: cachedByID
            )
            guard !Task.isCancelled, generation == repoRefreshGeneration else { return }

            var mergedByID: [Int: RepositoryWorkflowState] = [:]
            for state in batchResult.states {
                mergedByID[state.repository.id] = state
            }
            // 对部分检查失败的仓库保留既有缓存状态，避免单仓异常导致页面信息丢失
            for failure in batchResult.failures {
                if mergedByID[failure.repository.id] == nil, let cached = cachedByID[failure.repository.id] {
                    mergedByID[failure.repository.id] = cached
                }
            }
            repoStates = WorkflowTakeoverService.sortRepositoryStates(Array(mergedByID.values))
            repoInspectionFailures = batchResult.failures
            if !batchResult.failures.isEmpty {
                repoError = "部分仓库（\(batchResult.failures.count) 个）同步失败，已保留本地缓存状态。"
                repoErrorDetails = batchResult.failures.map { "\($0.repository.fullName)：\($0.errorDescription)" }
            }
            nextRepoPage = page.nextPage
            hasMoreRepositories = page.hasNextPage
        } catch is CancellationError {
            return
        } catch {
            guard generation == repoRefreshGeneration else { return }
            let mapped = SemanticCopy.mapError(error, fallback: "同步 GitHub 仓库列表失败，请检查网络连接后重试。")
            repoError = mapped.message
            repoErrorDetails = mapped.technicalDetails
        }
    }

    public func loadMoreRepositories() async {
        guard let apiClient,
              let takeoverService,
              let pageToLoad = nextRepoPage,
              !isLoadingMoreRepos,
              !isLoadingRepos else {
            return
        }
        let generation = repoRefreshGeneration
        isLoadingMoreRepos = true
        repoError = nil
        repoErrorDetails = []
        defer {
            if generation == repoRefreshGeneration {
                isLoadingMoreRepos = false
            }
        }

        do {
            let page = try await apiClient.listRepositoriesPage(page: pageToLoad, perPage: 40)
            guard !Task.isCancelled, generation == repoRefreshGeneration else { return }

            let cachedByID = Dictionary(uniqueKeysWithValues: repoStates.map { ($0.repository.id, $0) })
            let batchResult = await takeoverService.inspectRepositories(
                page.repositories,
                cachedStatesByRepoID: cachedByID
            )
            guard !Task.isCancelled, generation == repoRefreshGeneration else { return }

            var mergedByID = cachedByID
            for state in batchResult.states {
                mergedByID[state.repository.id] = state
            }
            repoStates = WorkflowTakeoverService.sortRepositoryStates(Array(mergedByID.values))

            var failuresByID = Dictionary(uniqueKeysWithValues: repoInspectionFailures.map { ($0.id, $0) })
            for state in batchResult.states {
                failuresByID.removeValue(forKey: state.repository.id)
            }
            for failure in batchResult.failures {
                failuresByID[failure.id] = failure
            }
            repoInspectionFailures = Array(failuresByID.values)
                .sorted { $0.repository.fullName.lowercased() < $1.repository.fullName.lowercased() }

            nextRepoPage = page.nextPage
            hasMoreRepositories = page.hasNextPage
        } catch is CancellationError {
            return
        } catch {
            guard generation == repoRefreshGeneration else { return }
            let mapped = SemanticCopy.mapError(error, fallback: "加载更多仓库失败，请稍后重试。")
            repoError = mapped.message
            repoErrorDetails = mapped.technicalDetails
        }
    }

    public func lookupRepository(fullName: String) async {
        guard let apiClient, let takeoverService, !isLookingUpRepo else { return }
        let trimmed = fullName.trimmingCharacters(in: .whitespacesAndNewlines)
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: true)
        guard components.count == 2 else {
            repoError = "请输入有效的仓库全名，格式为 owner/repo。"
            repoErrorDetails = []
            return
        }

        let owner = String(components[0])
        let repoName = String(components[1])
        let generation = repoRefreshGeneration
        isLookingUpRepo = true
        repoError = nil
        repoErrorDetails = []
        defer {
            if generation == repoRefreshGeneration {
                isLookingUpRepo = false
            }
        }

        do {
            let repo = try await apiClient.getRepository(owner: owner, repo: repoName)
            guard generation == repoRefreshGeneration else { return }
            let state = try await takeoverService.inspectRepository(repo)
            guard generation == repoRefreshGeneration else { return }

            var mergedByID = Dictionary(uniqueKeysWithValues: repoStates.map { ($0.repository.id, $0) })
            mergedByID[repo.id] = state
            repoStates = WorkflowTakeoverService.sortRepositoryStates(Array(mergedByID.values))
            repoInspectionFailures.removeAll { $0.id == repo.id }
            searchQuery = repo.fullName
        } catch {
            guard generation == repoRefreshGeneration else { return }
            let mapped = SemanticCopy.mapError(error, fallback: "按名称查找仓库 \(trimmed) 失败，请检查仓库名称与访问权限。")
            repoError = mapped.message
            repoErrorDetails = mapped.technicalDetails
        }
    }

    /// 仅对发生状态变更的指定仓库执行局部增量刷新，避免全量拉取仓库列表。
    private func refreshRepositoriesIncrementally(_ repositories: [Repository]) async {
        guard let takeoverService, !repositories.isEmpty else { return }

        var seenIDs: Set<Int> = []
        let uniqueTargets = repositories.filter { seenIDs.insert($0.id).inserted }
        guard !uniqueTargets.isEmpty else { return }

        let generation = repoRefreshGeneration
        let cachedByID = Dictionary(uniqueKeysWithValues: repoStates.map { ($0.repository.id, $0) })
        let batchResult = await takeoverService.inspectRepositories(
            uniqueTargets,
            cachedStatesByRepoID: cachedByID
        )
        guard !Task.isCancelled, generation == repoRefreshGeneration else { return }

        var mergedByID = Dictionary(uniqueKeysWithValues: repoStates.map { ($0.repository.id, $0) })
        for state in batchResult.states {
            mergedByID[state.repository.id] = state
        }
        repoStates = WorkflowTakeoverService.sortRepositoryStates(Array(mergedByID.values))

        var failuresByID = Dictionary(uniqueKeysWithValues: repoInspectionFailures.map { ($0.id, $0) })
        for state in batchResult.states {
            failuresByID.removeValue(forKey: state.repository.id)
        }
        for failure in batchResult.failures {
            failuresByID[failure.id] = failure
        }
        repoInspectionFailures = Array(failuresByID.values)
            .sorted { $0.repository.fullName.lowercased() < $1.repository.fullName.lowercased() }

        if !batchResult.failures.isEmpty {
            repoError = "部分仓库（\(batchResult.failures.count) 个）增量刷新失败，已保留本地缓存状态。"
            repoErrorDetails = batchResult.failures.map { "\($0.repository.fullName)：\($0.errorDescription)" }
        } else if failuresByID.isEmpty {
            repoError = nil
            repoErrorDetails = []
        }
    }

    // MARK: - 一次性工作流接管 PR

    public func prepareTakeover(repository: Repository, workflow: DiscoveredWorkflow) {
        guard let takeoverService else { return }
        let patchResult = takeoverService.previewTakeover(
            workflow: workflow,
            runnerLabel: settings.runnerLabel
        )
        takeoverError = nil
        takeoverErrorDetails = []
        lastCreatedPR = nil
        takeoverPreview = TakeoverPreviewContext(
            repository: repository,
            workflow: workflow,
            patchResult: patchResult
        )
    }

    public func confirmTakeoverPR() async {
        guard let preview = takeoverPreview, let takeoverService else { return }
        isCreatingPR = true
        takeoverError = nil
        takeoverErrorDetails = []
        defer { isCreatingPR = false }

        do {
            let pr = try await takeoverService.createTakeoverPullRequest(
                repository: preview.repository,
                workflow: preview.workflow,
                runnerLabel: settings.runnerLabel,
                precomputedPatch: preview.patchResult
            )
            lastCreatedPR = pr
            await refreshRepositoriesIncrementally([preview.repository])
        } catch {
            let mapped = SemanticCopy.mapError(error, fallback: "创建接管 Pull Request 失败，请检查令牌是否包含 repo 与 workflow 权限。")
            takeoverError = mapped.message
            takeoverErrorDetails = mapped.technicalDetails
        }
    }

    // MARK: - 全局开关与生命周期

    public func setGlobalSwitch(_ enabled: Bool) async {
        guard let coordinator else { return }
        globalSwitchError = nil
        globalSwitchErrorDetails = []
        globalSwitchErrorAction = nil
        autoResumeTask?.cancel()
        powerGuardTask?.cancel()

        if enabled {
            if powerPauseReason(for: powerStatus) != nil {
                // 用户在电池/低电量守卫条件下手动开启，尊重用户意图并标记手动覆盖
                isPowerGuardManuallyOverridden = true
            }
            autoPausedReason = nil
            let managed = managedRepositories
            guard !managed.isEmpty else {
                globalSwitchError = "当前尚未接管任何 macOS 工作流，请先前往“仓库”页面发起接管 PR 并合并。"
                globalSwitchErrorDetails = []
                globalSwitchErrorAction = nil
                return
            }
            do {
                try await coordinator.enableGlobalSwitch(managedRepositories: managed)
                await refreshRepositoriesIncrementally(managed)
            } catch is CancellationError {
                globalSwitchError = "已取消运行器组件下载。"
                globalSwitchErrorDetails = []
                globalSwitchErrorAction = .retry
            } catch {
                let mapped = SemanticCopy.mapError(error, fallback: "开启本地 Mac 运行器失败，请稍后重试。")
                globalSwitchError = mapped.message
                globalSwitchErrorDetails = mapped.technicalDetails
                globalSwitchErrorAction = mapped.recoveryAction
                if integrationPreferences.notificationsEnabled && integrationPreferences.notifyOnRunnerError {
                    notificationManager.postNotification(
                        title: "本地运行器启动失败",
                        body: mapped.message
                    )
                }
            }
        } else {
            isManualStopping = true
            isPowerGuardManuallyOverridden = false
            autoPausedReason = nil
            let affectedRepos = coordinatorSnapshot.managedRepositories.isEmpty
                ? managedRepositories
                : coordinatorSnapshot.managedRepositories
            let hasRunningJobs = coordinatorSnapshot.activeSessions.contains { $0.state == .runningJob }
            if settings.gracefulDrainByDefault && hasRunningJobs {
                await coordinator.drainAndStop()
            } else {
                powerAssertionManager.releaseAssertionIfNeeded()
                isPreventingSleep = false
                await coordinator.disableGlobalSwitch()
            }
            powerAssertionManager.releaseAssertionIfNeeded()
            isPreventingSleep = false
            await refreshRepositoriesIncrementally(affectedRepos)
            isManualStopping = false
        }
    }

    public func forceStopImmediately() async {
        guard let coordinator else { return }
        isManualStopping = true
        isPowerGuardManuallyOverridden = false
        autoPausedReason = nil
        autoResumeTask?.cancel()
        powerGuardTask?.cancel()
        powerAssertionManager.releaseAssertionIfNeeded()
        isPreventingSleep = false
        let affectedRepos = coordinatorSnapshot.managedRepositories.isEmpty
            ? managedRepositories
            : coordinatorSnapshot.managedRepositories
        await coordinator.disableGlobalSwitch()
        await refreshRepositoriesIncrementally(affectedRepos)
        isManualStopping = false
    }

    public func cancelDownload() {
        guard let coordinator else { return }
        Task {
            await coordinator.cancelBinaryDownload()
        }
    }

    public func retryRepository(_ repositoryFullName: String) async {
        guard let coordinator else { return }
        await coordinator.retryRepository(repositoryFullName)
    }

    public func shutdownForAppTermination() async {
        isManualStopping = true
        sleepCycleGeneration &+= 1
        repoRefreshTask?.cancel()
        seatbeltProfileTask?.cancel()
        periodicReclaimTask?.cancel()
        powerGuardTask?.cancel()
        autoResumeTask?.cancel()
        powerAssertionManager.releaseAssertionIfNeeded()
        isPreventingSleep = false
        if let coordinator {
            await coordinator.shutdownForAppTermination()
        }
        isManualStopping = false
    }

    public func clearLogs() async {
        logStore.clear()
        if let coordinator {
            await coordinator.clearLogs()
        }
    }

    // MARK: - 存储统计与后台异步安全清理

    public func refreshStorage() {
        let manager = storageManager
        let activeRunIDs = coordinatorSnapshot.activeRunIDs
        storageRefreshTask?.cancel()
        storageRefreshTask = Task.detached(priority: .utility) { [weak self] in
            let breakdown = manager.computeStorageBreakdown(
                activeRunIDs: activeRunIDs,
                shouldCancel: { Task.isCancelled }
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.storageBreakdown != breakdown {
                    self.storageBreakdown = breakdown
                }
            }
        }
    }

    public func runSafeCleanup(clearLogs: Bool = false) {
        guard !isCleaningStorage else { return }
        isCleaningStorage = true

        let manager = storageManager
        let activeRunIDs = coordinatorSnapshot.activeRunIDs
        cleanupTask?.cancel()
        cleanupTask = Task.detached(priority: .utility) { [weak self] in
            let result = manager.cleanupInactiveSandboxes(
                activeRunIDs: activeRunIDs,
                clearLogs: clearLogs
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.lastCleanupResult = result
                self.isCleaningStorage = false
                self.refreshStorage()
            }
        }
    }

    public func removeSandbox(runID: String) {
        guard !isCleaningStorage else { return }
        let manager = storageManager
        let targetSizeBytes = storageBreakdown.sandboxes.first(where: { $0.runID == runID })?.sizeBytes ?? 0
        isCleaningStorage = true
        Task.detached(priority: .utility) { [weak self] in
            let errorMessage: String?
            do {
                try manager.removeSandbox(runID: runID)
                errorMessage = nil
            } catch {
                errorMessage = "移除沙箱 \(runID) 失败：\(error.localizedDescription)"
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isCleaningStorage = false
                if let errorMessage {
                    self.lastCleanupResult = CleanupResult(
                        removedSandboxIDs: [],
                        skippedActiveSandboxIDs: [],
                        reclaimedBytes: 0,
                        errors: [errorMessage]
                    )
                } else {
                    self.lastCleanupResult = CleanupResult(
                        removedSandboxIDs: [runID],
                        skippedActiveSandboxIDs: [],
                        reclaimedBytes: targetSizeBytes,
                        errors: []
                    )
                }
                self.refreshStorage()
            }
        }
    }

    private func startPeriodicReclaimTask() {
        periodicReclaimTask?.cancel()
        periodicReclaimTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_800_000_000_000)
                guard !Task.isCancelled, let self else { break }
                let (manager, activeRunIDs, maxBudgetBytes, retentionDays, currentBinaryDir, retainedVersions) = await MainActor.run {
                    (
                        self.storageManager,
                        self.coordinatorSnapshot.activeRunIDs,
                        Int64(self.settings.maxStorageBudgetGB) * StorageManager.bytesPerGiB,
                        self.settings.sandboxRetentionDays,
                        self.coordinatorSnapshot.installedBinary?.directoryURL.lastPathComponent,
                        self.settings.retainedBinaryVersions
                    )
                }
                let result = manager.reclaimByPolicy(
                    activeRunIDs: activeRunIDs,
                    maxBudgetBytes: maxBudgetBytes,
                    retentionDays: retentionDays,
                    currentBinaryDirectoryName: currentBinaryDir,
                    retainedBinaryVersions: retainedVersions
                )
                if !result.removedSandboxIDs.isEmpty || !result.removedBinaryVersions.isEmpty {
                    await MainActor.run { [weak self] in
                        self?.refreshStorage()
                    }
                }
            }
        }
    }

    // MARK: - macOS 自动化权限

    public func refreshFinderAutomationStatus() {
        Task.detached(priority: .utility) { [weak self] in
            let status = AutomationPermissionManager.determineFinderPermission(askUserIfNeeded: false)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.finderAutomationStatus != status {
                    self.finderAutomationStatus = status
                }
            }
        }
    }

    public func requestFinderAutomationPermission() {
        guard !isRequestingFinderAutomation else { return }
        isRequestingFinderAutomation = true

        Task.detached(priority: .userInitiated) { [weak self] in
            let status = AutomationPermissionManager.determineFinderPermission(askUserIfNeeded: true)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.finderAutomationStatus = status
                self.isRequestingFinderAutomation = false
            }
        }
    }

    public func openAutomationPrivacySettings() {
        AutomationPermissionManager.openAutomationPrivacySettings()
    }

    // MARK: - 登录自启与系统通知

    public func refreshLaunchAtLoginStatus() {
        launchAtLoginStatus = LaunchAtLoginManager.currentStatus()
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        let result = LaunchAtLoginManager.setEnabled(enabled)
        launchAtLoginStatus = result.status
        launchAtLoginError = result.error?.message
        launchAtLoginErrorDetails = result.error?.technicalDetails ?? []
    }

    public func openLoginItemsSettings() {
        LaunchAtLoginManager.openLoginItemsSettings()
    }

    public func refreshNotificationStatus() async {
        notificationPermissionStatus = await notificationManager.refreshAuthorizationStatus()
    }

    public func requestNotificationPermission() async {
        notificationPermissionStatus = await notificationManager.requestAuthorization()
    }

    public func openNotificationSettings() {
        notificationManager.openNotificationSettings()
    }

    // MARK: - 防休眠与电源守卫

    private func configurePowerCallbacks() {
        powerAssertionManager.onPowerStatusChanged = { [weak self] status in
            guard let self else { return }
            self.powerStatus = status
            self.evaluatePowerGuard()
        }
        powerAssertionManager.onSystemWillSleep = { [weak self] in
            guard let self else { return }
            Task { @MainActor [weak self] in
                await self?.handleSystemWillSleep()
            }
        }
        powerAssertionManager.onSystemDidWake = { [weak self] in
            guard let self else { return }
            self.handleSystemDidWake()
        }
    }

    private func syncSleepAssertion() {
        let hasRunningJobs = coordinatorSnapshot.activeSessions.contains { $0.state == .runningJob }
        powerAssertionManager.updateSleepAssertion(
            hasRunningJobs: hasRunningJobs,
            preventSleepEnabled: integrationPreferences.preventSleepWhileRunning
        )
        isPreventingSleep = powerAssertionManager.isPreventingSleep
    }

    private func powerPauseReason(for status: PowerStatus) -> String? {
        if integrationPreferences.pauseOnLowPowerMode && status.isLowPowerMode {
            return "系统已开启低电量模式，已自动暂停本地运行器并切回云端"
        }
        if integrationPreferences.pauseOnBatteryPower && status.isOnBattery {
            if let percent = status.batteryLevelPercent {
                return "当前为电池供电（\(percent)%），已自动暂停本地运行器并切回云端"
            }
            return "当前为电池供电，已自动暂停本地运行器并切回云端"
        }
        if status.isOnBattery,
           let percent = status.batteryLevelPercent,
           integrationPreferences.lowBatteryThresholdPercent > 0,
           percent <= integrationPreferences.lowBatteryThresholdPercent {
            return "电池电量低于 \(integrationPreferences.lowBatteryThresholdPercent)%（当前 \(percent)%），已自动暂停本地运行器"
        }
        return nil
    }

    private func evaluatePowerGuard() {
        guard isAuthenticated, coordinator != nil else { return }
        if let reason = powerPauseReason(for: powerStatus) {
            if isPowerGuardManuallyOverridden {
                return
            }
            if coordinatorSnapshot.isGlobalSwitchEnabled && !coordinatorSnapshot.isTransitioning {
                guard powerGuardTask == nil else { return }
                let generation = sleepCycleGeneration
                powerGuardTask = Task { @MainActor [weak self] in
                    defer { self?.powerGuardTask = nil }
                    await self?.autoPauseLocalRunners(
                        reason: reason,
                        timeoutNanoseconds: 6_000_000_000,
                        expectedGeneration: generation
                    )
                }
            }
        } else {
            if isPowerGuardManuallyOverridden {
                isPowerGuardManuallyOverridden = false
            }
            if autoPausedReason != nil,
               integrationPreferences.autoResumeOnACPower,
               !coordinatorSnapshot.isGlobalSwitchEnabled,
               !coordinatorSnapshot.isTransitioning {
                scheduleAutoResumeAfterPowerRestored()
            }
        }
    }

    private func handleSystemWillSleep() async {
        guard isAuthenticated,
              coordinator != nil,
              coordinatorSnapshot.isGlobalSwitchEnabled else {
            return
        }
        sleepCycleGeneration &+= 1
        let generation = sleepCycleGeneration
        powerGuardTask?.cancel()
        powerGuardTask = nil
        await autoPauseLocalRunners(
            reason: "系统即将休眠，已自动切换回 GitHub 云端运行器",
            timeoutNanoseconds: 3_000_000_000,
            expectedGeneration: generation
        )
    }

    private func handleSystemDidWake() {
        sleepCycleGeneration &+= 1
        powerGuardTask?.cancel()
        powerGuardTask = nil
        guard isAuthenticated,
              autoPausedReason != nil,
              integrationPreferences.autoResumeOnACPower,
              powerPauseReason(for: powerStatus) == nil else {
            return
        }
        scheduleAutoResumeAfterPowerRestored()
    }

    private func autoPauseLocalRunners(
        reason: String,
        timeoutNanoseconds: UInt64,
        expectedGeneration: UInt64
    ) async {
        guard let coordinator else { return }
        isManualStopping = true
        autoPausedReason = reason
        autoResumeTask?.cancel()
        powerAssertionManager.releaseAssertionIfNeeded()
        isPreventingSleep = false

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await coordinator.disableGlobalSwitch()
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            }
            await group.next()
            group.cancelAll()
        }
        isManualStopping = false

        guard sleepCycleGeneration == expectedGeneration else { return }
        if integrationPreferences.notificationsEnabled && integrationPreferences.notifyOnRunnerError {
            notificationManager.postNotification(
                title: "已自动切换至云端运行器",
                body: reason
            )
        }
    }

    private func scheduleAutoResumeAfterPowerRestored() {
        autoResumeTask?.cancel()
        autoResumeTask = Task { @MainActor [weak self] in
            // 等待网络与电源状态在唤醒/插电后稳定
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.isAuthenticated,
                  self.autoPausedReason != nil,
                  self.integrationPreferences.autoResumeOnACPower,
                  self.powerPauseReason(for: self.powerStatus) == nil,
                  !self.managedRepositories.isEmpty,
                  !self.coordinatorSnapshot.isGlobalSwitchEnabled else {
                return
            }
            await self.setGlobalSwitch(true)
        }
    }

    // MARK: - 协调器快照更新与通知派发

    private func applyCoordinatorSnapshot(_ snapshot: RunnerCoordinatorSnapshot) {
        if !snapshot.logs.isEmpty {
            logStore.update(snapshot.logs, revision: snapshot.logRevision)
        }

        // 剥离高频日志与非失败会话的单行 lastMessage，避免编译输出触发整棵 SwiftUI 视图树重绘；
        // 同时完整保留所有健康状态、排空状态、并发槽位、告警信息与下载进度字段。
        let normalizedSessions = snapshot.activeSessions.map { session -> ActiveRunnerSession in
            let failedSummary: String?
            if session.state == .failed, let message = session.lastMessage {
                let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.count > 240 {
                    failedSummary = String(trimmed.prefix(240)) + "…"
                } else {
                    failedSummary = trimmed.isEmpty ? nil : trimmed
                }
            } else {
                failedSummary = nil
            }
            return ActiveRunnerSession(
                id: session.id,
                repositoryFullName: session.repositoryFullName,
                runnerName: session.runnerName,
                sandboxURL: session.sandboxURL,
                startedAt: session.startedAt,
                state: session.state,
                currentJobName: session.currentJobName,
                usingSandboxExec: session.usingSandboxExec,
                lastMessage: failedSummary,
                isDraining: session.isDraining
            )
        }
        let normalizedSnapshot = RunnerCoordinatorSnapshot(
            isGlobalSwitchEnabled: snapshot.isGlobalSwitchEnabled,
            isTransitioning: snapshot.isTransitioning,
            installedBinary: snapshot.installedBinary,
            managedRepositories: snapshot.managedRepositories,
            activeSessions: normalizedSessions,
            logs: [],
            repositoryStatuses: snapshot.repositoryStatuses,
            completedJobs: snapshot.completedJobs,
            isNetworkOffline: snapshot.isNetworkOffline,
            isDraining: snapshot.isDraining,
            globalAlertMessage: snapshot.globalAlertMessage,
            activeConcurrencyCount: snapshot.activeConcurrencyCount,
            maxConcurrencyLimit: snapshot.maxConcurrencyLimit,
            downloadProgress: snapshot.downloadProgress
        )

        dispatchLifecycleNotificationsIfNeeded(newSessions: normalizedSessions)

        let previousActiveRunIDs = coordinatorSnapshot.activeRunIDs
        if coordinatorSnapshot != normalizedSnapshot {
            coordinatorSnapshot = normalizedSnapshot
        }

        syncSleepAssertion()

        if previousActiveRunIDs != normalizedSnapshot.activeRunIDs {
            refreshStorage()
        }
    }

    private func dispatchLifecycleNotificationsIfNeeded(newSessions: [ActiveRunnerSession]) {
        let newByID = Dictionary(uniqueKeysWithValues: newSessions.map { ($0.id, $0) })
        defer { previousSessionsByID = newByID }

        guard integrationPreferences.notificationsEnabled, !isManualStopping else { return }

        for session in newSessions {
            let previous = previousSessionsByID[session.id]
            let prevState = previous?.state

            if session.state == .runningJob && prevState != .runningJob {
                if integrationPreferences.notifyOnJobStart {
                    let jobLabel = session.currentJobName ?? "macOS 构建任务"
                    notificationManager.postNotification(
                        title: "本地作业已开始",
                        body: "\(session.repositoryFullName)：\(jobLabel)"
                    )
                }
            } else if prevState == .runningJob && (session.state == .cleaningUp || session.state == .listening || session.state == .stopped) {
                if integrationPreferences.notifyOnJobCompletion {
                    let jobLabel = previous?.currentJobName ?? "macOS 构建任务"
                    notificationManager.postNotification(
                        title: "本地作业已完成",
                        body: "\(session.repositoryFullName)：\(jobLabel)"
                    )
                }
            } else if session.state == .failed && prevState != .failed {
                if integrationPreferences.notifyOnRunnerError {
                    let jobLabel = session.currentJobName ?? previous?.currentJobName
                    let body = jobLabel.map { "\(session.repositoryFullName)（\($0)）执行失败，请查看活动日志。" }
                        ?? "\(session.repositoryFullName) 本地运行器出现异常，请查看活动日志。"
                    notificationManager.postNotification(
                        title: "本地运行器异常",
                        body: body
                    )
                }
            }
        }
    }

    private func saveSettings() {
        settings.save(to: .standard, key: settingsKey)
    }
}
