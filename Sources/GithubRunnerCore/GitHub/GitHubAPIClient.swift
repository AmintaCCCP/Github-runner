import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum GitHubAPIError: Error, LocalizedError, Equatable, Sendable {
    case invalidURL(String)
    case unauthorized
    case missingRequiredScopes([String])
    case notFound(String)
    case rateLimited(statusCode: Int, message: String, retryAfterSeconds: TimeInterval?, resetAt: Date?)
    case httpError(statusCode: Int, message: String)
    case decodingError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let path):
            return "无效的 GitHub API 地址：\(path)"
        case .unauthorized:
            return "GitHub 身份认证失败，请检查个人访问令牌是否有效，并确认已授予 repo 与 workflow 权限。"
        case .missingRequiredScopes(let scopes):
            let missingList = scopes.joined(separator: "、")
            return "GitHub 令牌缺少必需权限（\(missingList)）。请重新生成包含 repo 与 workflow 权限的个人访问令牌。"
        case .notFound(let resource):
            return "未找到对应的 GitHub 资源：\(resource)"
        case .rateLimited(_, let message, let retryAfterSeconds, let resetAt):
            if let retryAfterSeconds {
                let seconds = max(1, Int(retryAfterSeconds.rounded()))
                return "GitHub API 触发速率限制，请在约 \(seconds) 秒后重试（\(message)）。"
            }
            if let resetAt {
                let seconds = max(1, Int(resetAt.timeIntervalSinceNow.rounded()))
                return "GitHub API 触发速率限制，预计约 \(seconds) 秒后恢复（\(message)）。"
            }
            return "GitHub API 触发速率限制，请稍后重试（\(message)）。"
        case .httpError(let statusCode, let message):
            return "GitHub API 请求失败（状态码 \(statusCode)）：\(message)"
        case .decodingError(let details):
            return "解析 GitHub API 响应失败：\(details)"
        }
    }
}

public protocol GitHubAPIClient: Sendable {
    func validateToken() async throws -> GitHubUser
    func validateTokenWithScopes() async throws -> TokenValidationResult
    func probeFineGrainedTokenPermissions(owner: String, repo: String) async -> FineGrainedPermissionProbeResult
    func listRepositories(page: Int, perPage: Int) async throws -> [Repository]
    func listRepositoriesPage(page: Int, perPage: Int) async throws -> RepositoryPage
    func getRepository(owner: String, repo: String) async throws -> Repository
    func listWorkflowFiles(owner: String, repo: String) async throws -> [GitHubContentItem]
    func getFileContent(owner: String, repo: String, path: String, ref: String?) async throws -> GitHubContentItem
    func listOpenPullRequests(owner: String, repo: String) async throws -> [PullRequestSummary]
    func getActionsVariable(owner: String, repo: String, name: String) async throws -> ActionsVariable?
    func upsertActionsVariable(owner: String, repo: String, name: String, value: String) async throws
    func getBranchSHA(owner: String, repo: String, branch: String) async throws -> String
    func createBranch(owner: String, repo: String, branchName: String, fromSHA: String) async throws
    func deleteBranch(owner: String, repo: String, branchName: String) async throws
    func updateFile(
        owner: String,
        repo: String,
        path: String,
        content: String,
        sha: String,
        branch: String,
        message: String
    ) async throws
    func createPullRequest(
        owner: String,
        repo: String,
        title: String,
        body: String,
        head: String,
        base: String
    ) async throws -> PullRequestSummary
    func createRegistrationToken(owner: String, repo: String) async throws -> RunnerTokenResponse
    func createRemoveToken(owner: String, repo: String) async throws -> RunnerTokenResponse
    func listSelfHostedRunners(owner: String, repo: String) async throws -> [SelfHostedRunner]
    func deleteSelfHostedRunner(owner: String, repo: String, runnerID: Int) async throws
    func listQueuedWorkflowJobs(owner: String, repo: String, ifNoneMatch: String?) async throws -> QueuedActionsJobsPollResult
    func latestActionsRunnerRelease() async throws -> GitHubRelease
}

