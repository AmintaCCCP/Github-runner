import Foundation
@testable import GithubRunnerCore

/// 闭包可配置的轻量 `ProcessRunner` 存根，供认证、二进制管理等测试复用。
final class ClosureProcessRunner: ProcessRunner, @unchecked Sendable {
    typealias RunHandler = @Sendable (
        String,
        [String],
        URL?,
        [String: String]?
    ) async throws -> ProcessExecutionResult

    typealias SpawnHandler = @Sendable (
        String,
        [String],
        URL?,
        [String: String]?,
        @escaping @Sendable (String) -> Void
    ) throws -> any RunningProcessHandle

    private let runHandler: RunHandler
    private let spawnHandler: SpawnHandler

    init(
        runHandler: @escaping RunHandler = { _, _, _, _ in
            ProcessExecutionResult(exitCode: 0, stdout: "", stderr: "")
        },
        spawnHandler: @escaping SpawnHandler = { _, _, _, _, _ in
            fatalError("ClosureProcessRunner.spawn 未配置处理器")
        }
    ) {
        self.runHandler = runHandler
        self.spawnHandler = spawnHandler
    }

    convenience init(fixedRunResult: ProcessExecutionResult) {
        self.init(runHandler: { _, _, _, _ in fixedRunResult })
    }

    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?
    ) async throws -> ProcessExecutionResult {
        try await runHandler(executablePath, arguments, workingDirectory, environment)
    }

    func spawn(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?,
        onOutput: @escaping @Sendable (String) -> Void
    ) throws -> any RunningProcessHandle {
        try spawnHandler(executablePath, arguments, workingDirectory, environment, onOutput)
    }
}
