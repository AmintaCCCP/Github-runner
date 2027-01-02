import Foundation

/// 线程安全的泛型锁盒，统一使用 `NSLock.withLock` 替代各测试文件中重复的手动锁包装类型。
final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initialValue: Value) {
        self.storage = initialValue
    }

    var value: Value {
        lock.withLock { storage }
    }

    @discardableResult
    func withLock<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        try lock.withLock {
            try body(&storage)
        }
    }

    func set(_ newValue: Value) {
        lock.withLock {
            storage = newValue
        }
    }
}
