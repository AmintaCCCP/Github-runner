import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum GitHubAPIError: Error, LocalizedError, Equatable, Sendable {
    case invalidURL(String)
    case unauthorized
    case missingRequiredScopes([String])
    case notFound(String)
    case httpError(statusCode: Int, message: String)
    case decodingError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let path):
            return "Invalid GitHub API URL: \(path)"
        case .unauthorized:
            return "GitHub authentication failed. Verify your PAT has `repo` and `workflow` scopes."
        case .missingRequiredScopes(let scopes):
            let missingList = scopes.joined(separator: ", ")
            return "GitHub 令牌缺少必需权限（\(missingList)）。请重新生成包含 `repo` 与 `workflow` 权限的 Personal Access Token。"
        case .notFound(let resource):
            return "GitHub resource not found: \(resource)"
        case .httpError(let statusCode, let message):
            return "GitHub API error (\(statusCode)): \(message)"
        case .decodingError(let details):
            return "Failed to decode GitHub API response: \(details)"
        }
    }
}

public protocol GitHubAPIClient: Sendable {
    func validateToken() async throws -> GitHubUser
    func validateTokenWithScopes() async throws -> TokenValidationResult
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
    func latestActionsRunnerRelease() async throws -> GitHubRelease
}

public extension GitHubAPIClient {
    func validateTokenWithScopes() async throws -> TokenValidationResult {
        let user = try await validateToken()
        return TokenValidationResult(user: user, scopes: nil, missingRequiredScopes: [])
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
        // 细粒度 PAT 不会返回该响应头，返回 scopes = nil 以避免误阻断。
        guard let rawScopes = response.headerValue(for: "X-OAuth-Scopes") else {
            return TokenValidationResult(user: user, scopes: nil, missingRequiredScopes: [])
        }

        let parsedScopes = Self.parseOAuthScopes(rawScopes)
        let missing = Self.requiredOAuthScopes.filter { !parsedScopes.contains($0) }
        return TokenValidationResult(
            user: user,
            scopes: parsedScopes,
            missingRequiredScopes: missing
        )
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
        let existing = try await getActionsVariable(owner: owner, repo: repo, name: name)
        if existing != nil {
            _ = try await sendRaw(
                method: "PATCH",
                path: "/repos/\(owner)/\(repo)/actions/variables/\(name)",
                body: try JSONSerialization.data(withJSONObject: payload)
            )
        } else {
            _ = try await sendRaw(
                method: "POST",
                path: "/repos/\(owner)/\(repo)/actions/variables",
                body: try JSONSerialization.data(withJSONObject: payload)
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
        body: Data? = nil
    ) async throws -> HTTPResponse {
        let url = try buildURL(path: path, queryItems: queryItems)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("GithubRunnerMacApp/1.0", forHTTPHeaderField: "User-Agent")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let response = try await httpClient.send(request)
        switch response.statusCode {
        case 200..<300:
            return response
        case 401:
            throw GitHubAPIError.unauthorized
        case 404:
            throw GitHubAPIError.notFound(path)
        default:
            let message = extractGitHubErrorMessage(from: response.body)
                ?? String(data: response.body, encoding: .utf8)
                ?? "HTTP \(response.statusCode)"
            throw GitHubAPIError.httpError(statusCode: response.statusCode, message: message)
        }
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
