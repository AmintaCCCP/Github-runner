import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import GithubRunnerCore

final class ProcessRunnerTests: XCTestCase {
    func testFoundationProcessRunnerCapturesStdoutStderrAndExitCode() async throws {
        let runner = FoundationProcessRunner()
        let result = try await runner.run(
            executablePath: "/bin/sh",
            arguments: ["-c", "echo hello-out; echo hello-err >&2; exit 7"],
            workingDirectory: nil,
            environment: nil
        )
        XCTAssertEqual(result.exitCode, 7)
        XCTAssertFalse(result.isSuccess)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "hello-out")
        XCTAssertEqual(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines), "hello-err")
    }

    func testFoundationProcessRunnerHandlesEmptyOutputWithoutThrowing() async throws {
        let runner = FoundationProcessRunner()
        let result = try await runner.run(
            executablePath: "/bin/sh",
            arguments: ["-c", "exit 0"],
            workingDirectory: nil,
            environment: nil
        )
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.stdout, "")
        XCTAssertEqual(result.stderr, "")
    }

    func testFoundationProcessRunnerPassesStandardInputAndClosesPipe() async throws {
        let runner = FoundationProcessRunner()
        let sampleInput = "hello-from-standard-input\n"
        let result = try await runner.run(
            executablePath: "/bin/cat",
            arguments: [],
            workingDirectory: nil,
            environment: nil,
            standardInput: Data(sampleInput.utf8)
        )
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout, sampleInput)
        XCTAssertEqual(result.stderr, "")
    }

    func testFoundationProcessRunnerHandlesLargeConcurrentStdoutAndStderrWithoutDeadlock() async throws {
        let runner = FoundationProcessRunner()
        // 向 stdout 和 stderr 同时写入各 256 KiB（远超 64 KiB 管道缓冲区），验证并发排空不会死锁
        let script = """
        (dd if=/dev/zero bs=1024 count=256 2>/dev/null | tr '\\0' 'A') &
        p1=$!
        (dd if=/dev/zero bs=1024 count=256 2>/dev/null | tr '\\0' 'B' >&2) &
        p2=$!
        wait "$p1" "$p2"
        """
        let result = try await runner.run(
            executablePath: "/bin/sh",
            arguments: ["-c", script],
            workingDirectory: nil,
            environment: nil
        )
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout.utf8.count, 256 * 1024)
        XCTAssertEqual(result.stderr.utf8.count, 256 * 1024)
    }

    func testFoundationProcessHandleTerminateGracefullyEscalatesToSIGKILLWhenSIGTERMIsIgnored() async throws {
        let runner = FoundationProcessRunner()
        let readyBox = ReadyLineBox()
        let handle = try runner.spawn(
            executablePath: "/bin/sh",
            arguments: ["-c", "trap '' TERM; echo READY; sleep 30"],
            workingDirectory: nil,
            environment: nil
        ) { line in
            if line.contains("READY") {
                readyBox.markReady()
            }
        }

        let readyDeadline = Date().addingTimeInterval(3.0)
        while !readyBox.isReady && Date() < readyDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(readyBox.isReady, "Expected spawned shell to signal READY after installing TERM trap")

        let start = Date()
        let exitCode = await handle.terminateGracefully(gracePeriodNanoseconds: 300_000_000)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertNotEqual(exitCode, 0)
        XCTAssertLessThan(elapsed, 5.0, "Expected SIGKILL escalation well before 30s sleep finishes (took \(elapsed)s)")
    }

    func testFoundationProcessHandleProcessGroupTerminationKillsGrandchildProcesses() async throws {
        let runner = FoundationProcessRunner()
        let pidBox = ChildPIDBox()
        let handle = try runner.spawn(
            executablePath: "/bin/sh",
            arguments: ["-c", "sleep 30 & echo CHILD:$!; wait"],
            workingDirectory: nil,
            environment: nil
        ) { line in
            if let range = line.range(of: "CHILD:") {
                let raw = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if let pid = Int32(raw) {
                    pidBox.set(pid)
                }
            }
        }

        let deadline = Date().addingTimeInterval(3.0)
        while pidBox.pid == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let childPID = try XCTUnwrap(pidBox.pid, "Expected child PID to be printed by shell")

        _ = await handle.terminateGracefully(gracePeriodNanoseconds: 300_000_000)

        #if canImport(Darwin) || canImport(Glibc)
        // 给内核短暂时间回收子进程
        let reapDeadline = Date().addingTimeInterval(2.0)
        while kill(childPID, 0) == 0 && Date() < reapDeadline {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        if let pgid = handle.processGroupIdentifier {
            XCTAssertGreaterThan(pgid, 0)
            XCTAssertNotEqual(kill(childPID, 0), 0, "Expected grandchild process \(childPID) in PGID \(pgid) to be terminated")
        }
        #endif
    }

    func testFoundationProcessHandleWaitUntilExitIsThreadSafeForMultipleWaiters() async throws {
        let runner = FoundationProcessRunner()
        let handle = try runner.spawn(
            executablePath: "/bin/sh",
            arguments: ["-c", "sleep 0.1; exit 0"],
            workingDirectory: nil,
            environment: nil
        ) { _ in }

        async let first = handle.waitUntilExit()
        async let second = handle.waitUntilExit()
        let (code1, code2) = await (first, second)
        XCTAssertEqual(code1, 0)
        XCTAssertEqual(code2, 0)
    }
}

private final class ReadyLineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var ready = false

    var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ready
    }

    func markReady() {
        lock.lock()
        ready = true
        lock.unlock()
    }
}

private final class ChildPIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int32?

    var pid: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Int32) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}
