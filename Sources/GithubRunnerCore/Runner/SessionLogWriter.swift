import Foundation

/// 按运行 ID 异步流式落盘会话日志（使用后台串行队列，不阻塞协调器 actor 或主线程，同时执行令牌脱敏）。
public final class SessionLogWriter: @unchecked Sendable {
    private let logsDirectoryURL: URL
    private let queue = DispatchQueue(label: "com.amintacccp.github-runner.session-log-writer", qos: .utility)
    private let isoFormatter: ISO8601DateFormatter

    public init(logsDirectoryURL: URL) {
        self.logsDirectoryURL = logsDirectoryURL
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.isoFormatter = formatter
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
        guard let fileURL = try? logFileURL(for: runID) else { return }
        let dirURL = logsDirectoryURL
        let ts = isoFormatter.string(from: timestamp)
        let line = "[\(ts)] [\(level.rawValue.uppercased())] [\(source)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        queue.async {
            let fm = FileManager.default
            if !fm.fileExists(atPath: dirURL.path) {
                try? fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
            }
            if !fm.fileExists(atPath: fileURL.path) {
                fm.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        }
    }

    /// 等待所有挂起的后台日志写入落盘（供日志导出或单元测试确定性验证使用）。
    public func flush() async {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume()
            }
        }
    }

    /// 对文本中的敏感令牌执行脱敏替换，避免凭据写入内存日志或磁盘日志文件。
    public static func redact(_ text: String, secrets: [String]) -> String {
        var sanitized = text
        for secret in secrets where !secret.isEmpty {
            sanitized = sanitized.replacingOccurrences(of: secret, with: "***")
        }
        return sanitized
    }
}
