import Foundation

public struct RunnerCoordinatorSnapshot: Equatable, Sendable {
    public let isGlobalSwitchEnabled: Bool
    public let isTransitioning: Bool
    public let installedBinary: InstalledRunnerBinary?
    public let managedRepositories: [Repository]
    public let activeSessions: [ActiveRunnerSession]
    public let logs: [RunnerLogEntry]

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
        logs: [RunnerLogEntry] = []
    ) {
        self.isGlobalSwitchEnabled = isGlobalSwitchEnabled
        self.isTransitioning = isTransitioning
        self.installedBinary = installedBinary
        self.managedRepositories = managedRepositories
        self.activeSessions = activeSessions
        self.logs = logs
    }
}

public actor RunnerCoordinator {
    private let apiClient: any GitHubAPIClient
    private let binaryManager: any RunnerBinaryManaging
    private let processRunner: any ProcessRunner
    private let storageManager: StorageManager
    private let sandboxBuilder: SandboxEnvironmentBuilder
    private let seatbeltBuilder: SeatbeltProfileBuilder
    private let architecture: HostArchitecture
    private let sandboxExecPath: String
    private let maxLogEntries: Int
    private let maxCyclesPerRepo: Int? // Optional limit for deterministic testing
    private let outputFlushIntervalNanoseconds: UInt64

    private var settings: AppSettings
    private var isGlobalSwitchEnabled = false
    private var isTransitioning = false
    private var installedBinary: InstalledRunnerBinary?
    private var managedRepositories: [Repository] = []
    private var activeSessions: [String: ActiveRunnerSession] = [:]
    private var activeHandles: [String: any RunningProcessHandle] = [:]
    private var repoLoopTasks: [String: Task<Void, Never>] = [:]
    private var logs: [RunnerLogEntry] = []
    private var onStateChange: (@Sendable (RunnerCoordinatorSnapshot) -> Void)?
    private var pendingSnapshotFlushTask: Task<Void, Never>?
    private var hasPendingSnapshot = false

    public init(
        apiClient: any GitHubAPIClient,
        binaryManager: any RunnerBinaryManaging,
        processRunner: any ProcessRunner = FoundationProcessRunner(),
        storageManager: StorageManager = StorageManager(),
        sandboxBuilder: SandboxEnvironmentBuilder = SandboxEnvironmentBuilder(),
        seatbeltBuilder: SeatbeltProfileBuilder = SeatbeltProfileBuilder(),
        settings: AppSettings = AppSettings(),
        architecture: HostArchitecture = .current,
        sandboxExecPath: String = "/usr/bin/sandbox-exec",
        maxLogEntries: Int = 500,
        maxCyclesPerRepo: Int? = nil,
        outputFlushIntervalNanoseconds: UInt64 = 150_000_000
    ) {
        self.apiClient = apiClient
        self.binaryManager = binaryManager
        self.processRunner = processRunner
        self.storageManager = storageManager
        self.sandboxBuilder = sandboxBuilder
        self.seatbeltBuilder = seatbeltBuilder
        self.settings = settings
        self.architecture = architecture
        self.sandboxExecPath = sandboxExecPath
        self.maxLogEntries = maxLogEntries
        self.maxCyclesPerRepo = maxCyclesPerRepo
        self.outputFlushIntervalNanoseconds = outputFlushIntervalNanoseconds
    }

    public func setStateChangeHandler(_ handler: (@Sendable (RunnerCoordinatorSnapshot) -> Void)?) {
        self.onStateChange = handler
        emitSnapshot()
    }

    public func updateSettings(_ newSettings: AppSettings) {
        self.settings = newSettings
    }

    public func snapshot() -> RunnerCoordinatorSnapshot {
        RunnerCoordinatorSnapshot(
            isGlobalSwitchEnabled: isGlobalSwitchEnabled,
            isTransitioning: isTransitioning,
            installedBinary: installedBinary,
            managedRepositories: managedRepositories,
            activeSessions: activeSessions.values.sorted { $0.startedAt > $1.startedAt },
            logs: logs
        )
    }

    public func enableGlobalSwitch(managedRepositories repos: [Repository]) async throws {
        guard !isTransitioning else { return }
        isTransitioning = true
        managedRepositories = repos
        emitSnapshot()

        defer {
            isTransitioning = false
            emitSnapshot()
        }

        appendLog(.info, source: "Coordinator", message: "Enabling local macOS runner mode for \(repos.count) managed repo(s)...")

        let binary = try await binaryManager.ensureRunnerBinary(architecture: architecture) { [weak self] msg in
            Task { await self?.appendLog(.info, source: "BinaryManager", message: msg) }
        }
        installedBinary = binary

        // Enable LOCAL_RUNNER_ENABLED=true across all managed repositories
        for repo in repos {
            do {
                try await apiClient.upsertActionsVariable(
                    owner: repo.owner.login,
                    repo: repo.name,
                    name: AppSettings.actionsVariableName,
                    value: "true"
                )
                appendLog(.info, source: repo.fullName, message: "Set \(AppSettings.actionsVariableName)=true")
            } catch {
                appendLog(.error, source: repo.fullName, message: "Failed to set \(AppSettings.actionsVariableName)=true: \(error.localizedDescription)")
                throw error
            }
        }

        isGlobalSwitchEnabled = true
        emitSnapshot()

        for repo in repos {
            startEphemeralLoop(for: repo, binary: binary)
        }
    }

    public func disableGlobalSwitch() async {
        guard isGlobalSwitchEnabled || !repoLoopTasks.isEmpty || !activeHandles.isEmpty else {
            return
        }
        isTransitioning = true
        isGlobalSwitchEnabled = false
        emitSnapshot()

        appendLog(.info, source: "Coordinator", message: "Disabling local macOS runner mode and falling back to GitHub cloud runners...")

        // Cancel recycling loops
        for (_, task) in repoLoopTasks {
            task.cancel()
        }
        repoLoopTasks.removeAll()

        // Flip LOCAL_RUNNER_ENABLED=false across managed repositories first so new jobs route to cloud immediately
        for repo in managedRepositories {
            do {
                try await apiClient.upsertActionsVariable(
                    owner: repo.owner.login,
                    repo: repo.name,
                    name: AppSettings.actionsVariableName,
                    value: "false"
                )
                appendLog(.info, source: repo.fullName, message: "Set \(AppSettings.actionsVariableName)=false (cloud fallback active)")
            } catch {
                appendLog(.warning, source: repo.fullName, message: "Failed to set \(AppSettings.actionsVariableName)=false: \(error.localizedDescription)")
            }
        }

        // Terminate active runner processes and deregister
        let sessionsToStop = Array(activeSessions.values)
        for session in sessionsToStop {
            if let handle = activeHandles.removeValue(forKey: session.id) {
                handle.terminate()
            }
            if var updated = activeSessions[session.id] {
                updated.state = .stopping
                activeSessions[session.id] = updated
            }
            emitSnapshot()

            await deregisterRunnerIfNeeded(session: session)

            if settings.autoCleanupAfterJob {
                try? storageManager.removeSandbox(runID: session.id)
            }
            activeSessions.removeValue(forKey: session.id)
        }

        isTransitioning = false
        emitSnapshot()
        appendLog(.info, source: "Coordinator", message: "Local runner stopped cleanly. All workflows now route to GitHub cloud runners.")
    }

    public func shutdownForAppTermination() async {
        appendLog(.info, source: "Coordinator", message: "App terminating — performing graceful runner shutdown...")
        await disableGlobalSwitch()
    }

    public func clearLogs() {
        logs.removeAll()
        emitSnapshot()
    }

    // MARK: - Ephemeral Runner Loop

    private func startEphemeralLoop(for repo: Repository, binary: InstalledRunnerBinary) {
        repoLoopTasks[repo.fullName]?.cancel()
        repoLoopTasks[repo.fullName] = Task { [weak self] in
            guard let self else { return }
            var completedCycles = 0
            while !Task.isCancelled {
                let enabled = await self.isGlobalSwitchEnabled
                if !enabled { break }

                if let maxCycles = self.maxCyclesPerRepo, completedCycles >= maxCycles {
                    break
                }

                await self.runSingleEphemeralCycle(for: repo, binary: binary)
                completedCycles += 1

                let stillEnabled = await self.isGlobalSwitchEnabled
                if !stillEnabled || Task.isCancelled { break }

                // Brief pause before recycling a fresh ephemeral runner
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    private func runSingleEphemeralCycle(for repo: Repository, binary: InstalledRunnerBinary) async {
        let shortID = String(UUID().uuidString.prefix(8)).lowercased()
        let runID = "run-\(Int(Date().timeIntervalSince1970))-\(shortID)"
        let runnerName = "mac-local-\(repo.name)-\(shortID)"

        do {
            let layout = try sandboxBuilder.createSandbox(under: storageManager.paths.sandboxesURL, runID: runID)
            let canUseSandboxExec = settings.useSandboxExec && FileManager.default.isExecutableFile(atPath: sandboxExecPath)
            if settings.useSandboxExec && !canUseSandboxExec {
                appendLog(.warning, source: repo.fullName, message: "sandbox-exec not available at \(sandboxExecPath); falling back to directory-isolated execution.")
            }

            if canUseSandboxExec {
                let seatbeltConfig = SeatbeltProfileConfiguration(
                    sandboxRoot: layout.rootURL,
                    runnerBinaryDirectory: binary.directoryURL,
                    allowNetwork: true,
                    extraReadPaths: settings.extraReadPaths,
                    extraWritePaths: settings.extraWritePaths
                )
                try seatbeltBuilder.writeProfile(for: seatbeltConfig, to: layout.seatbeltProfileURL)
            }

            var session = ActiveRunnerSession(
                id: runID,
                repositoryFullName: repo.fullName,
                runnerName: runnerName,
                sandboxURL: layout.rootURL,
                state: .registering,
                usingSandboxExec: canUseSandboxExec
            )
            activeSessions[runID] = session
            emitSnapshot()

            // Stage an isolated per-run copy of the runner distribution into the sandbox working directory
            try stageRunnerDirectory(from: binary.directoryURL, to: layout.runnerWorkingURL)

            let regToken = try await apiClient.createRegistrationToken(owner: repo.owner.login, repo: repo.name)
            let env = sandboxBuilder.buildEnvironment(for: layout)

            let configResult = try await processRunner.run(
                executablePath: layout.runnerWorkingURL.appendingPathComponent("config.sh").path,
                arguments: [
                    "--url", repo.htmlURL.absoluteString,
                    "--token", regToken.token,
                    "--name", runnerName,
                    "--labels", settings.runnerLabel,
                    "--work", layout.workURL.path,
                    "--ephemeral",
                    "--unattended",
                    "--replace"
                ],
                workingDirectory: layout.runnerWorkingURL,
                environment: env
            )

            guard configResult.isSuccess else {
                throw NSError(
                    domain: "RunnerCoordinator",
                    code: Int(configResult.exitCode),
                    userInfo: [NSLocalizedDescriptionKey: "config.sh failed: \(configResult.stderr)"]
                )
            }

            session.state = .listening
            activeSessions[runID] = session
            emitSnapshot()
            appendLog(.info, source: repo.fullName, message: "Ephemeral runner \(runnerName) listening (sandbox-exec: \(canUseSandboxExec ? "ON" : "OFF"))")

            let runScript = layout.runnerWorkingURL.appendingPathComponent("run.sh").path
            let (execPath, execArgs): (String, [String]) = canUseSandboxExec
                ? (sandboxExecPath, ["-f", layout.seatbeltProfileURL.path, runScript])
                : (runScript, [])

            let handle = try processRunner.spawn(
                executablePath: execPath,
                arguments: execArgs,
                workingDirectory: layout.runnerWorkingURL,
                environment: env
            ) { [weak self] line in
                Task { await self?.handleRunnerOutput(runID: runID, repoFullName: repo.fullName, line: line) }
            }

            activeHandles[runID] = handle
            let exitCode = await handle.waitUntilExit()
            activeHandles.removeValue(forKey: runID)

            appendLog(.info, source: repo.fullName, message: "Ephemeral runner \(runnerName) exited with code \(exitCode).")

            if var finished = activeSessions[runID] {
                finished.state = .cleaningUp
                activeSessions[runID] = finished
                emitSnapshot()
            }

            if settings.autoCleanupAfterJob {
                try? storageManager.removeSandbox(runID: runID)
                appendLog(.info, source: repo.fullName, message: "Cleaned up ephemeral sandbox \(runID).")
            }

            activeSessions.removeValue(forKey: runID)
            emitSnapshot()
        } catch {
            appendLog(.error, source: repo.fullName, message: "Runner cycle \(runID) error: \(error.localizedDescription)")
            if var failed = activeSessions[runID] {
                failed.state = .failed
                failed.lastMessage = error.localizedDescription
                activeSessions[runID] = failed
                emitSnapshot()
            }
            if settings.autoCleanupAfterJob {
                try? storageManager.removeSandbox(runID: runID)
            }
            activeSessions.removeValue(forKey: runID)
            emitSnapshot()
        }
    }

    private func handleRunnerOutput(runID: String, repoFullName: String, line: String) {
        appendLogEntry(.runner, source: repoFullName, message: line)
        guard var session = activeSessions[runID] else {
            scheduleCoalescedSnapshot()
            return
        }
        let previousState = session.state
        let previousJobName = session.currentJobName
        session.lastMessage = line
        if line.contains("Running job:") {
            session.state = .runningJob
            if let range = line.range(of: "Running job:") {
                session.currentJobName = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
        }
        activeSessions[runID] = session

        if session.state != previousState || session.currentJobName != previousJobName {
            emitSnapshot()
        } else {
            scheduleCoalescedSnapshot()
        }
    }

    private func deregisterRunnerIfNeeded(session: ActiveRunnerSession) async {
        let parts = session.repositoryFullName.split(separator: "/")
        guard parts.count == 2 else { return }
        let owner = String(parts[0])
        let repo = String(parts[1])

        do {
            let removeToken = try await apiClient.createRemoveToken(owner: owner, repo: repo)
            let configScript = session.sandboxURL
                .appendingPathComponent("runner", isDirectory: true)
                .appendingPathComponent("config.sh")
            if FileManager.default.fileExists(atPath: configScript.path) {
                _ = try await processRunner.run(
                    executablePath: configScript.path,
                    arguments: ["remove", "--token", removeToken.token],
                    workingDirectory: configScript.deletingLastPathComponent()
                )
            } else {
                // Fallback: remove via GitHub API if runner directory was already cleaned up
                let runners = try await apiClient.listSelfHostedRunners(owner: owner, repo: repo)
                if let match = runners.first(where: { $0.name == session.runnerName }) {
                    try await apiClient.deleteSelfHostedRunner(owner: owner, repo: repo, runnerID: match.id)
                }
            }
        } catch {
            appendLog(.warning, source: session.repositoryFullName, message: "Best-effort deregistration for \(session.runnerName): \(error.localizedDescription)")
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
    internal func stageRunnerDirectory(from binaryDir: URL, to targetDir: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: binaryDir.path) else { return }

        // Self-heal any residual config/runtime state left in the shared binary cache by older builds.
        let cleaned = (try? RunnerBinaryManager.cleanRuntimeState(in: binaryDir)) ?? []
        if !cleaned.isEmpty {
            appendLog(
                .info,
                source: "Coordinator",
                message: "Removed \(cleaned.count) residual state item(s) from shared runner cache (\(cleaned.joined(separator: ", ")))."
            )
        }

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
    }

    private func appendLogEntry(_ level: LogLevel, source: String, message: String) {
        logs.append(RunnerLogEntry(level: level, source: source, message: message))
        if logs.count > maxLogEntries {
            logs.removeFirst(logs.count - maxLogEntries)
        }
    }

    private func appendLog(_ level: LogLevel, source: String, message: String) {
        appendLogEntry(level, source: source, message: message)
        scheduleCoalescedSnapshot()
    }

    private func emitSnapshot() {
        pendingSnapshotFlushTask?.cancel()
        pendingSnapshotFlushTask = nil
        hasPendingSnapshot = false
        onStateChange?(snapshot())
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
            try? await Task.sleep(nanoseconds: interval)
            guard !Task.isCancelled else { return }
            await self?.flushPendingSnapshotIfNeeded()
        }
    }

    private func flushPendingSnapshotIfNeeded() {
        pendingSnapshotFlushTask = nil
        guard hasPendingSnapshot else { return }
        hasPendingSnapshot = false
        onStateChange?(snapshot())
    }
}