public extension GitHubAPIClient {
    func validateTokenWithScopes() async throws -> TokenValidationResult {
        let user = try await validateToken()
        return TokenValidationResult(user: user, scopes: nil, missingRequiredScopes: [], tokenKind: .unknown)
    }

    func probeFineGrainedTokenPermissions(owner: String, repo: String) async -> FineGrainedPermissionProbeResult {
        let fullName = "\(owner)/\(repo)"
        var canReadVariables = true
        var canListRunners = true
        var missingPermissions: [String] = []
        var warnings: [String] = []

        do {
            _ = try await getActionsVariable(owner: owner, repo: repo, name: AppSettings.actionsVariableName)
        } catch GitHubAPIError.httpError(let statusCode, let message) where statusCode == 403 {
            canReadVariables = false
            missingPermissions.append("Variables（读写）")
            warnings.append("查询仓库 Actions 变量返回 403：\(message)")
        } catch {
            warnings.append("查询仓库 Actions 变量失败：\(error.localizedDescription)")
        }

        do {
            _ = try await listSelfHostedRunners(owner: owner, repo: repo)
        } catch GitHubAPIError.httpError(let statusCode, let message) where statusCode == 403 {
            canListRunners = false
            missingPermissions.append("Administration（自托管运行器读写）")
            warnings.append("查询仓库自托管运行器列表返回 403：\(message)")
        } catch {
            warnings.append("查询仓库自托管运行器列表失败：\(error.localizedDescription)")
        }

        return FineGrainedPermissionProbeResult(
            repositoryFullName: fullName,
            canReadActionsVariables: canReadVariables,
            canListSelfHostedRunners: canListRunners,
            missingPermissions: missingPermissions,
            warnings: warnings
        )
    }

    func listRepositories() async throws -> [Repository] {
        try await listRepositories(page: 1, perPage: 100)
    }

    func listRepositoriesPage(page: Int = 1, perPage: Int = 40) async throws -> RepositoryPage {
        let repos = try await listRepositories(page: page, perPage: perPage)
        return RepositoryPage(
            repositories: repos,
            page: page,
            perPage: perPage,
            nextPage: nil,
            lastPage: nil
        )
    }

    func getRepository(owner: String, repo: String) async throws -> Repository {
        throw GitHubAPIError.notFound("\(owner)/\(repo)")
    }

    func getFileContent(owner: String, repo: String, path: String) async throws -> GitHubContentItem {
        try await getFileContent(owner: owner, repo: repo, path: path, ref: nil)
    }

    func deleteBranch(owner: String, repo: String, branchName: String) async throws {
        // 默认空实现，兼容未显式实现回滚删除的测试桩
    }

    func listQueuedWorkflowJobs(
        owner: String,
        repo: String,
        ifNoneMatch: String? = nil
    ) async throws -> QueuedActionsJobsPollResult {
        .unsupported
    }
}

public final class DefaultGitHubAPIClient: GitHubAPIClient, Sendable {
    private let token: String
    private let baseURL: URL
    private let httpClient: any HTTPClient
    private let decoder: JSONDecoder

