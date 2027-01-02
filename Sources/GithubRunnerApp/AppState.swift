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
}

@MainActor
public final class LogStore: ObservableObject {
    @Published public private(set) var entries: [RunnerLogEntry] = []
    public var onRequestClear: (@MainActor () async -> Void)?

    public init() {}

    public func update(_ newEntries: [RunnerLogEntry]) {
        guard entries != newEntries else { return }
        entries = newEntries
    }

    public func clear() {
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

@MainActor
public final class AppState: ObservableObject {
    public let logStore = LogStore()

    // 导航与筛选单一数据源
    @Published public var selectedSection: SidebarItem? = .dashboard
    @Published public var selectedRepoFilter: RepoFilter = .all

    // 认证与启动恢复
    @Published public var currentUser: GitHubUser?
    @Published public private(set) var isRestoringSession = true
    @Published public var isAuthenticating = false
    @Published public var authError: String?
    @Published public var authErrorDetails: [String] = []

    // 仓库与工作流发现
    @Published public var repoStates: [RepositoryWorkflowState] = []
    @Published public var searchQuery = ""
    @Published public var isLoadingRepos = false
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

    // 存储与清理状态
    @Published public var storageBreakdown = StorageBreakdown()
    @Published public var lastCleanupResult: CleanupResult?
    @Published public private(set) var isCleaningStorage = false

    // 访达自动化权限
    @Published public private(set) var finderAutomationStatus: FinderAutomationStatus = .unknown
    @Published public private(set) var isRequestingFinderAutomation = false

    // 系统集成：防休眠、电源守卫、登录自启与系统通知
    @Published public private(set) var isPreventingSleep = false
    @Published public private(set) var powerStatus = PowerStatus()
    @Published public private(set) var autoPausedReason: String?
    @Published public private(set) var launchAtLoginStatus: LaunchAtLoginStatus = .notRegistered
    @Published public var launchAtLoginError: String?
    @Published public private(set) var notificationPermissionStatus: NotificationPermissionStatus = .unknown

    @Published public var settings: AppSettings {
        didSet {
            saveSettings()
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
    private var autoResumeTask: Task<Void, Never>?

    private var hasAttemptedLaunchRestore = false
    private var isManualStopping = false
    private var previousSessionsByID: [String: ActiveRunnerSession] = [:]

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

    public var sampleSeatbeltProfile: String {
        let sampleSandbox = storageManager.paths.sandboxesURL.appendingPathComponent("run-example", isDirectory: true)
        let sampleBinary = storageManager.paths.binariesURL.appendingPathComponent("actions-runner", isDirectory: true)
        return seatbeltBuilder.buildProfile(
            for: SeatbeltProfileConfiguration(
                sandboxRoot: sampleSandbox,
                runnerBinaryDirectory: sampleBinary,
                allowNetwork: true,
                extraReadPaths: settings.extraReadPaths,
                extraWritePaths: settings.extraWritePaths,
                appStorageRoot: storageManager.paths.baseURL
            )
        )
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

    // MARK: - 认证与会话恢复

    public func restoreSessionOnLaunch() async {
        guard !hasAttemptedLaunchRestore else { return }
        hasAttemptedLaunchRestore = true
        isRestoringSession = true
        defer { isRestoringSession = false }

        guard let savedToken = try? tokenStore.loadToken(), !savedToken.isEmpty else {
            return
        }
        await authenticate(token: savedToken, persist: false)

        if isAuthenticated,
           integrationPreferences.autoEnableRunnersOnLaunch,
           !managedRepositories.isEmpty,
           powerPauseReason(for: powerStatus) == nil {
            await setGlobalSwitch(true)
        }
    }

    public func authenticate(token: String, persist: Bool = true) async {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            authError = "请输入 GitHub 个人访问令牌（PAT）。"
            authErrorDetails = []
            return
        }

        isAuthenticating = true
        authError = nil
        authErrorDetails = []
        defer { isAuthenticating = false }

        let client = DefaultGitHubAPIClient(token: trimmed)
        do {
            let user = try await client.validateToken()
            if persist {
                try tokenStore.saveToken(trimmed)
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
                settings: settings
            )
            await newCoordinator.setStateChangeHandler { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    self?.applyCoordinatorSnapshot(snapshot)
                }
            }
            self.coordinator = newCoordinator
            self.currentUser = user
            self.previousSessionsByID = [:]

            await refreshRepositories()
        } catch {
            let mapped = SemanticCopy.mapError(error, fallback: "连接 GitHub 失败，请检查访问令牌后重试。")
            authError = mapped.message
            authErrorDetails = mapped.technicalDetails
        }
    }

    public func importFromGHCLI() async {
        isAuthenticating = true
        authError = nil
        authErrorDetails = []
        do {
            let token = try await ghCLIProvider.detectToken()
            isAuthenticating = false
            await authenticate(token: token, persist: true)
        } catch {
            isAuthenticating = false
            let mapped = SemanticCopy.mapError(error, fallback: "从本地 GitHub CLI 导入令牌失败。")
            authError = mapped.message
            authErrorDetails = mapped.technicalDetails
        }
    }

    public func signOut() async {
        isManualStopping = true
        autoPausedReason = nil
        autoResumeTask?.cancel()
        powerAssertionManager.releaseAssertionIfNeeded()
        isPreventingSleep = false

        if let coordinator {
            await coordinator.disableGlobalSwitch()
        }
        try? tokenStore.deleteToken()
        currentUser = nil
        apiClient = nil
        takeoverService = nil
        coordinator = nil
        repoStates = []
        previousSessionsByID = [:]
        coordinatorSnapshot = RunnerCoordinatorSnapshot()
        logStore.clear()
        authError = nil
        authErrorDetails = []
        globalSwitchError = nil
        globalSwitchErrorDetails = []
        repoError = nil
        repoErrorDetails = []
        isManualStopping = false
    }

    // MARK: - 仓库与工作流发现

    public func refreshRepositories() async {
        guard let apiClient, let takeoverService else { return }
        isLoadingRepos = true
        repoError = nil
        repoErrorDetails = []
        defer { isLoadingRepos = false }

        do {
            let repos = try await apiClient.listRepositories()
            var states: [RepositoryWorkflowState] = []
            try await withThrowingTaskGroup(of: RepositoryWorkflowState?.self) { group in
                for repo in repos.prefix(40) {
                    group.addTask {
                        try? await takeoverService.inspectRepository(repo)
                    }
                }
                for try await result in group {
                    if let state = result {
                        states.append(state)
                    }
                }
            }
            states.sort { lhs, rhs in
                if lhs.hasManagedWorkflows != rhs.hasManagedWorkflows {
                    return lhs.hasManagedWorkflows
                }
                if lhs.hasMacOSWorkflows != rhs.hasMacOSWorkflows {
                    return lhs.hasMacOSWorkflows
                }
                return lhs.repository.fullName.lowercased() < rhs.repository.fullName.lowercased()
            }
            repoStates = states
        } catch {
            let mapped = SemanticCopy.mapError(error, fallback: "同步 GitHub 仓库列表失败，请检查网络连接后重试。")
            repoError = mapped.message
            repoErrorDetails = mapped.technicalDetails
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
                runnerLabel: settings.runnerLabel
            )
            lastCreatedPR = pr
            await refreshRepositories()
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
        autoResumeTask?.cancel()

        if enabled {
            autoPausedReason = nil
            let managed = managedRepositories
            guard !managed.isEmpty else {
                globalSwitchError = "当前尚未接管任何 macOS 工作流，请先前往“仓库”页面发起接管 PR 并合并。"
                globalSwitchErrorDetails = []
                return
            }
            do {
                try await coordinator.enableGlobalSwitch(managedRepositories: managed)
                await refreshRepositories()
            } catch {
                let mapped = SemanticCopy.mapError(error, fallback: "开启本地 Mac 运行器失败，请稍后重试。")
                globalSwitchError = mapped.message
                globalSwitchErrorDetails = mapped.technicalDetails
                if integrationPreferences.notificationsEnabled && integrationPreferences.notifyOnRunnerError {
                    notificationManager.postNotification(
                        title: "本地运行器启动失败",
                        body: mapped.message
                    )
                }
            }
        } else {
            isManualStopping = true
            autoPausedReason = nil
            powerAssertionManager.releaseAssertionIfNeeded()
            isPreventingSleep = false
            await coordinator.disableGlobalSwitch()
            await refreshRepositories()
            isManualStopping = false
        }
    }

    public func shutdownForAppTermination() async {
        isManualStopping = true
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
            let breakdown = manager.computeStorageBreakdown(activeRunIDs: activeRunIDs)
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
        launchAtLoginError = result.errorMessage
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
            if coordinatorSnapshot.isGlobalSwitchEnabled && !coordinatorSnapshot.isTransitioning {
                Task { @MainActor [weak self] in
                    await self?.autoPauseLocalRunners(reason: reason, timeoutNanoseconds: 6_000_000_000)
                }
            }
        } else if autoPausedReason != nil,
                  integrationPreferences.autoResumeOnACPower,
                  !coordinatorSnapshot.isGlobalSwitchEnabled,
                  !coordinatorSnapshot.isTransitioning {
            scheduleAutoResumeAfterPowerRestored()
        }
    }

    private func handleSystemWillSleep() async {
        guard isAuthenticated,
              coordinator != nil,
              coordinatorSnapshot.isGlobalSwitchEnabled else {
            return
        }
        await autoPauseLocalRunners(
            reason: "系统即将休眠，已自动切换回 GitHub 云端运行器",
            timeoutNanoseconds: 4_000_000_000
        )
    }

    private func handleSystemDidWake() {
        guard isAuthenticated,
              autoPausedReason != nil,
              integrationPreferences.autoResumeOnACPower,
              powerPauseReason(for: powerStatus) == nil else {
            return
        }
        scheduleAutoResumeAfterPowerRestored()
    }

    private func autoPauseLocalRunners(reason: String, timeoutNanoseconds: UInt64) async {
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
        logStore.update(snapshot.logs)

        // 剥离高频日志与单行 lastMessage，避免编译输出触发整棵 SwiftUI 视图树重绘。
        let normalizedSessions = snapshot.activeSessions.map { session in
            ActiveRunnerSession(
                id: session.id,
                repositoryFullName: session.repositoryFullName,
                runnerName: session.runnerName,
                sandboxURL: session.sandboxURL,
                startedAt: session.startedAt,
                state: session.state,
                currentJobName: session.currentJobName,
                usingSandboxExec: session.usingSandboxExec,
                lastMessage: nil
            )
        }
        let normalizedSnapshot = RunnerCoordinatorSnapshot(
            isGlobalSwitchEnabled: snapshot.isGlobalSwitchEnabled,
            isTransitioning: snapshot.isTransitioning,
            installedBinary: snapshot.installedBinary,
            managedRepositories: snapshot.managedRepositories,
            activeSessions: normalizedSessions,
            logs: []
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
