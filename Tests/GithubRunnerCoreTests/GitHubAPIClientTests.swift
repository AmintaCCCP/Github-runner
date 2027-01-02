import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import GithubRunnerCore

final class GitHubAPIClientTests: XCTestCase {
    func testValidateTokenSendsBearerHeaderAndDecodesUser() async throws {
        let mockHTTP = MockHTTPClient { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/user")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer ghp_secret")
            let json = #"{"id": 42, "login": "octocat", "name": "The Octocat"}"#
            return HTTPResponse(statusCode: 200, body: Data(json.utf8))
        }

        let client = DefaultGitHubAPIClient(token: "ghp_secret", httpClient: mockHTTP)
        let user = try await client.validateToken()
        XCTAssertEqual(user.id, 42)
        XCTAssertEqual(user.login, "octocat")
        XCTAssertEqual(user.name, "The Octocat")
    }

    func testUnauthorizedReturnsTypedError() async {
        let mockHTTP = MockHTTPClient { _ in
            HTTPResponse(statusCode: 401, body: Data(#"{"message":"Bad credentials"}"#.utf8))
        }
        let client = DefaultGitHubAPIClient(token: "bad", httpClient: mockHTTP)
        do {
            _ = try await client.validateToken()
            XCTFail("Expected unauthorized")
        } catch let error as GitHubAPIError {
            XCTAssertEqual(error, .unauthorized)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testListWorkflowFilesFiltersYAMLAndHandlesMissingDirectory() async throws {
        let mockHTTP = MockHTTPClient { request in
            if request.url?.path == "/repos/acme/app/contents/.github/workflows" {
                let json = """
                [
                  {"name": "ci.yml", "path": ".github/workflows/ci.yml", "sha": "111", "type": "file"},
                  {"name": "release.yaml", "path": ".github/workflows/release.yaml", "sha": "222", "type": "file"},
                  {"name": "README.md", "path": ".github/workflows/README.md", "sha": "333", "type": "file"}
                ]
                """
                return HTTPResponse(statusCode: 200, body: Data(json.utf8))
            }
            return HTTPResponse(statusCode: 404, body: Data(#"{"message":"Not Found"}"#.utf8))
        }

        let client = DefaultGitHubAPIClient(token: "tok", httpClient: mockHTTP)
        let files = try await client.listWorkflowFiles(owner: "acme", repo: "app")
        XCTAssertEqual(files.map(\.name), ["ci.yml", "release.yaml"])

        let empty = try await client.listWorkflowFiles(owner: "acme", repo: "no-workflows")
        XCTAssertTrue(empty.isEmpty)
    }

    func testUpsertActionsVariableCreatesWhenMissingAndPatchesWhenExisting() async throws {
        var recordedMethods: [String] = []
        var variableExists = false

        let mockHTTP = MockHTTPClient { request in
            let method = request.httpMethod ?? ""
            recordedMethods.append("\(method) \(request.url?.path ?? "")")

            if method == "PATCH" && request.url?.path == "/repos/acme/app/actions/variables/LOCAL_RUNNER_ENABLED" {
                if variableExists {
                    return HTTPResponse(statusCode: 204, body: Data())
                }
                return HTTPResponse(statusCode: 404, body: Data(#"{"message":"Not Found"}"#.utf8))
            }
            if method == "POST" && request.url?.path == "/repos/acme/app/actions/variables" {
                variableExists = true
                return HTTPResponse(statusCode: 201, body: Data())
            }
            return HTTPResponse(statusCode: 500, body: Data())
        }

        let client = DefaultGitHubAPIClient(token: "tok", httpClient: mockHTTP)
        // 首次变量不存在：PATCH 404 后自动回退 POST 创建
        try await client.upsertActionsVariable(owner: "acme", repo: "app", name: "LOCAL_RUNNER_ENABLED", value: "true")
        // 二次变量已存在：直接 PATCH 204，仅 1 次请求
        try await client.upsertActionsVariable(owner: "acme", repo: "app", name: "LOCAL_RUNNER_ENABLED", value: "false")

        XCTAssertEqual(recordedMethods, [
            "PATCH /repos/acme/app/actions/variables/LOCAL_RUNNER_ENABLED",
            "POST /repos/acme/app/actions/variables",
            "PATCH /repos/acme/app/actions/variables/LOCAL_RUNNER_ENABLED"
        ])
    }

    func testUpsertActionsVariableDoesNotFallbackToPostOnNon404Errors() async {
        let errorCases: [(statusCode: Int, headers: [String: String], body: String)] = [
            (401, [:], #"{"message":"Bad credentials"}"#),
            (403, ["X-RateLimit-Remaining": "4999"], #"{"message":"Forbidden"}"#),
            (429, ["Retry-After": "30"], #"{"message":"Too Many Requests"}"#),
            (500, [:], #"{"message":"Internal Server Error"}"#)
        ]

        for testCase in errorCases {
            var methods: [String] = []
            let mockHTTP = MockHTTPClient { request in
                methods.append(request.httpMethod ?? "")
                return HTTPResponse(
                    statusCode: testCase.statusCode,
                    headers: testCase.headers,
                    body: Data(testCase.body.utf8)
                )
            }
            let client = DefaultGitHubAPIClient(token: "tok", httpClient: mockHTTP)
            do {
                try await client.upsertActionsVariable(
                    owner: "acme",
                    repo: "app",
                    name: "LOCAL_RUNNER_ENABLED",
                    value: "true"
                )
                XCTFail("期望状态码 \(testCase.statusCode) 抛出错误")
            } catch let apiError as GitHubAPIError {
                switch testCase.statusCode {
                case 401:
                    XCTAssertEqual(apiError, .unauthorized)
                case 403, 500:
                    if case .httpError(let code, _) = apiError {
                        XCTAssertEqual(code, testCase.statusCode)
                    } else {
                        XCTFail("期望 httpError(\(testCase.statusCode))，实际为 \(apiError)")
                    }
                case 429:
                    if case .rateLimited(let code, _, _, _) = apiError {
                        XCTAssertEqual(code, 429)
                    } else {
                        XCTFail("期望 rateLimited(429)，实际为 \(apiError)")
                    }
                default:
                    break
                }
            } catch {
                XCTFail("意外错误类型: \(error)")
            }
            XCTAssertEqual(methods, ["PATCH"], "非 404 错误（状态码 \(testCase.statusCode)）绝不能回退调用 POST")
        }
    }

    func testUpsertActionsVariableConcurrentBatchUsesSinglePatchPerExistingRepo() async throws {
        final class RequestCounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _methods: [String] = []

            func record(_ method: String) {
                lock.lock()
                _methods.append(method)
                lock.unlock()
            }

            var methods: [String] {
                lock.lock()
                defer { lock.unlock() }
                return _methods
            }
        }

        let counter = RequestCounterBox()
        let mockHTTP = MockHTTPClient { request in
            counter.record(request.httpMethod ?? "")
            return HTTPResponse(statusCode: 204, body: Data())
        }
        let client = DefaultGitHubAPIClient(token: "tok", httpClient: mockHTTP)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 1...10 {
                group.addTask {
                    try await client.upsertActionsVariable(
                        owner: "acme",
                        repo: "repo-\(idx)",
                        name: "LOCAL_RUNNER_ENABLED",
                        value: "true"
                    )
                }
            }
            try await group.waitForAll()
        }

        XCTAssertEqual(counter.methods.count, 10, "10 个已存在变量的仓库并发切换应仅发出 10 次 PATCH 请求")
        XCTAssertTrue(counter.methods.allSatisfy { $0 == "PATCH" })
    }

    func testRegistrationAndRemoveTokenEndpoints() async throws {
        let mockHTTP = MockHTTPClient { request in
            if request.url?.path.hasSuffix("/registration-token") == true {
                return HTTPResponse(statusCode: 201, body: Data(#"{"token":"REG_123"}"#.utf8))
            }
            if request.url?.path.hasSuffix("/remove-token") == true {
                return HTTPResponse(statusCode: 201, body: Data(#"{"token":"REM_456"}"#.utf8))
            }
            return HTTPResponse(statusCode: 404, body: Data())
        }

        let client = DefaultGitHubAPIClient(token: "tok", httpClient: mockHTTP)
        let reg = try await client.createRegistrationToken(owner: "acme", repo: "app")
        let rem = try await client.createRemoveToken(owner: "acme", repo: "app")
        XCTAssertEqual(reg.token, "REG_123")
        XCTAssertEqual(rem.token, "REM_456")
    }

    func testValidateTokenChecksOAuthScopesCaseInsensitively() async throws {
        let userJSON = Data(#"{"id": 7, "login": "octocat"}"#.utf8)

        // 1. 完整权限（含大小写混合响应头）通过校验
        let fullScopeHTTP = MockHTTPClient { _ in
            HTTPResponse(statusCode: 200, headers: ["x-oauth-scopes": "repo, workflow, read:org"], body: userJSON)
        }
        let fullClient = DefaultGitHubAPIClient(token: "tok", httpClient: fullScopeHTTP)
        let user = try await fullClient.validateToken()
        XCTAssertEqual(user.login, "octocat")

        let detail = try await fullClient.validateTokenWithScopes()
        XCTAssertEqual(detail.scopes, Set(["repo", "workflow", "read:org"]))
        XCTAssertTrue(detail.hasRequiredScopes)

        // 2. 缺少 workflow 权限时抛出 missingRequiredScopes
        let missingWorkflowHTTP = MockHTTPClient { _ in
            HTTPResponse(statusCode: 200, headers: ["X-OAuth-Scopes": "repo"], body: userJSON)
        }
        let missingWorkflowClient = DefaultGitHubAPIClient(token: "tok", httpClient: missingWorkflowHTTP)
        do {
            _ = try await missingWorkflowClient.validateToken()
            XCTFail("Expected missingRequiredScopes")
        } catch let error as GitHubAPIError {
            XCTAssertEqual(error, .missingRequiredScopes(["workflow"]))
        }

        // 3. 空 X-OAuth-Scopes 头时提示同时缺少 repo 与 workflow
        let emptyScopeHTTP = MockHTTPClient { _ in
            HTTPResponse(statusCode: 200, headers: ["X-OAuth-Scopes": ""], body: userJSON)
        }
        let emptyScopeClient = DefaultGitHubAPIClient(token: "tok", httpClient: emptyScopeHTTP)
        do {
            _ = try await emptyScopeClient.validateToken()
            XCTFail("Expected missingRequiredScopes")
        } catch let error as GitHubAPIError {
            XCTAssertEqual(error, .missingRequiredScopes(["repo", "workflow"]))
        }

        // 4. Fine-grained PAT 无 X-OAuth-Scopes 响应头时放行
        let fineGrainedHTTP = MockHTTPClient { _ in
            HTTPResponse(statusCode: 200, headers: [:], body: userJSON)
        }
        let fineGrainedClient = DefaultGitHubAPIClient(token: "github_pat_xxx", httpClient: fineGrainedHTTP)
        let fineGrainedDetail = try await fineGrainedClient.validateTokenWithScopes()
        XCTAssertNil(fineGrainedDetail.scopes)
        XCTAssertTrue(fineGrainedDetail.hasRequiredScopes)
    }

    func testListRepositoriesPageParsesLinkPaginationAndGetRepositoryDecodesMetadata() async throws {
        let repoJSON = """
        {
          "id": 101,
          "name": "demo",
          "full_name": "acme/demo",
          "owner": {"login": "acme"},
          "private": false,
          "default_branch": "main",
          "html_url": "https://github.com/acme/demo",
          "description": "Demo repository"
        }
        """

        let mockHTTP = MockHTTPClient { request in
            if request.url?.path == "/user/repos" {
                let query = request.url?.query ?? ""
                XCTAssertTrue(query.contains("per_page=40"))
                XCTAssertTrue(query.contains("page=1"))
                let linkHeader = """
                <https://api.github.com/user/repos?sort=updated&per_page=40&page=2>; rel="next", <https://api.github.com/user/repos?sort=updated&per_page=40&page=5>; rel="last"
                """
                return HTTPResponse(
                    statusCode: 200,
                    headers: ["Link": linkHeader],
                    body: Data("[\(repoJSON)]".utf8)
                )
            }
            if request.url?.path == "/repos/acme/demo" {
                return HTTPResponse(statusCode: 200, body: Data(repoJSON.utf8))
            }
            return HTTPResponse(statusCode: 404, body: Data())
        }

        let client = DefaultGitHubAPIClient(token: "tok", httpClient: mockHTTP)
        let page = try await client.listRepositoriesPage(page: 1, perPage: 40)
        XCTAssertEqual(page.repositories.count, 1)
        XCTAssertEqual(page.repositories[0].fullName, "acme/demo")
        XCTAssertEqual(page.nextPage, 2)
        XCTAssertEqual(page.lastPage, 5)
        XCTAssertTrue(page.hasNextPage)

        let single = try await client.getRepository(owner: "acme", repo: "demo")
        XCTAssertEqual(single.id, 101)
        XCTAssertEqual(single.description, "Demo repository")
    }

    func testRateLimitHeadersMapToRateLimitedErrorAndDistinguishPlain403() async {
        // 1. HTTP 429 + 数值 Retry-After
        let retryAfterHTTP = MockHTTPClient { _ in
            HTTPResponse(
                statusCode: 429,
                headers: ["Retry-After": "45"],
                body: Data(#"{"message":"Too Many Requests"}"#.utf8)
            )
        }
        let client429 = DefaultGitHubAPIClient(token: "tok", httpClient: retryAfterHTTP)
        do {
            _ = try await client429.listWorkflowFiles(owner: "acme", repo: "demo")
            XCTFail("Expected rateLimited error")
        } catch let GitHubAPIError.rateLimited(statusCode, _, retryAfterSeconds, _) {
            XCTAssertEqual(statusCode, 429)
            XCTAssertEqual(retryAfterSeconds, 45)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 2. HTTP 403 + X-RateLimit-Remaining: 0 + X-RateLimit-Reset
        let resetEpoch = Int(Date().timeIntervalSince1970) + 120
        let rateLimit403HTTP = MockHTTPClient { _ in
            HTTPResponse(
                statusCode: 403,
                headers: [
                    "X-RateLimit-Remaining": "0",
                    "X-RateLimit-Reset": "\(resetEpoch)"
                ],
                body: Data(#"{"message":"API rate limit exceeded"}"#.utf8)
            )
        }
        let client403Limit = DefaultGitHubAPIClient(token: "tok", httpClient: rateLimit403HTTP)
        do {
            _ = try await client403Limit.listWorkflowFiles(owner: "acme", repo: "demo")
            XCTFail("Expected rateLimited error for 403 with X-RateLimit-Remaining: 0")
        } catch let GitHubAPIError.rateLimited(statusCode, _, _, resetAt) {
            XCTAssertEqual(statusCode, 403)
            XCTAssertNotNil(resetAt)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 3. 普通 403 权限不足（非限流）应映射为 httpError 而非 rateLimited
        let plain403HTTP = MockHTTPClient { _ in
            HTTPResponse(
                statusCode: 403,
                headers: ["X-RateLimit-Remaining": "4999"],
                body: Data(#"{"message":"Resource not accessible by integration"}"#.utf8)
            )
        }
        let clientPlain403 = DefaultGitHubAPIClient(token: "tok", httpClient: plain403HTTP)
        do {
            _ = try await clientPlain403.listWorkflowFiles(owner: "acme", repo: "demo")
            XCTFail("Expected httpError(403)")
        } catch let GitHubAPIError.httpError(statusCode, _) {
            XCTAssertEqual(statusCode, 403)
        } catch {
            XCTFail("Expected plain httpError(403), got: \(error)")
        }
    }

    func testDeleteBranchAndListQueuedWorkflowJobsWithETagAnd304() async throws {
        var deletedPath: String?
        var capturedIfNoneMatch: String?

        let mockHTTP = MockHTTPClient { request in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""

            if method == "DELETE" && path == "/repos/acme/demo/git/refs/heads/github-runner/takeover-ci" {
                deletedPath = path
                return HTTPResponse(statusCode: 204, body: Data())
            }
            if method == "GET" && path == "/repos/acme/demo/actions/runs" {
                capturedIfNoneMatch = request.value(forHTTPHeaderField: "If-None-Match")
                if capturedIfNoneMatch == "\"etag-v1\"" {
                    return HTTPResponse(statusCode: 304, headers: ["ETag": "\"etag-v1\""], body: Data())
                }
                let runsJSON = #"{"total_count":1,"workflow_runs":[{"id":9001,"name":"CI","status":"queued"}]}"#
                return HTTPResponse(statusCode: 200, headers: ["ETag": "\"etag-v1\""], body: Data(runsJSON.utf8))
            }
            if method == "GET" && path == "/repos/acme/demo/actions/runs/9001/jobs" {
                let jobsJSON = #"{"total_count":1,"jobs":[{"id":555,"run_id":9001,"name":"macos-build","status":"queued","labels":["self-hosted","macOS","local-mac-runner"]}]}"#
                return HTTPResponse(statusCode: 200, body: Data(jobsJSON.utf8))
            }
            return HTTPResponse(statusCode: 404, body: Data())
        }

        let client = DefaultGitHubAPIClient(token: "tok", httpClient: mockHTTP)
        try await client.deleteBranch(owner: "acme", repo: "demo", branchName: "github-runner/takeover-ci")
        XCTAssertEqual(deletedPath, "/repos/acme/demo/git/refs/heads/github-runner/takeover-ci")

        let firstPoll = try await client.listQueuedWorkflowJobs(owner: "acme", repo: "demo", ifNoneMatch: nil)
        XCTAssertFalse(firstPoll.notModified)
        XCTAssertEqual(firstPoll.etag, "\"etag-v1\"")
        XCTAssertEqual(firstPoll.jobs.count, 1)
        XCTAssertEqual(firstPoll.jobs.first?.id, 555)
        XCTAssertEqual(firstPoll.jobs.first?.labels, ["self-hosted", "macOS", "local-mac-runner"])

        let secondPoll = try await client.listQueuedWorkflowJobs(owner: "acme", repo: "demo", ifNoneMatch: "\"etag-v1\"")
        XCTAssertTrue(secondPoll.notModified)
        XCTAssertEqual(capturedIfNoneMatch, "\"etag-v1\"")
        XCTAssertTrue(secondPoll.jobs.isEmpty)
    }
}

final class MockHTTPClient: HTTPClient, @unchecked Sendable {
    private let handler: (URLRequest) throws -> HTTPResponse
    private let downloadData: Data

    init(downloadData: Data = Data(), handler: @escaping (URLRequest) throws -> HTTPResponse) {
        self.downloadData = downloadData
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        try handler(request)
    }

    func download(from url: URL, headers: [String: String]) async throws -> Data {
        downloadData
    }
}
