import Foundation
#if canImport(Network)
import Network
#endif

/// 网络可达性监听抽象协议（在 Linux 测试环境中无 `Network` 框架依赖，可注入模拟实现）。
public protocol NetworkPathMonitoring: Sendable {
    var isSatisfied: Bool { get }
    func waitUntilSatisfied() async throws
}

#if canImport(Network)
/// 基于 macOS 原生 `NWPathMonitor` 的网络可达性监听器（无需任何额外 Entitlement）。
public final class SystemNetworkPathMonitor: NetworkPathMonitoring, @unchecked Sendable {
    private let monitor: NWPathMonitor
    private let queue = DispatchQueue(label: "com.amintacccp.github-runner.network-monitor", qos: .utility)
    private let lock = NSLock()
    private var _isSatisfied: Bool = true
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    public init() {
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handlePathUpdate(satisfied: path.status == .satisfied)
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }

    public var isSatisfied: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isSatisfied
    }

    public func waitUntilSatisfied() async throws {
        try Task.checkCancellation()
        if isSatisfied { return }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if _isSatisfied {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters.append((id: waiterID, continuation: continuation))
                lock.unlock()
            }
        } onCancel: {
            self.cancelWaiter(id: waiterID)
        }
    }

    private func handlePathUpdate(satisfied: Bool) {
        var toResume: [CheckedContinuation<Void, Error>] = []
        lock.lock()
        _isSatisfied = satisfied
        if satisfied && !waiters.isEmpty {
            toResume = waiters.map(\.continuation)
            waiters.removeAll()
        }
        lock.unlock()

        for continuation in toResume {
            continuation.resume()
        }
    }

    private func cancelWaiter(id: UUID) {
        var target: CheckedContinuation<Void, Error>?
        lock.lock()
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            target = waiters.remove(at: index).continuation
        }
        lock.unlock()
        target?.resume(throwing: CancellationError())
    }
}
#endif
