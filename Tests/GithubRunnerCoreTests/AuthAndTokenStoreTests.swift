import XCTest
@testable import GithubRunnerCore

final class AuthAndTokenStoreTests: XCTestCase {
    func testInMemoryTokenStoreLifecycle() throws {
        let store = InMemoryTokenStore()
        XCTAssertNil(try store.loadToken())

        try store.saveToken("ghp_initial_token")
        XCTAssertEqual(try store.loadToken(), "ghp_initial_token")

        try store.saveToken("ghp_updated_token")
        XCTAssertEqual(try store.loadToken(), "ghp_updated_token")

        try store.deleteToken()
        XCTAssertNil(try store.loadToken())
    }

    func testGHCLIAuthProviderDetectsToken() async throws {
        let runner = StubProcessRunner(runResult: ProcessExecutionResult(
            exitCode: 0,
            stdout: "gho_example_cli_token\n",
            stderr: ""
        ))
        let provider = GHCLIAuthProvider(processRunner: runner, candidatePaths: [])
        let token = try await provider.detectToken()
        XCTAssertEqual(token, "gho_example_cli_token")
    }

    func testGHCLIAuthProviderHandlesUnauthenticatedError() async {
        let runner = StubProcessRunner(runResult: ProcessExecutionResult(
            exitCode: 1,
            stdout: "",
            stderr: "You are not logged into any GitHub hosts."
        ))
        let provider = GHCLIAuthProvider(processRunner: runner, candidatePaths: [])
        do {
            _ = try await provider.detectToken()
            XCTFail("Expected GHCLIAuthError.notAuthenticated")
        } catch let error as GHCLIAuthError {
            if case .notAuthenticated(let msg) = error {
                XCTAssertTrue(msg.contains("not logged into"))
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func testGHCLIAuthProviderHandlesEmptyToken() async {
        let runner = StubProcessRunner(runResult: ProcessExecutionResult(
            exitCode: 0,
            stdout: "   \n",
            stderr: ""
        ))
        let provider = GHCLIAuthProvider(processRunner: runner, candidatePaths: [])
        do {
            _ = try await provider.detectToken()
            XCTFail("Expected GHCLIAuthError.emptyToken")
        } catch let error as GHCLIAuthError {
            XCTAssertEqual(error, .emptyToken)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }
}

private final class StubProcessRunner: ProcessRunner, @unchecked Sendable {
    let runResult: ProcessExecutionResult

    init(runResult: ProcessExecutionResult) {
        self.runResult = runResult
    }

    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?
    ) async throws -> ProcessExecutionResult {
        runResult
    }

    func spawn(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?,
        onOutput: @escaping @Sendable (String) -> Void
    ) throws -> any RunningProcessHandle {
        fatalError("Unused in AuthAndTokenStoreTests")
    }
}
