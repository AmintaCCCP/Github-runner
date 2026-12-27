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

            if method == "GET" && request.url?.path == "/repos/acme/app/actions/variables/LOCAL_RUNNER_ENABLED" {
                if variableExists {
                    return HTTPResponse(
                        statusCode: 200,
                        body: Data(#"{"name":"LOCAL_RUNNER_ENABLED","value":"false"}"#.utf8)
                    )
                }
                return HTTPResponse(statusCode: 404, body: Data())
            }
            if method == "POST" && request.url?.path == "/repos/acme/app/actions/variables" {
                variableExists = true
                return HTTPResponse(statusCode: 201, body: Data())
            }
            if method == "PATCH" && request.url?.path == "/repos/acme/app/actions/variables/LOCAL_RUNNER_ENABLED" {
                return HTTPResponse(statusCode: 204, body: Data())
            }
            return HTTPResponse(statusCode: 500, body: Data())
        }

        let client = DefaultGitHubAPIClient(token: "tok", httpClient: mockHTTP)
        try await client.upsertActionsVariable(owner: "acme", repo: "app", name: "LOCAL_RUNNER_ENABLED", value: "true")
        try await client.upsertActionsVariable(owner: "acme", repo: "app", name: "LOCAL_RUNNER_ENABLED", value: "false")

        XCTAssertEqual(recordedMethods, [
            "GET /repos/acme/app/actions/variables/LOCAL_RUNNER_ENABLED",
            "POST /repos/acme/app/actions/variables",
            "GET /repos/acme/app/actions/variables/LOCAL_RUNNER_ENABLED",
            "PATCH /repos/acme/app/actions/variables/LOCAL_RUNNER_ENABLED"
        ])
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
