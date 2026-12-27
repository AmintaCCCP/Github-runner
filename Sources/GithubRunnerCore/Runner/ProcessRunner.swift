import Foundation

public struct ProcessExecutionResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public var isSuccess: Bool { exitCode == 0 }

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public protocol RunningProcessHandle: Sendable {
    func terminate()
    func waitUntilExit() async -> Int32
}

public protocol ProcessRunner: Sendable {
    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?
    ) async throws -> ProcessExecutionResult

    func spawn(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?,
        onOutput: @escaping @Sendable (String) -> Void
    ) throws -> any RunningProcessHandle
}

public extension ProcessRunner {
    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL? = nil,
        environment: [String: String]? = nil
    ) async throws -> ProcessExecutionResult {
        try await run(
            executablePath: executablePath,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment
        )
    }
}

public final class FoundationProcessHandle: RunningProcessHandle, @unchecked Sendable {
    private let process: Process
    private let lock = NSLock()
    private var terminated = false

    init(process: Process) {
        self.process = process
    }

    public func terminate() {
        lock.lock()
        let alreadyTerminated = terminated
        terminated = true
        lock.unlock()

        guard !alreadyTerminated, process.isRunning else { return }
        process.terminate()
    }

    public func waitUntilExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            if !process.isRunning {
                continuation.resume(returning: process.terminationStatus)
                return
            }
            process.terminationHandler = { proc in
                continuation.resume(returning: proc.terminationStatus)
            }
            if !process.isRunning {
                // Handle race if process exited right before handler assignment
                let status = process.terminationStatus
                if process.terminationHandler != nil {
                    process.terminationHandler = nil
                    continuation.resume(returning: status)
                }
            }
        }
    }
}

public final class FoundationProcessRunner: ProcessRunner, Sendable {
    public init() {}

    public func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?
    ) async throws -> ProcessExecutionResult {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments
            if let workingDirectory {
                process.currentDirectoryURL = workingDirectory
            }
            if let environment {
                process.environment = environment
            }

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            process.terminationHandler = { proc in
                let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                let result = ProcessExecutionResult(
                    exitCode: proc.terminationStatus,
                    stdout: String(data: outData, encoding: .utf8) ?? "",
                    stderr: String(data: errData, encoding: .utf8) ?? ""
                )
                continuation.resume(returning: result)
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    public func spawn(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?,
        onOutput: @escaping @Sendable (String) -> Void
    ) throws -> any RunningProcessHandle {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        if let workingDirectory {
            process.currentDirectoryURL = workingDirectory
        }
        if let environment {
            process.environment = environment
        }

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                for line in text.split(whereSeparator: \.isNewline) {
                    onOutput(String(line))
                }
            }
        }

        try process.run()
        return FoundationProcessHandle(process: process)
    }
}
