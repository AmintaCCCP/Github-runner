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
        lock.withLock {
            _isSatisfied
        }
    }

    private enum WaiterRegistration {
        case cancelled
        case satisfied
        case registered
    }

    /// 同步登记网络等待续体，确保续体恢复严格在锁外执行。
    private func registerWaiterSync(
        id: UUID,
        continuation: CheckedContinuation<Void, Error>
    ) -> WaiterRegistration {
        lock.withLock {
            if Task.isCancelled {
                return .cancelled
            }
            if _isSatisfied {
                return .satisfied
            }
            waiters.append((id: id, continuation: continuation))
            return .registered
        }
    }

    public func waitUntilSatisfied() async throws {
        try Task.checkCancellation()
        if isSatisfied { return }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                switch registerWaiterSync(id: waiterID, continuation: continuation) {
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                case .satisfied:
                    continuation.resume()
                case .registered:
                    break
                }
            }
        } onCancel: {
            self.cancelWaiter(id: waiterID)
        }
    }

    private func handlePathUpdate(satisfied: Bool) {
        let toResume: [CheckedContinuation<Void, Error>] = lock.withLock {
            _isSatisfied = satisfied
            guard satisfied && !waiters.isEmpty else { return [] }
            let pending = waiters.map(\.continuation)
            waiters.removeAll()
            return pending
        }

        for continuation in toResume {
            continuation.resume()
        }
    }

    private func cancelWaiter(id: UUID) {
        let target: CheckedContinuation<Void, Error>? = lock.withLock {
            guard let index = waiters.firstIndex(where: { $0.id == id }) else {
                return nil
            }
            return waiters.remove(at: index).continuation
        }
        target?.resume(throwing: CancellationError())
    }
}
#endif
