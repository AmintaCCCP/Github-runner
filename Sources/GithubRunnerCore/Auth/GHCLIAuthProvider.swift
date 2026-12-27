import Foundation

public enum GHCLIAuthError: Error, LocalizedError, Equatable, Sendable {
    case cliNotFound
    case notAuthenticated(String)
    case emptyToken

    public var errorDescription: String? {
        switch self {
        case .cliNotFound:
            return "GitHub CLI (`gh`) was not found. Install it with `brew install gh` or paste a Personal Access Token."
        case .notAuthenticated(let details):
            return "GitHub CLI is not authenticated. Run `gh auth login` first. (\(details))"
        case .emptyToken:
            return "GitHub CLI returned an empty token."
        }
    }
}

public struct GHCLIAuthProvider: Sendable {
    private let processRunner: any ProcessRunner
    private let candidatePaths: [String]

    public init(
        processRunner: any ProcessRunner = FoundationProcessRunner(),
        candidatePaths: [String] = [
            "/opt/homebrew/bin/gh",
            "/usr/local/bin/gh",
            "/usr/bin/gh"
        ]
    ) {
        self.processRunner = processRunner
        self.candidatePaths = candidatePaths
    }

    public func detectToken() async throws -> String {
        let ghPath = resolveGHExecutable()
        let result: ProcessExecutionResult
        if let ghPath {
            result = try await processRunner.run(
                executablePath: ghPath,
                arguments: ["auth", "token"]
            )
        } else {
            do {
                result = try await processRunner.run(
                    executablePath: "/usr/bin/env",
                    arguments: ["gh", "auth", "token"]
                )
            } catch {
                throw GHCLIAuthError.cliNotFound
            }
        }

        guard result.isSuccess else {
            let trimmedErr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if result.exitCode == 127 || trimmedErr.localizedCaseInsensitiveContains("No such file") {
                throw GHCLIAuthError.cliNotFound
            }
            throw GHCLIAuthError.notAuthenticated(trimmedErr.isEmpty ? "exit \(result.exitCode)" : trimmedErr)
        }

        let token = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw GHCLIAuthError.emptyToken
        }
        return token
    }

    private func resolveGHExecutable() -> String? {
        let fm = FileManager.default
        for path in candidatePaths where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }
}
