import XCTest
@testable import GithubRunnerCore

final class AuthAndTokenStoreTests: XCTestCase {
    func testInMemoryTokenStoreLifecycle() throws {
        let store = InMemoryTokenStore()
        XCTAssertNil(try store.loadToken())

        let initialToken = TestFixtures.fakeToken(prefix: "ghp", suffix: "initial_token")
        let updatedToken = TestFixtures.fakeToken(prefix: "ghp", suffix: "updated_token")

        try store.saveToken(initialToken)
        XCTAssertEqual(try store.loadToken(), initialToken)

        try store.saveToken(updatedToken)
        XCTAssertEqual(try store.loadToken(), updatedToken)

        try store.deleteToken()
        XCTAssertNil(try store.loadToken())
    }

    func testGHCLIAuthProviderDetectsToken() async throws {
        let cliToken = TestFixtures.fakeToken(prefix: "gho", suffix: "example_cli_token")
        let runner = ClosureProcessRunner(fixedRunResult: ProcessExecutionResult(
            exitCode: 0,
            stdout: "\(cliToken)\n",
            stderr: ""
        ))
        let provider = GHCLIAuthProvider(processRunner: runner, candidatePaths: [])
        let token = try await provider.detectToken()
        XCTAssertEqual(token, cliToken)
    }

    func testGHCLIAuthProviderHandlesUnauthenticatedError() async {
        let runner = ClosureProcessRunner(fixedRunResult: ProcessExecutionResult(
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
        let runner = ClosureProcessRunner(fixedRunResult: ProcessExecutionResult(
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
