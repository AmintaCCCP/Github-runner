import Foundation
import SwiftUI
import GithubRunnerCore

public struct TakeoverPreviewContext: Identifiable {
    public let id = UUID()
    public let repository: Repository
    public let workflow: DiscoveredWorkflow
    public let patchResult: WorkflowPatchResult
}

@MainActor
public final class LogStore: ObservableObject {
    @Published public private(set) var entries: [RunnerLogEntry] = []

    public init() {}

    public func update(_ newEntries: [RunnerLogEntry]) {
        guard entries != newEntries else { return }
        entries = newEntries
    }

    public func clear() {
        guard !entries.isEmpty else { return }
        entries = []
    }
}

@MainActor
public final class AppState: ObservableObject {
    public let logStore = LogStore()
    @Published public var currentUser: GitHubUser?
    @Published public var isAuthenticating = false
    @Published public var authError: String?

    @Published public var repoStates: [RepositoryWorkflowState] = []
    @Published public var searchQuery = ""
    @Published public var showOnlyMacOSRepos = false
    @Published public var isLoadingRepos = false
    @Published public var repoError: String?

    @Published public var takeoverPreview: TakeoverPreviewContext?
    @Published public var isCreatingPR = false
    @Published public var takeoverError: String?
    @Published public var lastCreatedPR: PullRequestSummary?

    @Published public var coordinatorSnapshot = RunnerCoordinatorSnapshot()
    @Published public var globalSwitchError: String?

    @Published public var storageBreakdown = StorageBreakdown()
    @Published public var lastCleanupResult: CleanupResult?
    @Published public private(set) var finderAutomationStatus: FinderAutomationStatus = .unknown
    @Published public private(set) var isRequestingFinderAutomation = false

    @Published public var settings: AppSettings {
        didSet {
            saveSettings()
            if let coordinator {
                let updated = settings
                Task { await coordinator.updateSettings(updated) }
            }
        }
    }

    private let tokenStore: any TokenStore
    private let ghCLIProvider: GHCLIAuthProvider
    private let storageManager: StorageManager
    private let seatbeltBuilder = SeatbeltProfileBuilder()
    private let settingsKey = "com.amintacccp.github-runner.settings"

    private var apiClient: (any GitHubAPIClient)?
    private var takeoverService: WorkflowTakeoverService?
    private var coordinator: RunnerCoordinator?
    private var storageRefreshTask: Task<Void, Never>?
    private var lastStorageRefreshAt: Date = .distantPast

    public init(
        tokenStore: any TokenStore = KeychainTokenStore(),
        ghCLIProvider: GHCLIAuthProvider = GHCLIAuthProvider(),
        storageManager: StorageManager = StorageManager()
    ) {
        self.tokenStore = tokenStore
        self.ghCLIProvider = ghCLIProvider
        self.storageManager = storageManager
        if let data = UserDefaults.standard.data(forKey: settingsKey),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            self.settings = decoded
        } else {
            self.settings = AppSettings()
        }
        refreshStorage(force: true)
    }

    public var isAuthenticated: Bool {
        currentUser != nil
    }

    public var filteredRepoStates: [RepositoryWorkflowState] {
        repoStates.filter { state in
            if showOnlyMacOSRepos && !state.hasMacOSWorkflows {
                return false
            }
            let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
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
                extraWritePaths: settings.extraWritePaths
            )
        )
    }

    // MARK: - Authentication

    public func restoreSessionOnLaunch() async {
        guard let savedToken = try? tokenStore.loadToken(), !savedToken.isEmpty else {
            return
        }
        await authenticate(token: savedToken, persist: false)
    }

    public func authenticate(token: String, persist: Bool = true) async {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            authError = "Please enter a GitHub Personal Access Token."
            return
        }

        isAuthenticating = true
        authError = nil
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

            await refreshRepositories()
        } catch {
            authError = error.localizedDescription
        }
    }

    public func importFromGHCLI() async {
        isAuthenticating = true
        authError = nil
        do {
            let token = try await ghCLIProvider.detectToken()
            isAuthenticating = false
            await authenticate(token: token, persist: true)
        } catch {
            isAuthenticating = false
            authError = error.localizedDescription
        }
    }

    public func signOut() async {
        if let coordinator {
            await coordinator.disableGlobalSwitch()
        }
        try? tokenStore.deleteToken()
        currentUser = nil
        apiClient = nil
        takeoverService = nil
        coordinator = nil
        repoStates = []
        coordinatorSnapshot = RunnerCoordinatorSnapshot()
        logStore.clear()
        authError = nil
    }

    // MARK: - Repository & Workflow Discovery

    public func refreshRepositories() async {
        guard let apiClient, let takeoverService else { return }
        isLoadingRepos = true
        repoError = nil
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
            repoError = error.localizedDescription
        }
    }

    // MARK: - One-Time Workflow Takeover PR

    public func prepareTakeover(repository: Repository, workflow: DiscoveredWorkflow) {
        guard let takeoverService else { return }
        let patchResult = takeoverService.previewTakeover(
            workflow: workflow,
            runnerLabel: settings.runnerLabel
        )
        takeoverError = nil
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
            takeoverError = error.localizedDescription
        }
    }

    // MARK: - Global Switch

    public func setGlobalSwitch(_ enabled: Bool) async {
        guard let coordinator else { return }
        globalSwitchError = nil

        if enabled {
            let managed = managedRepositories
            guard !managed.isEmpty else {
                globalSwitchError = "No managed workflows yet. Take over at least one macOS workflow PR and merge it first."
                return
            }
            do {
                try await coordinator.enableGlobalSwitch(managedRepositories: managed)
                await refreshRepositories()
            } catch {
                globalSwitchError = error.localizedDescription
            }
        } else {
            await coordinator.disableGlobalSwitch()
            await refreshRepositories()
        }
    }

    public func shutdownForAppTermination() async {
        if let coordinator {
            await coordinator.shutdownForAppTermination()
        }
    }

    public func clearLogs() async {
        logStore.clear()
        if let coordinator {
            await coordinator.clearLogs()
        }
    }

    // MARK: - Storage & Cleanup

    public func refreshStorage(force: Bool = true) {
        let now = Date()
        if !force, now.timeIntervalSince(lastStorageRefreshAt) < 3.0 {
            return
        }
        lastStorageRefreshAt = now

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
        let result = storageManager.cleanupInactiveSandboxes(
            activeRunIDs: coordinatorSnapshot.activeRunIDs,
            clearLogs: clearLogs
        )
        lastCleanupResult = result
        refreshStorage(force: true)
    }

    // MARK: - macOS Automation Permissions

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

    private func applyCoordinatorSnapshot(_ snapshot: RunnerCoordinatorSnapshot) {
        logStore.update(snapshot.logs)

        // Strip high-frequency logs and per-line lastMessage so compiler stdout/stderr
        // only updates LogStore (LogsView) instead of redrawing the entire app hierarchy.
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

        let previousActiveRunIDs = coordinatorSnapshot.activeRunIDs
        if coordinatorSnapshot != normalizedSnapshot {
            coordinatorSnapshot = normalizedSnapshot
        }

        if previousActiveRunIDs != normalizedSnapshot.activeRunIDs {
            refreshStorage(force: true)
        }
    }

    private func saveSettings() {
        if let encoded = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(encoded, forKey: settingsKey)
        }
    }
}
