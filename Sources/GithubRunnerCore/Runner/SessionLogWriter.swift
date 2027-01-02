import Foundation

/// 按运行 ID 异步流式落盘会话日志（使用后台串行队列、会话级持久化 `FileHandle` 与批量刷盘，不阻塞协调器 actor 或主线程，同时执行令牌脱敏与路径安全校验）。
public final class SessionLogWriter: @unchecked Sendable {
    private let logsDirectoryURL: URL
    private let queue = DispatchQueue(label: "com.amintacccp.github-runner.session-log-writer", qos: .utility)
    private let isoFormatter: ISO8601DateFormatter
    /// 仅在串行 `queue` 上访问的会话级持久化文件句柄缓存，避免每行重复解析路径与开关文件描述符。
    private var openHandles: [String: FileHandle] = [:]

    public init(logsDirectoryURL: URL) {
        self.logsDirectoryURL = logsDirectoryURL
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.isoFormatter = formatter
    }

    deinit {
        for handle in openHandles.values {
            try? handle.close()
        }
        openHandles.removeAll()
    }

    public func logFileURL(for runID: String) throws -> URL {
        try StorageManager.resolvedPath(
            forRunID: runID,
            under: logsDirectoryURL,
            isDirectory: false,
            pathExtension: "log"
        )
    }

    public func append(
        runID: String,
        timestamp: Date,
        level: LogLevel,
        source: String,
        message: String
    ) {
        queue.async { [self] in
            guard let handle = openOrGetHandleOnQueue(for: runID) else { return }
            let ts = isoFormatter.string(from: timestamp)
            let line = "[\(ts)] [\(level.rawValue.uppercased())] [\(source)] \(message)\n"
            guard let data = line.data(using: .utf8) else { return }
            try? handle.write(contentsOf: data)
        }
    }

    /// 按批次合并编码并单次刷盘，大幅降低高频构建输出期间的磁盘 `write` 系统调用次数。
    public func appendBatch(runID: String, entries: [RunnerLogEntry]) {
        guard !entries.isEmpty else { return }
        queue.async { [self] in
            guard let handle = openOrGetHandleOnQueue(for: runID) else { return }
            var combined = ""
            combined.reserveCapacity(entries.count * 96)
            for entry in entries {
                let ts = isoFormatter.string(from: entry.timestamp)
                combined += "[\(ts)] [\(entry.level.rawValue.uppercased())] [\(entry.source)] \(entry.message)\n"
            }
            guard let data = combined.data(using: .utf8), !data.isEmpty else { return }
            try? handle.write(contentsOf: data)
        }
    }

    /// 结束指定运行会话：刷盘并关闭该 `runID` 对应的持久化文件句柄，防止文件描述符泄漏。
    public func finishSession(runID: String) {
        queue.async { [self] in
            guard let handle = openHandles.removeValue(forKey: runID) else { return }
            try? handle.synchronize()
            try? handle.close()
        }
    }

    /// 等待所有挂起的后台日志写入落盘（供日志导出或单元测试确定性验证使用）。
    public func flush() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                for handle in openHandles.values {
                    try? handle.synchronize()
                }
                continuation.resume()
            }
        }
    }

    /// 仅在串行 `queue` 上执行：首次打开会话时执行一次 `runID` 白名单、`resolvedPath` 路径边界与 `lstat` 符号链接校验，
    /// 新建日志文件保持 `0o600` 权限并缓存持久化 `FileHandle`。
    private func openOrGetHandleOnQueue(for runID: String) -> FileHandle? {
        if let existing = openHandles[runID] {
            return existing
        }

        let fm = FileManager.default
        if !fm.fileExists(atPath: logsDirectoryURL.path) {
            try? fm.createDirectory(at: logsDirectoryURL, withIntermediateDirectories: true)
        }

        guard let fileURL = try? logFileURL(for: runID) else {
            return nil
        }
        guard !StorageManager.isSymbolicLink(atPath: fileURL.path) else {
            return nil
        }

        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard !StorageManager.isSymbolicLink(atPath: fileURL.path),
              let handle = try? FileHandle(forWritingTo: fileURL) else {
            return nil
        }
        _ = try? handle.seekToEnd()
        openHandles[runID] = handle
        return handle
    }

    /// 对文本中的敏感令牌、代理密码与机密环境变量执行实时脱敏替换（按长度降序，避免短串破坏长串匹配）。
    public static func redact(_ text: String, secrets: [String]) -> String {
        guard !text.isEmpty, !secrets.isEmpty else { return text }
        let ordered = Array(Set(secrets.filter { !$0.isEmpty })).sorted { $0.count > $1.count }
        guard !ordered.isEmpty else { return text }
        var sanitized = text
        for secret in ordered {
            sanitized = sanitized.replacingOccurrences(of: secret, with: "***")
        }
        return sanitized
    }
}
