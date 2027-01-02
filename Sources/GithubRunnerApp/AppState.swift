import AppKit
import Foundation
import SwiftUI
import GithubRunnerCore

public enum SidebarItem: String, CaseIterable, Identifiable, Sendable {
    case dashboard = "仪表盘"
    case repositories = "仓库"
    case jobHistory = "作业历史"
    case storage = "存储与沙箱"
    case logs = "活动日志"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .dashboard: return "gauge.with.dots.needle.33percent"
        case .repositories: return "folder.badge.gearshape"
        case .jobHistory: return "clock.arrow.circlepath"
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

public struct WorkflowDiffPreviewItem: Identifiable, Sendable {
    public let id: String
    public let workflow: DiscoveredWorkflow
    public let patchResult: WorkflowPatchResult
    /// 预先按行切分的 Diff 文本，避免 SwiftUI 每次重绘重新切分字符串。
    public let diffLines: [String]

    public init(workflow: DiscoveredWorkflow, patchResult: WorkflowPatchResult) {
        self.id = workflow.id
        self.workflow = workflow
        self.patchResult = patchResult
        self.diffLines = patchResult.diff.components(separatedBy: .newlines)
    }
}

public struct TakeoverPreviewContext: Identifiable {
    public let id = UUID()
    public let kind: WorkflowPullRequestKind
    public let repository: Repository
    public let items: [WorkflowDiffPreviewItem]
    public let targetRunnerLabel: String?

    public var workflow: DiscoveredWorkflow {
        items[0].workflow
    }

    public var patchResult: WorkflowPatchResult {
        items[0].patchResult
    }

    public var diffLines: [String] {
        items[0].diffLines
    }

    public var hasAnyChanges: Bool {
        items.contains { $0.patchResult.changed }
    }

    public init(
        kind: WorkflowPullRequestKind = .takeover,
        repository: Repository,
        items: [WorkflowDiffPreviewItem],
        targetRunnerLabel: String? = nil
    ) {
        self.kind = kind
        self.repository = repository
        self.items = items
        self.targetRunnerLabel = targetRunnerLabel
    }

    public init(
        repository: Repository,
        workflow: DiscoveredWorkflow,
        patchResult: WorkflowPatchResult
    ) {
        self.kind = .takeover
        self.repository = repository
        self.items = [WorkflowDiffPreviewItem(workflow: workflow, patchResult: patchResult)]
        self.targetRunnerLabel = nil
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
    let persistentCache: PersistentCacheSettings
    let basePath: String
    let sandboxesPath: String
    let binariesPath: String
}

@MainActor
public final class AppState: ObservableObject {
    public let logStore = LogStore()

    // 导航、快捷键与日志回放单一数据源
    @Published public var selectedSection: SidebarItem? = .dashboard
    @Published public var selectedRepoFilter: RepoFilter = .all
    @Published public var selectedLogRunID: String?
    @Published public var searchFocusRequestCount: Int = 0
    @Published public var clearLogsRequestCount: Int = 0

    // 认证与启动恢复
    @Published public var currentUser: GitHubUser?
    @Published public private(set) var tokenValidationResult: TokenValidationResult?
    @Published public private(set) var isRestoringSession = true
    @Published public private(set) var hasSavedToken = false
    @Published public var isAuthenticating = false
    @Published public var authError: String?
    @Published public var authErrorDetails: [String] = []
    @Published public var authErrorAction: ErrorRecoveryAction?
    @Published public private(set) var deviceFlowCode: GitHubDeviceCodeResponse?
    @Published public private(set) var deviceFlowExpiresAt: Date?
    @Published public private(set) var isPollingDeviceFlow = false

    // 宿主机环境预检
    @Published public private(set) var preflightChecks: [PreflightCheckItem] = []
    @Published public private(set) var isRunningPreflight = false

    // 跨仓库标签批量同步状态
    @Published public var batchLabelSyncStatusMessage: String?
    @Published public private(set) var isSyncingLabelsAcrossRepos = false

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
    @Published public var lastPersistentCacheCleanupResult: PersistentCacheCleanupResult?
    @Published public private(set) var isCleaningPersistentCache = false
    @Published public private(set) var storageRootValidation: StorageRootValidationResult?
    @Published public var storageSwitchError: String?
    @Published public private(set) var sampleSeatbeltProfile: String = ""
    @Published public private(set) var isLoadingSampleSeatbeltProfile = false