    public init(
        token: String,
        baseURL: URL = URL(string: "https://api.github.com")!,
        httpClient: any HTTPClient = URLSessionHTTPClient()
    ) {
        self.token = token
        self.baseURL = baseURL
        self.httpClient = httpClient
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    public static let requiredOAuthScopes: [String] = ["repo", "workflow"]

    public func validateToken() async throws -> GitHubUser {
        let result = try await validateTokenWithScopes()
        if !result.missingRequiredScopes.isEmpty {
            throw GitHubAPIError.missingRequiredScopes(result.missingRequiredScopes)
        }
        return result.user
    }

    public func validateTokenWithScopes() async throws -> TokenValidationResult {
        let response = try await sendRaw(method: "GET", path: "/user")
        let user: GitHubUser
        do {
            user = try decoder.decode(GitHubUser.self, from: response.body)
        } catch {
            throw GitHubAPIError.decodingError("\(error)")
        }

        // 仅当响应包含 X-OAuth-Scopes 头时（经典 PAT / OAuth Token）解析并校验所需权限范围；
        // 细粒度 PAT 不会返回该响应头，返回 scopes = nil 以避免误阻断，同时识别令牌类型供预检提示。
        let rawScopes = response.headerValue(for: "X-OAuth-Scopes")
        let tokenKind = Self.classifyTokenKind(token: token, hasOAuthScopesHeader: rawScopes != nil)
        guard let rawScopes else {
            return TokenValidationResult(
                user: user,
                scopes: nil,
                missingRequiredScopes: [],
                tokenKind: tokenKind
            )
        }

        let parsedScopes = Self.parseOAuthScopes(rawScopes)
        let missing = Self.requiredOAuthScopes.filter { !parsedScopes.contains($0) }
        return TokenValidationResult(
            user: user,
            scopes: parsedScopes,
            missingRequiredScopes: missing,
            tokenKind: tokenKind
        )
    }

    /// 按令牌前缀与响应头特征区分 OAuth、经典 PAT 与细粒度 PAT。
    public static func classifyTokenKind(token: String, hasOAuthScopesHeader: Bool) -> GitHubTokenKind {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("github_pat_") {
            return .fineGrainedPAT
        }
        if trimmed.hasPrefix("gho_") || trimmed.hasPrefix("ghu_") {
            return .oauth
        }
        if trimmed.hasPrefix("ghp_") {
            return .classicPAT
        }
        return hasOAuthScopesHeader ? .classicPAT : .fineGrainedPAT
    }

    public func listRepositories(page: Int = 1, perPage: Int = 100) async throws -> [Repository] {
        try await listRepositoriesPage(page: page, perPage: perPage).repositories
    }

    public func listRepositoriesPage(page: Int = 1, perPage: Int = 40) async throws -> RepositoryPage {
        let response = try await sendRaw(
            method: "GET",
            path: "/user/repos",
            queryItems: [
                URLQueryItem(name: "sort", value: "updated"),
                URLQueryItem(name: "direction", value: "desc"),
                URLQueryItem(name: "affiliation", value: "owner,collaborator,organization_member"),
                URLQueryItem(name: "per_page", value: String(perPage)),
                URLQueryItem(name: "page", value: String(page))
            ]
        )
        let repositories: [Repository]
        do {
            repositories = try decoder.decode([Repository].self, from: response.body)
        } catch {
            throw GitHubAPIError.decodingError("\(error)")
        }
        let pagination = Self.parseLinkPagination(response.headerValue(for: "Link"))
        return RepositoryPage(
            repositories: repositories,
            page: page,
            perPage: perPage,
            nextPage: pagination.nextPage,
            lastPage: pagination.lastPage
        )
    }

    public func getRepository(owner: String, repo: String) async throws -> Repository {
        try await requestJSON(
            method: "GET",
            path: "/repos/\(owner)/\(repo)"
        )
    }

    public func listWorkflowFiles(owner: String, repo: String) async throws -> [GitHubContentItem] {
        do {
            let items: [GitHubContentItem] = try await requestJSON(
                method: "GET",
                path: "/repos/\(owner)/\(repo)/contents/.github/workflows"
            )
            return items.filter { item in
                item.type == "file" && (item.name.hasSuffix(".yml") || item.name.hasSuffix(".yaml"))
            }
        } catch GitHubAPIError.notFound {
            return []
        }
    }

    public func getFileContent(owner: String, repo: String, path: String, ref: String?) async throws -> GitHubContentItem {
        var queryItems: [URLQueryItem] = []
        if let ref {
            queryItems.append(URLQueryItem(name: "ref", value: ref))
        }
        return try await requestJSON(
            method: "GET",
            path: "/repos/\(owner)/\(repo)/contents/\(path)",
            queryItems: queryItems
        )
    }

    public func listOpenPullRequests(owner: String, repo: String) async throws -> [PullRequestSummary] {
        try await requestJSON(
            method: "GET",
            path: "/repos/\(owner)/\(repo)/pulls",
            queryItems: [
                URLQueryItem(name: "state", value: "open"),
                URLQueryItem(name: "per_page", value: "50")
            ]
        )
    }

    public func getActionsVariable(owner: String, repo: String, name: String) async throws -> ActionsVariable? {
        do {
            let variable: ActionsVariable = try await requestJSON(
                method: "GET",
                path: "/repos/\(owner)/\(repo)/actions/variables/\(name)"
            )
            return variable
        } catch GitHubAPIError.notFound {
            return nil
        }
    }

    public func upsertActionsVariable(owner: String, repo: String, name: String, value: String) async throws {
        let payload = ["name": name, "value": value]
        let body = try JSONSerialization.data(withJSONObject: payload)
        do {
            // 优先直接 PATCH 更新已存在变量，稳态下省去一次 GET 探测往返；仅 404 时回退至 POST 创建
            _ = try await sendRaw(
                method: "PATCH",
                path: "/repos/\(owner)/\(repo)/actions/variables/\(name)",
                body: body
            )
        } catch GitHubAPIError.notFound {
            _ = try await sendRaw(
                method: "POST",
                path: "/repos/\(owner)/\(repo)/actions/variables",
                body: body
            )
        }
    }

    public func getBranchSHA(owner: String, repo: String, branch: String) async throws -> String {
        struct GitRefResponse: Decodable {
            struct GitObject: Decodable { let sha: String }
            let object: GitObject
        }
        let response: GitRefResponse = try await requestJSON(
            method: "GET",
            path: "/repos/\(owner)/\(repo)/git/ref/heads/\(branch)"
        )
        return response.object.sha
    }

    public func createBranch(owner: String, repo: String, branchName: String, fromSHA: String) async throws {
        let payload = [
            "ref": "refs/heads/\(branchName)",
            "sha": fromSHA
        ]
        _ = try await sendRaw(
            method: "POST",
            path: "/repos/\(owner)/\(repo)/git/refs",
            body: try JSONSerialization.data(withJSONObject: payload)
        )
    }

    public func deleteBranch(owner: String, repo: String, branchName: String) async throws {
        _ = try await sendRaw(
            method: "DELETE",
            path: "/repos/\(owner)/\(repo)/git/refs/heads/\(branchName)"
        )
    }

    public func updateFile(
        owner: String,
        repo: String,
        path: String,
        content: String,
        sha: String,
        branch: String,
        message: String
    ) async throws {
        let encoded = Data(content.utf8).base64EncodedString()
        let payload: [String: Any] = [
            "message": message,
            "content": encoded,
            "sha": sha,
            "branch": branch
        ]
        _ = try await sendRaw(
            method: "PUT",
            path: "/repos/\(owner)/\(repo)/contents/\(path)",
            body: try JSONSerialization.data(withJSONObject: payload)
        )
    }

    public func createPullRequest(
        owner: String,
        repo: String,
        title: String,
        body: String,
        head: String,
        base: String
    ) async throws -> PullRequestSummary {
        let payload = [
            "title": title,
            "body": body,
            "head": head,
            "base": base
        ]
        return try await requestJSON(
            method: "POST",
            path: "/repos/\(owner)/\(repo)/pulls",
            body: try JSONSerialization.data(withJSONObject: payload)
        )
    }

    public func createRegistrationToken(owner: String, repo: String) async throws -> RunnerTokenResponse {
        try await requestJSON(
            method: "POST",
            path: "/repos/\(owner)/\(repo)/actions/runners/registration-token"
        )
    }

    public func createRemoveToken(owner: String, repo: String) async throws -> RunnerTokenResponse {
        try await requestJSON(
            method: "POST",
            path: "/repos/\(owner)/\(repo)/actions/runners/remove-token"
        )
    }

    public func listSelfHostedRunners(owner: String, repo: String) async throws -> [SelfHostedRunner] {
        let response: SelfHostedRunnersResponse = try await requestJSON(
            method: "GET",
            path: "/repos/\(owner)/\(repo)/actions/runners"
        )
        return response.runners
    }

    public func deleteSelfHostedRunner(owner: String, repo: String, runnerID: Int) async throws {
        _ = try await sendRaw(
            method: "DELETE",
            path: "/repos/\(owner)/\(repo)/actions/runners/\(runnerID)"
        )
    }

    public func listQueuedWorkflowJobs(
        owner: String,
        repo: String,
        ifNoneMatch: String? = nil
    ) async throws -> QueuedActionsJobsPollResult {
        var extraHeaders: [String: String] = [:]
        if let ifNoneMatch, !ifNoneMatch.isEmpty {
            extraHeaders["If-None-Match"] = ifNoneMatch
        }

        let runsResponse = try await sendRaw(
            method: "GET",
            path: "/repos/\(owner)/\(repo)/actions/runs",
            queryItems: [
                URLQueryItem(name: "status", value: "queued"),
                URLQueryItem(name: "per_page", value: "10")
            ],
            extraHeaders: extraHeaders,
            allowNotModified: true
        )

        let nextETag = runsResponse.headerValue(for: "ETag") ?? ifNoneMatch
        if runsResponse.statusCode == 304 {
            return QueuedActionsJobsPollResult(
                jobs: [],
                etag: nextETag,
                notModified: true,
                isSupported: true
            )
        }

        let decodedRuns: WorkflowRunsResponse
        do {
            decodedRuns = try decoder.decode(WorkflowRunsResponse.self, from: runsResponse.body)
        } catch {
            throw GitHubAPIError.decodingError("\(error)")
        }

        guard !decodedRuns.workflowRuns.isEmpty else {
            return QueuedActionsJobsPollResult(
                jobs: [],
                etag: nextETag,
                notModified: false,
                isSupported: true
            )
        }

        var queuedJobs: [QueuedActionsJob] = []
        for run in decodedRuns.workflowRuns.prefix(5) {
            let jobsResponse: WorkflowJobsResponse = try await requestJSON(
                method: "GET",
                path: "/repos/\(owner)/\(repo)/actions/runs/\(run.id)/jobs",
                queryItems: [
                    URLQueryItem(name: "filter", value: "latest"),
                    URLQueryItem(name: "per_page", value: "30")
                ]
            )
            for job in jobsResponse.jobs where job.status.lowercased() == "queued" {
                queuedJobs.append(
                    QueuedActionsJob(
                        id: job.id,
                        runID: job.runID,
                        name: job.name,
                        labels: job.labels,
                        htmlURL: job.htmlURL ?? run.htmlURL
                    )
                )
            }
        }

        return QueuedActionsJobsPollResult(
            jobs: queuedJobs,
            etag: nextETag,
            notModified: false,
            isSupported: true
        )
    }

    public func latestActionsRunnerRelease() async throws -> GitHubRelease {
        try await requestJSON(
            method: "GET",
            path: "/repos/actions/runner/releases/latest"
        )
    }

    // MARK: - Helpers

    private func buildURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw GitHubAPIError.invalidURL(path)
        }
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        components.path = normalizedPath
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw GitHubAPIError.invalidURL(path)
        }
        return url
    }

    private func sendRaw(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: Data? = nil,
        extraHeaders: [String: String] = [:],
        allowNotModified: Bool = false
    ) async throws -> HTTPResponse {
        let url = try buildURL(path: path, queryItems: queryItems)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("GithubRunnerMacApp/1.0", forHTTPHeaderField: "User-Agent")
        for (key, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let response = try await httpClient.send(request)
        if allowNotModified && response.statusCode == 304 {
            return response
        }

        switch response.statusCode {
        case 200..<300:
            return response
        case 401:
            throw GitHubAPIError.unauthorized
        case 404:
            throw GitHubAPIError.notFound(path)
        case 429:
            let message = extractGitHubErrorMessage(from: response.body)
                ?? String(data: response.body, encoding: .utf8)
                ?? "HTTP 429"
            let rateInfo = Self.parseRateLimitHeaders(from: response)
            throw GitHubAPIError.rateLimited(
                statusCode: 429,
                message: message,
                retryAfterSeconds: rateInfo.retryAfterSeconds,
                resetAt: rateInfo.resetAt
            )
        case 403:
            let message = extractGitHubErrorMessage(from: response.body)
                ?? String(data: response.body, encoding: .utf8)
                ?? "HTTP 403"
            let rateInfo = Self.parseRateLimitHeaders(from: response)
            if Self.isRateLimitResponse(message: message, rateInfo: rateInfo) {
                throw GitHubAPIError.rateLimited(
                    statusCode: 403,
                    message: message,
                    retryAfterSeconds: rateInfo.retryAfterSeconds,
                    resetAt: rateInfo.resetAt
                )
            }
            throw GitHubAPIError.httpError(statusCode: 403, message: message)
        default:
            let message = extractGitHubErrorMessage(from: response.body)
                ?? String(data: response.body, encoding: .utf8)
                ?? "HTTP \(response.statusCode)"
            throw GitHubAPIError.httpError(statusCode: response.statusCode, message: message)
        }
    }

    static func parseRateLimitHeaders(
        from response: HTTPResponse,
        now: Date = Date()
    ) -> (retryAfterSeconds: TimeInterval?, remaining: Int?, resetAt: Date?) {
        let retryAfterSeconds: TimeInterval? = {
            guard let raw = response.headerValue(for: "Retry-After")?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else {
                return nil
            }
            if let seconds = TimeInterval(raw), seconds >= 0 {
                return seconds
            }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            if let date = formatter.date(from: raw) {
                return max(0, date.timeIntervalSince(now))
            }
            return nil
        }()

        let remaining: Int? = response.headerValue(for: "X-RateLimit-Remaining")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap(Int.init)

        let resetAt: Date? = response.headerValue(for: "X-RateLimit-Reset")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap(TimeInterval.init)
            .map { Date(timeIntervalSince1970: $0) }

        return (retryAfterSeconds, remaining, resetAt)
    }

    private static func isRateLimitResponse(
        message: String,
        rateInfo: (retryAfterSeconds: TimeInterval?, remaining: Int?, resetAt: Date?)
    ) -> Bool {
        if rateInfo.retryAfterSeconds != nil || rateInfo.remaining == 0 {
            return true
        }
        let lower = message.lowercased()
        return lower.contains("rate limit")
            || lower.contains("secondary rate")
            || lower.contains("abuse detection")
    }

    private func requestJSON<T: Decodable>(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: Data? = nil
    ) async throws -> T {
        let response = try await sendRaw(method: method, path: path, queryItems: queryItems, body: body)
        do {
            return try decoder.decode(T.self, from: response.body)
        } catch {
            throw GitHubAPIError.decodingError("\(error)")
        }
    }

    private func extractGitHubErrorMessage(from data: Data) -> String? {
        struct ErrorPayload: Decodable { let message: String? }
        return try? JSONDecoder().decode(ErrorPayload.self, from: data).message
    }

    static func parseOAuthScopes(_ headerValue: String) -> Set<String> {
        let parts = headerValue
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        return Set(parts)
    }

    static func parseLinkPagination(_ linkHeader: String?) -> (nextPage: Int?, lastPage: Int?) {
        guard let linkHeader, !linkHeader.isEmpty else {
            return (nil, nil)
        }
        var nextPage: Int?
        var lastPage: Int?

        for segment in linkHeader.split(separator: ",") {
            let parts = segment.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let urlPart = parts.first,
                  urlPart.hasPrefix("<"),
                  urlPart.hasSuffix(">") else {
                continue
            }
            let urlString = String(urlPart.dropFirst().dropLast())
            guard let components = URLComponents(string: urlString),
                  let pageValue = components.queryItems?.first(where: { $0.name == "page" })?.value,
                  let pageNumber = Int(pageValue) else {
                continue
            }
            for param in parts.dropFirst() {
                if param == #"rel="next""# || param == "rel=next" {
                    nextPage = pageNumber
                } else if param == #"rel="last""# || param == "rel=last" {
                    lastPage = pageNumber
                }
            }
        }
        return (nextPage, lastPage)
    }
}
