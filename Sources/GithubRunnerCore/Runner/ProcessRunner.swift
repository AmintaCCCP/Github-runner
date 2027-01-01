import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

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
    var processIdentifier: Int32? { get }
    var processGroupIdentifier: Int32? { get }
    func terminate()
    func waitUntilExit() async -> Int32
    func terminateGracefully(gracePeriodNanoseconds: UInt64) async -> Int32
}

public extension RunningProcessHandle {
    var processIdentifier: Int32? { nil }
    var processGroupIdentifier: Int32? { nil }

    func terminateGracefully(gracePeriodNanoseconds: UInt64 = 5_000_000_000) async -> Int32 {
        terminate()
        return await waitUntilExit()
    }
}

public protocol ProcessRunner: Sendable {
    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?
    ) async throws -> ProcessExecutionResult

    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?,
        standardInput: Data?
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

    func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL? = nil,
        environment: [String: String]? = nil,
        standardInput: Data?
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
    private let isolatedPGID: Int32?
    private let lock = NSLock()
    private var terminated = false
    private var exitedStatus: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []

    public var processIdentifier: Int32? {
        let pid = process.processIdentifier
        return pid > 0 ? pid : nil
    }

    public var processGroupIdentifier: Int32? {
        isolatedPGID
    }

    init(process: Process, isolatedPGID: Int32? = nil) {
        self.process = process
        self.isolatedPGID = isolatedPGID

        process.terminationHandler = { [weak self] proc in
            self?.finish(with: proc.terminationStatus)
        }
        if !process.isRunning {
            finish(with: process.terminationStatus)
        }
    }

    private func finish(with status: Int32) {
        let pendingWaiters: [CheckedContinuation<Int32, Never>]
        lock.lock()
        if exitedStatus != nil {
            lock.unlock()
            return
        }
        exitedStatus = status
        pendingWaiters = waiters
        waiters.removeAll()
        lock.unlock()

        for waiter in pendingWaiters {
            waiter.resume(returning: status)
        }
    }

    private func currentExitStatus() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        return exitedStatus
    }

    public func terminate() {
        lock.lock()
        let alreadyTerminated = terminated
        let alreadyExited = exitedStatus != nil
        terminated = true
        lock.unlock()

        guard !alreadyTerminated, !alreadyExited, process.isRunning else { return }
        sendSignal(SIGTERM)
    }

    public func forceKill() {
        guard currentExitStatus() == nil, process.isRunning else { return }
        sendSignal(SIGKILL)
    }

    private func sendSignal(_ sig: Int32) {
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        #if canImport(Darwin) || canImport(Glibc)
        if let pgid = isolatedPGID, pgid > 0, pgid != getpgrp() {
            _ = kill(-pgid, sig)
        } else {
            _ = kill(pid, sig)
        }
        #else
        if sig == SIGTERM {
            process.terminate()
        }
        #endif
    }

    public func waitUntilExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let status = exitedStatus {
                lock.unlock()
                continuation.resume(returning: status)
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    public func terminateGracefully(gracePeriodNanoseconds: UInt64 = 5_000_000_000) async -> Int32 {
        terminate()
        if let status = currentExitStatus() {
            return status
        }

        let killTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: gracePeriodNanoseconds)
            guard !Task.isCancelled else { return }
            self?.forceKill()
        }
        let status = await waitUntilExit()
        killTimer.cancel()
        return status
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
        try await run(
            executablePath: executablePath,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment,
            standardInput: nil
        )
    }

    public func run(
        executablePath: String,
        arguments: [String],
        workingDirectory: URL?,
        environment: [String: String]?,
        standardInput: Data?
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

            var stdinPipe: Pipe?
            if standardInput != nil {
                let pipe = Pipe()
                process.standardInput = pipe
                stdinPipe = pipe
            }

            final class RunCaptureBox: @unchecked Sendable {
                let lock = NSLock()
                var stdoutData = Data()
                var stderrData = Data()
                var readError: Error?
                var exitCode: Int32 = 0
                var terminationLeft = false
            }

            let box = RunCaptureBox()
            let group = DispatchGroup()
            group.enter() // 进程退出
            group.enter() // stdout 排空
            group.enter() // stderr 排空

            process.terminationHandler = { proc in
                box.lock.lock()
                let shouldLeave = !box.terminationLeft
                box.terminationLeft = true
                box.exitCode = proc.terminationStatus
                box.lock.unlock()
                if shouldLeave {
                    group.leave()
                }
            }

            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                try? stdoutPipe.fileHandleForReading.close()
                try? stderrPipe.fileHandleForReading.close()
                try? stdinPipe?.fileHandleForWriting.close()
                continuation.resume(throwing: error)
                return
            }

            // 写入标准输入并关闭写端，防止子进程等待 EOF 阻塞
            if let inputData = standardInput, let stdinPipe {
                DispatchQueue.global(qos: .utility).async {
                    try? stdinPipe.fileHandleForWriting.write(contentsOf: inputData)
                    try? stdinPipe.fileHandleForWriting.close()
                }
            }

            // 在子进程退出前并发持续排空 stdout 与 stderr，彻底消除 64 KiB 管道缓冲区死锁
            DispatchQueue.global(qos: .utility).async {
                defer { group.leave() }
                do {
                    let data = try stdoutPipe.fileHandleForReading.readToEnd() ?? Data()
                    box.lock.lock()
                    box.stdoutData = data
                    box.lock.unlock()
                } catch {
                    box.lock.lock()
                    if box.readError == nil {
                        box.readError = error
                    }
                    box.lock.unlock()
                }
            }

            DispatchQueue.global(qos: .utility).async {
                defer { group.leave() }
                do {
                    let data = try stderrPipe.fileHandleForReading.readToEnd() ?? Data()
                    box.lock.lock()
                    box.stderrData = data
                    box.lock.unlock()
                } catch {
                    box.lock.lock()
                    if box.readError == nil {
                        box.readError = error
                    }
                    box.lock.unlock()
                }
            }

            group.notify(queue: .global(qos: .utility)) {
                box.lock.lock()
                let readError = box.readError
                let exitCode = box.exitCode
                let outData = box.stdoutData
                let errData = box.stderrData
                box.lock.unlock()

                if let readError {
                    continuation.resume(throwing: readError)
                    return
                }
                let result = ProcessExecutionResult(
                    exitCode: exitCode,
                    stdout: String(data: outData, encoding: .utf8) ?? "",
                    stderr: String(data: errData, encoding: .utf8) ?? ""
                )
                continuation.resume(returning: result)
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

        // 为子进程分配独立进程组（PGID == pid），确保终止时可向 -pgid 发送信号清理整个进程树
        var isolatedPGID: Int32?
        #if canImport(Darwin) || canImport(Glibc)
        let pid = process.processIdentifier
        if pid > 0 {
            let setResult = setpgid(pid, pid)
            let actualPGID = getpgid(pid)
            if (setResult == 0 || actualPGID == pid), actualPGID == pid, actualPGID != getpgrp() {
                isolatedPGID = pid
            }
        }
        #endif

        return FoundationProcessHandle(process: process, isolatedPGID: isolatedPGID)
    }
}
