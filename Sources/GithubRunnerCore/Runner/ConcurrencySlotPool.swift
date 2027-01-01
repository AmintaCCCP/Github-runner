import Foundation

/// 并发槽位池：用于限制同时活跃的本地 Runner 实例数量（FIFO 排队，支持任务取消与动态上限调整）。
public actor ConcurrencySlotPool {
    private var limit: Int
    private var inUse: Int = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    public init(limit: Int = AppSettings.defaultMaxConcurrentRunners) {
        self.limit = max(1, limit)
    }

    public var currentInUse: Int { inUse }
    public var currentLimit: Int { limit }

    public func updateLimit(_ newLimit: Int) {
        limit = max(1, newLimit)
        wakeWaitersIfPossible()
    }

    public func acquire() async throws {
        try Task.checkCancellation()
        if inUse < limit {
            inUse += 1
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if inUse < limit {
                    inUse += 1
                    continuation.resume()
                    return
                }
                waiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    public func release() {
        if inUse > 0 {
            inUse -= 1
        }
        wakeWaitersIfPossible()
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func wakeWaitersIfPossible() {
        while inUse < limit, !waiters.isEmpty {
            let next = waiters.removeFirst()
            inUse += 1
            next.continuation.resume()
        }
    }
}