    // 代理与敏感环境变量钥匙串状态
    @Published public private(set) var hasSavedProxyPassword = false
    @Published public var secretStoreError: String?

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
                || oldValue.extraWritePaths != settings.extraWritePaths
                || oldValue.persistentCache != settings.persistentCache {
                cachedSeatbeltProfileKey = nil
                if !sampleSeatbeltProfile.isEmpty || isLoadingSampleSeatbeltProfile {
                    refreshSampleSeatbeltProfileIfNeeded()
                }
            }
            if oldValue.proxyConfiguration != settings.proxyConfiguration {
                rebuildNetworkClientsForCurrentProxy()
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
    private let secretStore: any EnvironmentSecretStore
    private let ghCLIProvider: GHCLIAuthProvider
    private var storageManager: StorageManager
    private let storageRootValidator = StorageRootValidator()
    private let allowlistPolicy = SeatbeltAllowlistPolicy()
    private let seatbeltBuilder = SeatbeltProfileBuilder()
    private let settingsKey = AppSettings.userDefaultsKey
    private let powerAssertionManager = PowerAssertionManager()
    private let notificationManager = NotificationManager.shared

    private var currentAuthToken: String?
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
    private var deviceFlowTask: Task<Void, Never>?
    private var preflightTask: Task<Void, Never>?
    private var cachedSeatbeltProfileKey: SampleSeatbeltCacheKey?

    private var hasAttemptedLaunchRestore = false
    private var isManualStopping = false
    private var previousSessionsByID: [String: ActiveRunnerSession] = [:]
    private var nextRepoPage: Int?
    private var repoRefreshGeneration: UInt64 = 0
    private var sleepCycleGeneration: UInt64 = 0

    public init(
        tokenStore: any TokenStore = KeychainTokenStore(),
        secretStore: any EnvironmentSecretStore = KeychainEnvironmentSecretStore(),
        ghCLIProvider: GHCLIAuthProvider = GHCLIAuthProvider(),
        storageManager: StorageManager? = nil
    ) {
        let loadedSettings = AppSettings.load(from: .standard, key: AppSettings.userDefaultsKey)
        self.tokenStore = tokenStore
        self.secretStore = secretStore
        self.ghCLIProvider = ghCLIProvider
        self.storageManager = storageManager ?? StorageManager(
            paths: AppStoragePaths.resolved(customRootPath: loadedSettings.customStorageRootPath)
        )
        self.settings = loadedSettings
        self.integrationPreferences = AppIntegrationPreferences.load()
        self.powerStatus = powerAssertionManager.currentPowerStatus
        self.launchAtLoginStatus = LaunchAtLoginManager.currentStatus()
        self.hasSavedProxyPassword = ((try? secretStore.loadProxyPassword()) ?? nil)?.isEmpty == false

        if let customPath = loadedSettings.customStorageRootPath {
            self.storageRootValidation = storageRootValidator.validate(customPath)
        } else {
            self.storageRootValidation = nil
        }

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

    public var oauthClientID: String? {
        GitHubDeviceFlowAuthService.resolveClientID()
    }

    public var isOAuthDeviceFlowAvailable: Bool {
        oauthClientID != nil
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

    public var isUsingCustomStorageRoot: Bool {
        settings.customStorageRootPath != nil
    }

    public var isExternalVolumeOffline: Bool {
        if storageBreakdown.isTargetVolumeOffline {
            return true
        }
        if let validation = storageRootValidation, validation.isExternalVolume && !validation.isVolumeMounted {
            return true
        }
        return storageManager.isTargetVolumeOffline()
    }

    public var configuredAllowlistCount: Int {
        settings.extraReadPaths.count + settings.extraWritePaths.count
    }

    private func currentSampleSeatbeltCacheKey() -> SampleSeatbeltCacheKey {
        SampleSeatbeltCacheKey(
            useSandboxExec: settings.useSandboxExec,
            extraReadPaths: settings.extraReadPaths,
            extraWritePaths: settings.extraWritePaths,
            persistentCache: settings.persistentCache,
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
        let sharedCacheURL = storageManager.paths.sharedCacheURL
        let extraReadPaths = settings.extraReadPaths
        let extraWritePaths = settings.extraWritePaths
        let cacheSettings = settings.persistentCache

        seatbeltProfileTask = Task.detached(priority: .userInitiated) { [weak self] in
            let sampleSandbox = sandboxesURL.appendingPathComponent("run-example", isDirectory: true)
            let sampleBinary = binariesURL.appendingPathComponent("actions-runner", isDirectory: true)
            let sampleCacheContext = PersistentCacheContext(
                sharedCacheRootURL: sharedCacheURL,
                settings: cacheSettings,
                repositoryIdentifier: "owner/repo",
                concurrencySlotIndex: 0
            )
            let profile = builder.buildProfile(
                for: SeatbeltProfileConfiguration(
                    sandboxRoot: sampleSandbox,
                    runnerBinaryDirectory: sampleBinary,
                    allowNetwork: true,
                    extraReadPaths: extraReadPaths,
                    extraWritePaths: extraWritePaths,
                    appStorageRoot: baseURL,
                    allowedPersistentCachePaths: sampleCacheContext.enabledDirectoryURLs().map(\.path)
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

    public func navigateToJobHistory() {
        selectedSection = .jobHistory
    }

    public func navigateToLogs(filter: String? = nil) {
        selectedLogRunID = nil
        if let filter, !filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            logStore.pendingFilter = filter
        }
        selectedSection = .logs
    }

    public func navigateToSessionLogs(runID: String) {
        selectedLogRunID = runID
        selectedSection = .logs
    }

    public func requestSearchFocus() {
        searchFocusRequestCount &+= 1
    }

    public func requestClearLogs() {
        clearLogsRequestCount &+= 1
    }

    public func refreshCurrentSection() async {
        switch selectedSection ?? .dashboard {
        case .dashboard:
            refreshStorage()
            await refreshRepositories()
            await runEnvironmentPreflight()
        case .repositories:
            await refreshRepositories()
        case .jobHistory:
            await refreshRepositories()
        case .storage:
            refreshStorage()
        case .logs:
            break
        }
    }

    /// 安全打开 GitHub 链接（仅允许 https://github.com 或 *.github.com，拒绝非法协议或凭据注入）。
    public func openSafeGitHubURL(_ url: URL?) {
        guard let url, GitHubURLSafety.isSafeGitHubURL(url) else { return }
        NSWorkspace.shared.open(url)
    }

    /// 加载指定运行 ID 的历史落盘日志（后台执行，同时返回磁盘文件是否仍存在以支持轮转降级提示）。
    public func loadSessionLogs(forRunID runID: String) async -> (text: String, isPersistedFile: Bool) {
        guard let coordinator else {
            return ("", false)
        }
        let persisted = await coordinator.hasPersistedLogFile(forRunID: runID)
        let text = (try? await coordinator.exportLogs(forRunID: runID)) ?? ""
        return (text, persisted)
    }

    /// 判断单个托管仓库是否已启用本地运行器。
    public func isRepositoryLocallyEnabled(_ repoID: Int) -> Bool {
        settings.isRepositoryEnabled(repoID)
    }

    /// 切换单个托管仓库的本地运行器开关（全局开启时将由协调器增量调和）。
    public func setRepositoryLocallyEnabled(_ repoID: Int, enabled: Bool) {
        let allIDs = managedRepositories.map(\.id)
        settings = settings.updatingRepositoryEnabled(
            repoID,
            enabled: enabled,
            allManagedRepoIDs: allIDs
        )
    }

    /// 精确停止单个活跃运行器会话，不影响其他运行器或全局开关。
    public func stopSession(runID: String, forceKill: Bool = false) async {
        guard let coordinator else { return }
        await coordinator.stopSession(runID: runID, forceKill: forceKill)
    }

    /// 立即进入优雅排空模式：新作业切回云端，等待在途作业完成后自动停机。
    public func drainGracefully() async {
        guard let coordinator else { return }
        isManualStopping = true
        isPowerGuardManuallyOverridden = false
        autoPausedReason = nil
        let affectedRepos = coordinatorSnapshot.managedRepositories.isEmpty
            ? managedRepositories
            : coordinatorSnapshot.managedRepositories
        await coordinator.drainAndStop()
        powerAssertionManager.releaseAssertionIfNeeded()
        isPreventingSleep = false
        await refreshRepositoriesIncrementally(affectedRepos)
        isManualStopping = false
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

        let httpClient = makeHTTPClientForCurrentProxy()
        let client = DefaultGitHubAPIClient(token: trimmed, httpClient: httpClient)
        do {
            let validation = try await client.validateTokenWithScopes()
            let user = validation.user
            if persist {
                try tokenStore.saveToken(trimmed)
                hasSavedToken = true
            }
            self.tokenValidationResult = validation
            self.currentAuthToken = trimmed
            self.apiClient = client
            self.takeoverService = WorkflowTakeoverService(apiClient: client)

            let binaryManager = RunnerBinaryManager(
                apiClient: client,
                httpClient: httpClient,
                storagePaths: storageManager.paths
            )
            let newCoordinator = RunnerCoordinator(
                apiClient: client,
                binaryManager: binaryManager,
                storageManager: storageManager,
                secretStore: secretStore,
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
            Task { [weak self] in
                await self?.runEnvironmentPreflight()
            }
        } catch {
            let mapped = SemanticCopy.mapError(error, fallback: "连接 GitHub 失败，请检查访问令牌后重试。")
            authError = mapped.message
            authErrorDetails = mapped.technicalDetails
            authErrorAction = mapped.recoveryAction
        }
    }

    /// 启动 GitHub OAuth Device Flow 浏览器一键登录。
    public func startOAuthDeviceFlow() async {
        guard let clientID = oauthClientID else {
            authError = "当前构建未配置 GitHub OAuth Client ID，请使用 gh CLI 或个人访问令牌登录。"
            authErrorDetails = []
            authErrorAction = nil
            return
        }

        cancelOAuthDeviceFlow()
        isAuthenticating = true
        isPollingDeviceFlow = true
        authError = nil
        authErrorDetails = []
        authErrorAction = nil

        let service = GitHubDeviceFlowAuthService(httpClient: makeHTTPClientForCurrentProxy())
        deviceFlowTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isPollingDeviceFlow = false
                self.isAuthenticating = false
            }
            do {
                let code = try await service.requestDeviceCode(clientID: clientID)
                guard !Task.isCancelled else { return }
                self.deviceFlowCode = code
                self.deviceFlowExpiresAt = Date().addingTimeInterval(TimeInterval(code.expiresIn))

                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code.userCode, forType: .string)
                if GitHubURLSafety.isSafeGitHubURL(code.verificationURI) {
                    NSWorkspace.shared.open(code.verificationURI)
                }

                let token = try await service.pollForAccessToken(
                    clientID: clientID,
                    deviceCode: code.deviceCode,
                    interval: code.interval,
                    expiresIn: code.expiresIn
                )
                guard !Task.isCancelled else { return }
                self.deviceFlowCode = nil
                self.deviceFlowExpiresAt = nil
                await self.authenticate(token: token.accessToken, persist: true)
            } catch is CancellationError {
                return
            } catch {
                self.deviceFlowCode = nil
                self.deviceFlowExpiresAt = nil
                let mapped = SemanticCopy.mapError(error, fallback: "GitHub 浏览器 OAuth 授权失败，请重试或改用 PAT 登录。")
                self.authError = mapped.message
                self.authErrorDetails = mapped.technicalDetails
                self.authErrorAction = mapped.recoveryAction
            }
        }
    }

    public func cancelOAuthDeviceFlow() {
        deviceFlowTask?.cancel()
        deviceFlowTask = nil
        deviceFlowCode = nil
        deviceFlowExpiresAt = nil
        isPollingDeviceFlow = false
        isAuthenticating = false
    }

    /// 异步执行 6 项宿主机环境预检（Xcode CLT、Git、GitHub 令牌与 API、运行器缓存、磁盘空间、访达自动化权限）。
    public func runEnvironmentPreflight() async {
        preflightTask?.cancel()
        isRunningPreflight = true

        let manager = storageManager
        let client = apiClient
        let minFreeDiskSpaceGB = settings.minFreeDiskSpaceGB
        let representativeRepository = managedRepositories.first ?? repoStates.first?.repository
        let automationState: PreflightAutomationState
        switch finderAutomationStatus {
        case .granted: automationState = .authorized
        case .denied: automationState = .denied
        case .notDetermined: automationState = .notDetermined
        case .finderNotRunning, .unknown: automationState = .unavailable
        }

        let engine = HostEnvironmentPreflightEngine()
        let task = Task { @MainActor [weak self] in
            let checks = await engine.runAllChecks(
                apiClient: client,
                representativeRepository: representativeRepository,
                storageManager: manager,
                minFreeDiskSpaceGB: minFreeDiskSpaceGB,
                finderAutomationProvider: { automationState }
            )
            guard !Task.isCancelled, let self else { return }
            self.preflightChecks = checks
            self.isRunningPreflight = false
        }
        preflightTask = task
        await task.value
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
        deviceFlowTask?.cancel()
        deviceFlowTask = nil
        preflightTask?.cancel()
        preflightTask = nil
        deviceFlowCode = nil
        deviceFlowExpiresAt = nil
        isPollingDeviceFlow = false
        tokenValidationResult = nil
        preflightChecks = []
        selectedLogRunID = nil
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
        currentAuthToken = nil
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

    // MARK: - 工作流接管、回滚与标签同步 PR

    public func prepareTakeover(repository: Repository, workflow: DiscoveredWorkflow) {
        prepareBatchTakeover(repository: repository, workflows: [workflow])
    }

    public func prepareBatchTakeover(repository: Repository, workflows: [DiscoveredWorkflow]) {
        guard let takeoverService, !workflows.isEmpty else { return }
        let items = workflows.map { workflow in
            let patchResult = takeoverService.previewTakeover(
                workflow: workflow,
                runnerLabel: settings.runnerLabel
            )
            return WorkflowDiffPreviewItem(workflow: workflow, patchResult: patchResult)
        }
        takeoverError = nil
        takeoverErrorDetails = []
        lastCreatedPR = nil
        takeoverPreview = TakeoverPreviewContext(
            kind: .takeover,
            repository: repository,
            items: items,
            targetRunnerLabel: settings.runnerLabel
        )
    }

    public func prepareRollback(repository: Repository, workflows: [DiscoveredWorkflow]) {
        guard let takeoverService, !workflows.isEmpty else { return }
        let items = workflows.map { workflow in
            let patchResult = takeoverService.previewRollback(workflow: workflow)
            return WorkflowDiffPreviewItem(workflow: workflow, patchResult: patchResult)
        }
        takeoverError = nil
        takeoverErrorDetails = []
        lastCreatedPR = nil
        takeoverPreview = TakeoverPreviewContext(
            kind: .rollback,
            repository: repository,
            items: items
        )
    }

    public func prepareLabelSync(repository: Repository, workflows: [DiscoveredWorkflow], newRunnerLabel: String) {
        guard let takeoverService, !workflows.isEmpty else { return }
        let items = workflows.map { workflow in
            let patchResult = takeoverService.previewLabelSync(
                workflow: workflow,
                newRunnerLabel: newRunnerLabel
            )
            return WorkflowDiffPreviewItem(workflow: workflow, patchResult: patchResult)
        }
        takeoverError = nil
        takeoverErrorDetails = []
        lastCreatedPR = nil
        takeoverPreview = TakeoverPreviewContext(
            kind: .labelSync,
            repository: repository,
            items: items,
            targetRunnerLabel: newRunnerLabel
        )
    }

    public func confirmTakeoverPR(selectedWorkflowIDs: Set<String>? = nil) async {
        guard let preview = takeoverPreview, let takeoverService else { return }
        let targetItems: [WorkflowDiffPreviewItem]
        if let selectedWorkflowIDs {
            targetItems = preview.items.filter { selectedWorkflowIDs.contains($0.id) && $0.patchResult.changed }
        } else {
            targetItems = preview.items.filter { $0.patchResult.changed }
        }
        guard !targetItems.isEmpty else { return }

        isCreatingPR = true
        takeoverError = nil
        takeoverErrorDetails = []
        defer { isCreatingPR = false }

        do {
            let pr: PullRequestSummary
            let workflows = targetItems.map(\.workflow)
            switch preview.kind {
            case .takeover:
                if targetItems.count == 1 {
                    pr = try await takeoverService.createTakeoverPullRequest(
                        repository: preview.repository,
                        workflow: targetItems[0].workflow,
                        runnerLabel: preview.targetRunnerLabel ?? settings.runnerLabel,
                        precomputedPatch: targetItems[0].patchResult
                    )
                } else {
                    pr = try await takeoverService.createBatchTakeoverPullRequest(
                        repository: preview.repository,
                        workflows: workflows,
                        runnerLabel: preview.targetRunnerLabel ?? settings.runnerLabel
                    )
                }
            case .rollback:
                pr = try await takeoverService.createRollbackPullRequest(
                    repository: preview.repository,
                    workflows: workflows
                )
            case .labelSync:
                pr = try await takeoverService.createLabelSyncPullRequest(
                    repository: preview.repository,
                    workflows: workflows,
                    newRunnerLabel: preview.targetRunnerLabel ?? settings.runnerLabel
                )
            }
            lastCreatedPR = pr
            await refreshRepositoriesIncrementally([preview.repository])
        } catch {
            let mapped = SemanticCopy.mapError(error, fallback: "创建工作流 Pull Request 失败，请检查令牌是否包含 repo 与 workflow 权限。")
            takeoverError = mapped.message
            takeoverErrorDetails = mapped.technicalDetails
        }
    }

    /// 在修改运行器标签后，为所有已接管仓库批量发起标签同步 PR。
    public func syncRunnerLabelAcrossManagedRepositories() async {
        guard let takeoverService, !isSyncingLabelsAcrossRepos else { return }
        let targets = repoStates.filter(\.hasManagedWorkflows)
        guard !targets.isEmpty else {
            batchLabelSyncStatusMessage = "当前没有需要同步标签的已接管仓库。"
            return
        }

        isSyncingLabelsAcrossRepos = true
        batchLabelSyncStatusMessage = nil
        defer { isSyncingLabelsAcrossRepos = false }

        let targetLabel = settings.runnerLabel
        var createdCount = 0
        var skippedCount = 0
        var failedRepos: [String] = []

        for state in targets {
            let managedWorkflows = state.workflows.filter { $0.status == .managed }
            guard !managedWorkflows.isEmpty else { continue }
            do {
                _ = try await takeoverService.createLabelSyncPullRequest(
                    repository: state.repository,
                    workflows: managedWorkflows,
                    newRunnerLabel: targetLabel
                )
                createdCount += 1
            } catch WorkflowTakeoverError.noChangesNeeded {
                skippedCount += 1
            } catch {
                failedRepos.append(state.repository.fullName)
            }
        }

        if failedRepos.isEmpty {
            batchLabelSyncStatusMessage = "已为 \(createdCount) 个仓库创建标签同步 PR（目标标签：\(targetLabel)）"
                + (skippedCount > 0 ? "，\(skippedCount) 个仓库已是最新标签。" : "。")
        } else {
            batchLabelSyncStatusMessage = "已创建 \(createdCount) 个同步 PR，\(failedRepos.count) 个仓库失败（\(failedRepos.joined(separator: "、"))）。"
        }
        await refreshRepositoriesIncrementally(targets.map(\.repository))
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

    // MARK: - 自定义统一存储根目录、持久化缓存与白名单管理

    public func validateCustomStorageRoot(_ rawPath: String) -> StorageRootValidationResult {
        storageRootValidator.validate(rawPath)
    }

    /// 运行时安全切换统一存储根目录（存在活跃作业时拦截；切换成功后同步重建 StorageManager 与协调器内部依赖）。
    @discardableResult
    public func switchStorageRoot(to rawPath: String?) async -> Bool {
        storageSwitchError = nil
        guard coordinatorSnapshot.activeSessions.isEmpty else {
            storageSwitchError = "当前仍有 \(coordinatorSnapshot.activeSessions.count) 个活跃运行器会话正在执行，请先停止并排空所有作业后再更改存储位置。"
            return false
        }

        let targetPaths: AppStoragePaths
        if let rawPath, !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let validation = storageRootValidator.validate(rawPath)
            storageRootValidation = validation
            guard validation.isValid else {
                storageSwitchError = validation.message
                return false
            }
            targetPaths = AppStoragePaths(baseURL: URL(fileURLWithPath: validation.normalizedPath, isDirectory: true))
            settings.customStorageRootPath = validation.normalizedPath
        } else {
            storageRootValidation = nil
            targetPaths = AppStoragePaths.defaultMacOSPaths()
            settings.customStorageRootPath = nil
        }

        let newStorageManager = StorageManager(paths: targetPaths)
        if let coordinator, let apiClient {
            let httpClient = makeHTTPClientForCurrentProxy()
            let newBinaryManager = RunnerBinaryManager(
                apiClient: apiClient,
                httpClient: httpClient,
                storagePaths: targetPaths
            )
            let updated = await coordinator.updateStorage(
                storageManager: newStorageManager,
                binaryManager: newBinaryManager
            )
            guard updated else {
                storageSwitchError = "当前检测到活跃作业正在运行，请先停止并排空作业后再重试切换。"
                return false
            }
        }

        self.storageManager = newStorageManager
        cachedSeatbeltProfileKey = nil
        refreshStorage()
        if !sampleSeatbeltProfile.isEmpty || isLoadingSampleSeatbeltProfile {
            refreshSampleSeatbeltProfileIfNeeded()
        }
        return true
    }

    /// 一键恢复系统盘默认本地存储根目录（`~/Library/Caches/GithubRunner`）。
    public func resetStorageRootToDefault() async {
        _ = await switchStorageRoot(to: nil)
    }

    /// 重新检测当前自定义外置卷的挂载状态并刷新存储容量。
    public func recheckStorageVolumeStatus() {
        if let customPath = settings.customStorageRootPath {
            storageRootValidation = storageRootValidator.validate(customPath)
        } else {
            storageRootValidation = nil
        }
        storageSwitchError = nil
        refreshStorage()
    }

    /// 评估一条路径在指定读写白名单模式下的风险等级。
    public func evaluateAllowlistPath(_ path: String, access: SeatbeltAllowlistAccess) -> SeatbeltAllowlistEvaluation {
        allowlistPolicy.evaluate(
            path: path,
            access: access,
            appStorageRoot: storageManager.paths.baseURL
        )
    }

    public func addExtraReadPaths(_ paths: [String]) {
        let merged = allowlistPolicy.deduplicateAndNormalize(settings.extraReadPaths + paths)
        settings.extraReadPaths = merged
        refreshSampleSeatbeltProfileIfNeeded()
    }

    public func removeExtraReadPath(_ path: String) {
        settings.extraReadPaths.removeAll { $0 == path }
        refreshSampleSeatbeltProfileIfNeeded()
    }

    public func addExtraWritePaths(_ paths: [String]) {
        let merged = allowlistPolicy.deduplicateAndNormalize(settings.extraWritePaths + paths)
        settings.extraWritePaths = merged
        refreshSampleSeatbeltProfileIfNeeded()
    }

    public func removeExtraWritePath(_ path: String) {
        settings.extraWritePaths.removeAll { $0 == path }
        refreshSampleSeatbeltProfileIfNeeded()
    }

    // MARK: - 网络代理与敏感环境变量钥匙串管理

    private func makeHTTPClientForCurrentProxy() -> URLSessionHTTPClient {
        let password = (try? secretStore.loadProxyPassword()) ?? nil
        return URLSessionHTTPClient(
            proxyConfiguration: settings.proxyConfiguration,
            proxyPassword: password
        )
    }

    private func rebuildNetworkClientsForCurrentProxy() {
        guard let token = currentAuthToken else { return }
        let httpClient = makeHTTPClientForCurrentProxy()
        let newAPIClient = DefaultGitHubAPIClient(token: token, httpClient: httpClient)
        self.apiClient = newAPIClient
        self.takeoverService = WorkflowTakeoverService(apiClient: newAPIClient)
        if let coordinator {
            let newBinaryManager = RunnerBinaryManager(
                apiClient: newAPIClient,
                httpClient: httpClient,
                storagePaths: storageManager.paths
            )
            Task {
                await coordinator.updateNetworkClients(
                    apiClient: newAPIClient,
                    binaryManager: newBinaryManager
                )
            }
        }
    }

    public func saveProxyPassword(_ password: String) {
        secretStoreError = nil
        do {
            try secretStore.saveProxyPassword(password)
            hasSavedProxyPassword = !password.isEmpty
            rebuildNetworkClientsForCurrentProxy()
        } catch {
            secretStoreError = "保存代理密码至钥匙串失败：\(error.localizedDescription)"
        }
    }

    public func clearProxyPassword() {
        secretStoreError = nil
        do {
            try secretStore.deleteProxyPassword()
            hasSavedProxyPassword = false
            rebuildNetworkClientsForCurrentProxy()
        } catch {
            secretStoreError = "清除钥匙串中的代理密码失败：\(error.localizedDescription)"
        }
    }

    /// 新增或更新一条自定义环境变量；若变量名非法或命中受保护安全变量则返回中文错误提示。
    @discardableResult
    public func upsertCustomEnvironmentVariable(
        id: UUID? = nil,
        key: String,
        value: String,
        isSecret: Bool,
        isEnabled: Bool = true
    ) -> String? {
        secretStoreError = nil
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if let validationError = SandboxEnvironmentBuilder.validateCustomEnvironmentKey(trimmedKey) {
            return validationError
        }

        let entryID = id ?? UUID()
        if isSecret {
            if !value.isEmpty {
                do {
                    try secretStore.saveCustomEnvironmentSecret(value, for: entryID)
                } catch {
                    let message = "保存敏感环境变量“\(trimmedKey)”至钥匙串失败：\(error.localizedDescription)"
                    secretStoreError = message
                    return message
                }
            }
        } else if let existingID = id {
            try? secretStore.deleteCustomEnvironmentSecret(for: existingID)
        }

        let entry = CustomEnvironmentEntry(
            id: entryID,
            key: trimmedKey,
            value: isSecret ? "" : value,
            isSecret: isSecret,
            isEnabled: isEnabled
        )
        if let existingIndex = settings.customEnvironmentVariables.firstIndex(where: { $0.id == entryID }) {
            settings.customEnvironmentVariables[existingIndex] = entry
        } else {
            settings.customEnvironmentVariables.append(entry)
        }
        return nil
    }

    public func deleteCustomEnvironmentVariable(id: UUID) {
        try? secretStore.deleteCustomEnvironmentSecret(for: id)
        settings.customEnvironmentVariables.removeAll { $0.id == id }
    }

    public func toggleCustomEnvironmentVariable(id: UUID, isEnabled: Bool) {
        guard let index = settings.customEnvironmentVariables.firstIndex(where: { $0.id == id }) else { return }
        settings.customEnvironmentVariables[index].isEnabled = isEnabled
    }

    public func hasStoredSecret(for entryID: UUID) -> Bool {
        ((try? secretStore.loadCustomEnvironmentSecret(for: entryID)) ?? nil)?.isEmpty == false
    }

    // MARK: - 存储统计与后台异步安全清理

    public func refreshStorage() {
        let manager = storageManager
        let activeRunIDs = coordinatorSnapshot.activeRunIDs
        let coord = coordinator
        storageRefreshTask?.cancel()
        storageRefreshTask = Task.detached(priority: .utility) { [weak self] in
            let activeCachePaths = await coord?.activePersistentCachePaths() ?? []
            let breakdown = manager.computeStorageBreakdown(
                activeRunIDs: activeRunIDs,
                activeCachePaths: activeCachePaths,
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

    public func clearPersistentCache(categories: Set<PersistentCacheCategory>? = nil) {
        guard !isCleaningPersistentCache else { return }
        isCleaningPersistentCache = true
        let manager = storageManager
        let coord = coordinator
        Task.detached(priority: .utility) { [weak self] in
            let activeCachePaths = await coord?.activePersistentCachePaths() ?? []
            let result = manager.clearPersistentCache(
                categories: categories,
                activeCachePaths: activeCachePaths
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.lastPersistentCacheCleanupResult = result
                self.isCleaningPersistentCache = false
                self.refreshStorage()
            }
        }
    }

    public func reclaimPersistentCacheNow() {
        guard !isCleaningPersistentCache else { return }
        isCleaningPersistentCache = true
        let manager = storageManager
        let coord = coordinator
        let budgetBytes = Int64(settings.persistentCache.maxCacheBudgetGB) * StorageManager.bytesPerGiB
        let retentionDays = settings.persistentCache.retentionDays
        Task.detached(priority: .utility) { [weak self] in
            let activeCachePaths = await coord?.activePersistentCachePaths() ?? []
            let result = manager.reclaimPersistentCache(
                maxBudgetBytes: budgetBytes,
                retentionDays: retentionDays,
                activeCachePaths: activeCachePaths
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.lastPersistentCacheCleanupResult = result
                self.isCleaningPersistentCache = false
                self.refreshStorage()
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
                try? await Task.sleep(for: .seconds(1800))
                guard !Task.isCancelled, let self else { break }
                let (manager, coord, activeRunIDs, maxBudgetBytes, retentionDays, currentBinaryDir, retainedVersions, cacheBudgetBytes, cacheRetentionDays) = await MainActor.run {
                    (
                        self.storageManager,
                        self.coordinator,
                        self.coordinatorSnapshot.activeRunIDs,
                        Int64(self.settings.maxStorageBudgetGB) * StorageManager.bytesPerGiB,
                        self.settings.sandboxRetentionDays,
                        self.coordinatorSnapshot.installedBinary?.directoryURL.lastPathComponent,
                        self.settings.retainedBinaryVersions,
                        Int64(self.settings.persistentCache.maxCacheBudgetGB) * StorageManager.bytesPerGiB,
                        self.settings.persistentCache.retentionDays
                    )
                }
                let result = manager.reclaimByPolicy(
                    activeRunIDs: activeRunIDs,
                    maxBudgetBytes: maxBudgetBytes,
                    retentionDays: retentionDays,
                    currentBinaryDirectoryName: currentBinaryDir,
                    retainedBinaryVersions: retainedVersions
                )
                let activeCachePaths = await coord?.activePersistentCachePaths() ?? []
                let cacheResult = manager.reclaimPersistentCache(
                    maxBudgetBytes: cacheBudgetBytes,
                    retentionDays: cacheRetentionDays,
                    activeCachePaths: activeCachePaths
                )
                if !result.removedSandboxIDs.isEmpty || !result.removedBinaryVersions.isEmpty || !cacheResult.removedPaths.isEmpty {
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
                try? await Task.sleep(for: .nanoseconds(timeoutNanoseconds))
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
            try? await Task.sleep(for: .seconds(2.5))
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
                isDraining: session.isDraining,
                actionsURL: session.actionsURL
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
