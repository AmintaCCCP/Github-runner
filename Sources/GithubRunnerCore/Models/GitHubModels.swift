import Foundation

public struct GitHubUser: Codable, Equatable, Sendable {
    public let id: Int
    public let login: String
    public let name: String?
    public let avatarURL: URL?

    enum CodingKeys: String, CodingKey {
        case id
        case login
        case name
        case avatarURL = "avatar_url"
    }

    public init(id: Int, login: String, name: String? = nil, avatarURL: URL? = nil) {
        self.id = id
        self.login = login
        self.name = name
        self.avatarURL = avatarURL
    }
}

public struct RepositoryOwner: Codable, Equatable, Sendable {
    public let login: String
    public let avatarURL: URL?

    enum CodingKeys: String, CodingKey {
        case login
        case avatarURL = "avatar_url"
    }

    public init(login: String, avatarURL: URL? = nil) {
        self.login = login
        self.avatarURL = avatarURL
    }
}

public struct Repository: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: Int
    public let name: String
    public let fullName: String
    public let owner: RepositoryOwner
    public let isPrivate: Bool
    public let defaultBranch: String
    public let htmlURL: URL
    public let description: String?
    public let updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case fullName = "full_name"
        case owner
        case isPrivate = "private"
        case defaultBranch = "default_branch"
        case htmlURL = "html_url"
        case description
        case updatedAt = "updated_at"
    }

    public init(
        id: Int,
        name: String,
        fullName: String,
        owner: RepositoryOwner,
        isPrivate: Bool,
        defaultBranch: String,
        htmlURL: URL,
        description: String? = nil,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.fullName = fullName
        self.owner = owner
        self.isPrivate = isPrivate
        self.defaultBranch = defaultBranch
        self.htmlURL = htmlURL
        self.description = description
        self.updatedAt = updatedAt
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

public struct GitHubContentItem: Codable, Equatable, Sendable {
    public let name: String
    public let path: String
    public let sha: String
    public let type: String
    public let content: String?
    public let encoding: String?
    public let htmlURL: URL?

    enum CodingKeys: String, CodingKey {
        case name
        case path
        case sha
        case type
        case content
        case encoding
        case htmlURL = "html_url"
    }

    public init(
        name: String,
        path: String,
        sha: String,
        type: String,
        content: String? = nil,
        encoding: String? = nil,
        htmlURL: URL? = nil
    ) {
        self.name = name
        self.path = path
        self.sha = sha
        self.type = type
        self.content = content
        self.encoding = encoding
        self.htmlURL = htmlURL
    }

    public var decodedUTF8Content: String? {
        guard let content else { return nil }
        if encoding == "base64" || encoding == nil {
            let cleaned = content.replacingOccurrences(of: "\n", with: "")
                .replacingOccurrences(of: "\r", with: "")
            guard let data = Data(base64Encoded: cleaned) else { return nil }
            return String(data: data, encoding: .utf8)
        }
        return content
    }
}

public struct ActionsVariable: Codable, Equatable, Sendable {
    public let name: String
    public let value: String
    public let createdAt: String?
    public let updatedAt: String?

    enum CodingKeys: String, CodingKey {
        case name
        case value
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(name: String, value: String, createdAt: String? = nil, updatedAt: String? = nil) {
        self.name = name
        self.value = value
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum LocalRunnerVariableState: String, Codable, Equatable, Sendable {
    case enabled
    case disabled
    case unset
    case unknown

    public var displayTitle: String {
        switch self {
        case .enabled: return "LOCAL_RUNNER_ENABLED=true"
        case .disabled: return "LOCAL_RUNNER_ENABLED=false"
        case .unset: return "Not Set"
        case .unknown: return "Unknown"
        }
    }
}

public struct PullRequestSummary: Codable, Identifiable, Equatable, Sendable {
    public let id: Int
    public let number: Int
    public let title: String
    public let state: String
    public let htmlURL: URL
    public let head: PullRequestRef
    public let base: PullRequestRef

    enum CodingKeys: String, CodingKey {
        case id
        case number
        case title
        case state
        case htmlURL = "html_url"
        case head
        case base
    }

    public init(
        id: Int,
        number: Int,
        title: String,
        state: String,
        htmlURL: URL,
        head: PullRequestRef,
        base: PullRequestRef
    ) {
        self.id = id
        self.number = number
        self.title = title
        self.state = state
        self.htmlURL = htmlURL
        self.head = head
        self.base = base
    }
}

public struct PullRequestRef: Codable, Equatable, Sendable {
    public let ref: String
    public let sha: String

    public init(ref: String, sha: String) {
        self.ref = ref
        self.sha = sha
    }
}

public struct RunnerTokenResponse: Codable, Equatable, Sendable {
    public let token: String
    public let expiresAt: String?

    enum CodingKeys: String, CodingKey {
        case token
        case expiresAt = "expires_at"
    }

    public init(token: String, expiresAt: String? = nil) {
        self.token = token
        self.expiresAt = expiresAt
    }
}

public struct SelfHostedRunner: Codable, Identifiable, Equatable, Sendable {
    public let id: Int
    public let name: String
    public let os: String
    public let status: String
    public let busy: Bool
    public let labels: [RunnerLabel]

    public init(id: Int, name: String, os: String, status: String, busy: Bool, labels: [RunnerLabel]) {
        self.id = id
        self.name = name
        self.os = os
        self.status = status
        self.busy = busy
        self.labels = labels
    }
}

public struct RunnerLabel: Codable, Equatable, Sendable {
    public let id: Int?
    public let name: String
    public let type: String?

    public init(id: Int? = nil, name: String, type: String? = nil) {
        self.id = id
        self.name = name
        self.type = type
    }
}

public struct SelfHostedRunnersResponse: Codable, Equatable, Sendable {
    public let totalCount: Int
    public let runners: [SelfHostedRunner]

    enum CodingKeys: String, CodingKey {
        case totalCount = "total_count"
        case runners
    }

    public init(totalCount: Int, runners: [SelfHostedRunner]) {
        self.totalCount = totalCount
        self.runners = runners
    }
}

public struct GitHubRelease: Codable, Equatable, Sendable {
    public let tagName: String
    public let name: String?
    public let body: String?
    public let assets: [GitHubReleaseAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case assets
    }

    public init(tagName: String, name: String? = nil, body: String? = nil, assets: [GitHubReleaseAsset]) {
        self.tagName = tagName
        self.name = name
        self.body = body
        self.assets = assets
    }
}

public struct GitHubReleaseAsset: Codable, Equatable, Sendable {
    public let name: String
    public let browserDownloadURL: URL
    public let size: Int64
    public let digest: String?

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
        case size
        case digest
    }

    public init(name: String, browserDownloadURL: URL, size: Int64, digest: String? = nil) {
        self.name = name
        self.browserDownloadURL = browserDownloadURL
        self.size = size
        self.digest = digest
    }
}

public enum WorkflowStatus: Equatable, Sendable {
    case unmanaged
    case prPending(PullRequestSummary)
    case managed
    case noMacOSJobs

    public var displayTitle: String {
        switch self {
        case .unmanaged: return "Unmanaged"
        case .prPending(let pr): return "PR #\(pr.number) Pending"
        case .managed: return "Managed (Local-First Ready)"
        case .noMacOSJobs: return "No macOS Jobs"
        }
    }
}

public struct MacOSJobMatch: Equatable, Sendable, Identifiable {
    public var id: String { jobName }
    public let jobName: String
    public let originalRunsOn: String
    public let isMatrix: Bool
    public let matrixVariable: String?
    public let needsOutputExpression: String?
    public let isManaged: Bool

    public init(
        jobName: String,
        originalRunsOn: String,
        isMatrix: Bool = false,
        matrixVariable: String? = nil,
        needsOutputExpression: String? = nil,
        isManaged: Bool = false
    ) {
        self.jobName = jobName
        self.originalRunsOn = originalRunsOn
        self.isMatrix = isMatrix
        self.matrixVariable = matrixVariable
        self.needsOutputExpression = needsOutputExpression
        self.isManaged = isManaged
    }
}

public struct DiscoveredWorkflow: Identifiable, Equatable, Sendable {
    public var id: String { "\(repositoryFullName):\(path)" }
    public let repositoryFullName: String
    public let name: String
    public let path: String
    public let sha: String
    public let content: String
    public let macOSJobs: [MacOSJobMatch]
    public let status: WorkflowStatus
    public let htmlURL: URL?

    public init(
        repositoryFullName: String,
        name: String,
        path: String,
        sha: String,
        content: String,
        macOSJobs: [MacOSJobMatch],
        status: WorkflowStatus,
        htmlURL: URL? = nil
    ) {
        self.repositoryFullName = repositoryFullName
        self.name = name
        self.path = path
        self.sha = sha
        self.content = content
        self.macOSJobs = macOSJobs
        self.status = status
        self.htmlURL = htmlURL
    }
}

/// 工作流自动化 PR 类型：接管路由、回滚还原或运行器标签同步。
public enum WorkflowPullRequestKind: String, Codable, Equatable, Sendable {
    case takeover
    case rollback
    case labelSync

    public var displayTitle: String {
        switch self {
        case .takeover: return "接管路由 PR"
        case .rollback: return "回滚还原 PR"
        case .labelSync: return "标签同步 PR"
        }
    }
}

public struct RepositoryWorkflowState: Identifiable, Equatable, Sendable {
    public var id: Int { repository.id }
    public let repository: Repository
    public let workflows: [DiscoveredWorkflow]
    public let variableState: LocalRunnerVariableState
    public let inspectionWarnings: [String]
    public let inspectionError: String?
    /// 仓库级待合并的批量接管 PR（如 `local-runner/enable-batch`）。
    public let pendingBatchTakeoverPR: PullRequestSummary?
    /// 仓库级待合并的工作流回滚 PR（如 `local-runner/rollback-*`）。
    public let pendingRollbackPR: PullRequestSummary?
    /// 仓库级待合并的运行器标签同步 PR（如 `local-runner/sync-label`）。
    public let pendingLabelSyncPR: PullRequestSummary?

    public var hasManagedWorkflows: Bool {
        workflows.contains { $0.status == .managed }
    }

    public var hasMacOSWorkflows: Bool {
        workflows.contains { $0.status != .noMacOSJobs }
    }

    public init(
        repository: Repository,
        workflows: [DiscoveredWorkflow],
        variableState: LocalRunnerVariableState,
        inspectionWarnings: [String] = [],
        inspectionError: String? = nil,
        pendingBatchTakeoverPR: PullRequestSummary? = nil,
        pendingRollbackPR: PullRequestSummary? = nil,
        pendingLabelSyncPR: PullRequestSummary? = nil
    ) {
        self.repository = repository
        self.workflows = workflows
        self.variableState = variableState
        self.inspectionWarnings = inspectionWarnings
        self.inspectionError = inspectionError
        self.pendingBatchTakeoverPR = pendingBatchTakeoverPR
        self.pendingRollbackPR = pendingRollbackPR
        self.pendingLabelSyncPR = pendingLabelSyncPR
    }
}

public struct RepositoryPage: Equatable, Sendable {
    public let repositories: [Repository]
    public let page: Int
    public let perPage: Int
    public let nextPage: Int?
    public let lastPage: Int?

    public var hasNextPage: Bool { nextPage != nil }

    public init(
        repositories: [Repository],
        page: Int = 1,
        perPage: Int = 40,
        nextPage: Int? = nil,
        lastPage: Int? = nil
    ) {
        self.repositories = repositories
        self.page = page
        self.perPage = perPage
        self.nextPage = nextPage
        self.lastPage = lastPage
    }
}

/// GitHub 访问令牌类型分类。
public enum GitHubTokenKind: String, Codable, Equatable, Sendable {
    case oauth
    case classicPAT
    case fineGrainedPAT
    case unknown

    public var displayTitle: String {
        switch self {
        case .oauth: return "GitHub OAuth 令牌"
        case .classicPAT: return "经典个人访问令牌（Classic PAT）"
        case .fineGrainedPAT: return "细粒度个人访问令牌（Fine-Grained PAT）"
        case .unknown: return "GitHub 访问令牌"
        }
    }
}

/// 细粒度 PAT 仓库级只读权限探测结果，用于在真正接管或启动前提前暴露 HTTP 403 权限缺口。
public struct FineGrainedPermissionProbeResult: Equatable, Sendable {
    public let repositoryFullName: String
    public let canReadActionsVariables: Bool
    public let canListSelfHostedRunners: Bool
    public let missingPermissions: [String]
    public let warnings: [String]

    public var hasPermissionGaps: Bool {
        !missingPermissions.isEmpty
    }

    public init(
        repositoryFullName: String,
        canReadActionsVariables: Bool,
        canListSelfHostedRunners: Bool,
        missingPermissions: [String] = [],
        warnings: [String] = []
    ) {
        self.repositoryFullName = repositoryFullName
        self.canReadActionsVariables = canReadActionsVariables
        self.canListSelfHostedRunners = canListSelfHostedRunners
        self.missingPermissions = missingPermissions
        self.warnings = warnings
    }
}

public struct TokenValidationResult: Equatable, Sendable {
    public let user: GitHubUser
    /// 经典 PAT 或 OAuth Token 返回的权限集合；细粒度 PAT 无 `X-OAuth-Scopes` 响应头时为 `nil`。
    public let scopes: Set<String>?
    public let missingRequiredScopes: [String]
    /// 识别出的令牌类型（OAuth / 经典 PAT / 细粒度 PAT）。
    public let tokenKind: GitHubTokenKind
    /// 针对细粒度 PAT 的可选只读权限探测结果。
    public let permissionProbe: FineGrainedPermissionProbeResult?

    public var hasRequiredScopes: Bool {
        missingRequiredScopes.isEmpty
    }

    public init(
        user: GitHubUser,
        scopes: Set<String>? = nil,
        missingRequiredScopes: [String] = [],
        tokenKind: GitHubTokenKind = .unknown,
        permissionProbe: FineGrainedPermissionProbeResult? = nil
    ) {
        self.user = user
        self.scopes = scopes
        self.missingRequiredScopes = missingRequiredScopes
        self.tokenKind = tokenKind
        self.permissionProbe = permissionProbe
    }
}

public struct RepositoryInspectionFailure: Equatable, Sendable, Identifiable {
    public var id: Int { repository.id }
    public let repository: Repository
    public let errorDescription: String
    public let statusCode: Int?
    public let isRateLimited: Bool
    public let isUnauthorized: Bool

    public init(
        repository: Repository,
        errorDescription: String,
        statusCode: Int? = nil,
        isRateLimited: Bool = false,
        isUnauthorized: Bool = false
    ) {
        self.repository = repository
        self.errorDescription = errorDescription
        self.statusCode = statusCode
        self.isRateLimited = isRateLimited
        self.isUnauthorized = isUnauthorized
    }
}

public struct BatchRepositoryInspectionResult: Equatable, Sendable {
    public let states: [RepositoryWorkflowState]
    public let failures: [RepositoryInspectionFailure]

    public var hasFailures: Bool { !failures.isEmpty }

    public init(
        states: [RepositoryWorkflowState],
        failures: [RepositoryInspectionFailure] = []
    ) {
        self.states = states
        self.failures = failures
    }
}

public struct WorkflowRunSummary: Codable, Identifiable, Equatable, Sendable {
    public let id: Int
    public let name: String?
    public let status: String?
    public let htmlURL: URL?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case status
        case htmlURL = "html_url"
    }

    public init(id: Int, name: String? = nil, status: String? = nil, htmlURL: URL? = nil) {
        self.id = id
        self.name = name
        self.status = status
        self.htmlURL = htmlURL
    }
}

public struct WorkflowRunsResponse: Codable, Equatable, Sendable {
    public let totalCount: Int
    public let workflowRuns: [WorkflowRunSummary]

    enum CodingKeys: String, CodingKey {
        case totalCount = "total_count"
        case workflowRuns = "workflow_runs"
    }

    public init(totalCount: Int, workflowRuns: [WorkflowRunSummary]) {
        self.totalCount = totalCount
        self.workflowRuns = workflowRuns
    }
}

public struct WorkflowJobSummary: Codable, Identifiable, Equatable, Sendable {
    public let id: Int
    public let runID: Int
    public let name: String
    public let status: String
    public let labels: [String]
    public let htmlURL: URL?

    enum CodingKeys: String, CodingKey {
        case id
        case runID = "run_id"
        case name
        case status
        case labels
        case htmlURL = "html_url"
    }

    public init(
        id: Int,
        runID: Int,
        name: String,
        status: String,
        labels: [String],
        htmlURL: URL? = nil
    ) {
        self.id = id
        self.runID = runID
        self.name = name
        self.status = status
        self.labels = labels
        self.htmlURL = htmlURL
    }
}

public struct WorkflowJobsResponse: Codable, Equatable, Sendable {
    public let totalCount: Int
    public let jobs: [WorkflowJobSummary]

    enum CodingKeys: String, CodingKey {
        case totalCount = "total_count"
        case jobs
    }

    public init(totalCount: Int, jobs: [WorkflowJobSummary]) {
        self.totalCount = totalCount
        self.jobs = jobs
    }
}

/// 匹配本地运行器标签的排队中 GitHub Actions 作业摘要。
public struct QueuedActionsJob: Identifiable, Equatable, Hashable, Sendable {
    public let id: Int
    public let runID: Int
    public let name: String
    public let labels: [String]
    public let htmlURL: URL?

    public init(
        id: Int,
        runID: Int,
        name: String,
        labels: [String],
        htmlURL: URL? = nil
    ) {
        self.id = id
        self.runID = runID
        self.name = name
        self.labels = labels
        self.htmlURL = htmlURL
    }
}

/// 轻量级排队作业轮询结果（支持 ETag / 304 Not Modified 条件请求）。
public struct QueuedActionsJobsPollResult: Equatable, Sendable {
    public let jobs: [QueuedActionsJob]
    public let etag: String?
    public let notModified: Bool
    public let isSupported: Bool

    public static let unsupported = QueuedActionsJobsPollResult(
        jobs: [],
        etag: nil,
        notModified: false,
        isSupported: false
    )

    public init(
        jobs: [QueuedActionsJob],
        etag: String? = nil,
        notModified: Bool = false,
        isSupported: Bool = true
    ) {
        self.jobs = jobs
        self.etag = etag
        self.notModified = notModified
        self.isSupported = isSupported
    }
}
