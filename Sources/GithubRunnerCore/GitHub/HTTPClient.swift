import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CFNetwork)
import CFNetwork
#endif

public struct HTTPResponse: Equatable, Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    /// 大小写不敏感地读取 HTTP 响应头值。
    public func headerValue(for name: String) -> String? {
        if let exact = headers[name] {
            return exact
        }
        let target = name.lowercased()
        for (key, value) in headers where key.lowercased() == target {
            return value
        }
        return nil
    }
}

public protocol HTTPClient: Sendable {
    func send(_ request: URLRequest) async throws -> HTTPResponse
    func download(from url: URL, headers: [String: String]) async throws -> Data
    func downloadToFile(
        from url: URL,
        to destinationURL: URL,
        headers: [String: String],
        timeoutInterval: TimeInterval,
        onProgress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws
}

public extension HTTPClient {
    /// 默认回退实现，确保已有测试桩无需修改即可继续遵循 `HTTPClient`。
    func downloadToFile(
        from url: URL,
        to destinationURL: URL,
        headers: [String: String],
        timeoutInterval: TimeInterval = 300,
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()
        let data = try await download(from: url, headers: headers)
        try Task.checkCancellation()
        let total = Int64(data.count)
        try data.write(to: destinationURL, options: .atomic)
        onProgress?(total, total)
    }
}

public final class URLSessionHTTPClient: HTTPClient, Sendable {
    private let session: URLSession
    private let ownsSession: Bool

    public init(session: URLSession = .shared) {
        self.session = session
        self.ownsSession = false
    }

    /// 按代理配置构造专用 `URLSessionHTTPClient`（在 macOS 下应用 `connectionProxyDictionary`，Linux 下安全回退 `.default`）。
    public init(
        proxyConfiguration: ProxyConfiguration,
        proxyPassword: String? = nil
    ) {
        let config = Self.makeSessionConfiguration(
            for: proxyConfiguration,
            proxyPassword: proxyPassword
        )
        self.session = URLSession(configuration: config)
        self.ownsSession = true
    }

    deinit {
        if ownsSession {
            session.finishTasksAndInvalidate()
        }
    }

    /// 根据代理配置生成对应的 `URLSessionConfiguration`。
    public static func makeSessionConfiguration(
        for proxyConfiguration: ProxyConfiguration,
        proxyPassword: String? = nil
    ) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        #if !canImport(FoundationNetworking)
        switch proxyConfiguration.mode {
        case .system:
            config.connectionProxyDictionary = nil
        case .direct:
            config.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: 0,
                kCFNetworkProxiesHTTPSEnable as String: 0,
                kCFNetworkProxiesSOCKSEnable as String: 0,
                kCFNetworkProxiesProxyAutoConfigEnable as String: 0,
                kCFNetworkProxiesProxyAutoDiscoveryEnable as String: 0
            ]
        case .manual:
            var proxyDict: [AnyHashable: Any] = [
                kCFNetworkProxiesHTTPEnable as String: 0,
                kCFNetworkProxiesHTTPSEnable as String: 0,
                kCFNetworkProxiesSOCKSEnable as String: 0,
                kCFNetworkProxiesProxyAutoConfigEnable as String: 0,
                kCFNetworkProxiesProxyAutoDiscoveryEnable as String: 0
            ]
            if let parsedHTTP = ProxyConfiguration.parseHostAndPort(from: proxyConfiguration.httpProxy, defaultPort: 8080) {
                proxyDict[kCFNetworkProxiesHTTPEnable as String] = 1
                proxyDict[kCFNetworkProxiesHTTPProxy as String] = parsedHTTP.host
                proxyDict[kCFNetworkProxiesHTTPPort as String] = parsedHTTP.port
            }
            if let parsedHTTPS = ProxyConfiguration.parseHostAndPort(from: proxyConfiguration.httpsProxy, defaultPort: 8080) {
                proxyDict[kCFNetworkProxiesHTTPSEnable as String] = 1
                proxyDict[kCFNetworkProxiesHTTPSProxy as String] = parsedHTTPS.host
                proxyDict[kCFNetworkProxiesHTTPSPort as String] = parsedHTTPS.port
            }
            let exceptions = proxyConfiguration.noProxyExceptionsList
            if !exceptions.isEmpty {
                proxyDict[kCFNetworkProxiesExceptionsList as String] = exceptions
            }
            let cleanUser = proxyConfiguration.username.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanUser.isEmpty {
                proxyDict[kCFProxyUsernameKey as String] = cleanUser
                if let proxyPassword, !proxyPassword.isEmpty {
                    proxyDict[kCFProxyPasswordKey as String] = proxyPassword
                }
            }
            config.connectionProxyDictionary = proxyDict
        }
        #endif
        return config
    }

    public func send(_ request: URLRequest) async throws -> HTTPResponse {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            return HTTPResponse(statusCode: 0, headers: [:], body: data)
        }
        var headerMap: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            headerMap[String(describing: key)] = String(describing: value)
        }
        return HTTPResponse(statusCode: http.statusCode, headers: headerMap, body: data)
    }

    public func download(from url: URL, headers: [String: String]) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let response = try await send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw GitHubAPIError.httpError(
                statusCode: response.statusCode,
                message: String(data: response.body, encoding: .utf8) ?? "下载失败"
            )
        }
        return response.body
    }

    public func downloadToFile(
        from url: URL,
        to destinationURL: URL,
        headers: [String: String],
        timeoutInterval: TimeInterval = 300,
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = max(10, timeoutInterval)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try? fm.removeItem(at: destinationURL)
        }

        #if !canImport(FoundationNetworking)
        let (asyncBytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GitHubAPIError.httpError(statusCode: 0, message: "无效的 HTTP 下载响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            var errorBytes: [UInt8] = []
            for try await byte in asyncBytes {
                errorBytes.append(byte)
                if errorBytes.count >= 4096 { break }
            }
            let message = String(bytes: errorBytes, encoding: .utf8) ?? "下载失败"
            if http.statusCode == 429 {
                throw GitHubAPIError.rateLimited(
                    statusCode: 429,
                    message: message,
                    retryAfterSeconds: Self.parseRetryAfter(from: http),
                    resetAt: nil
                )
            }
            throw GitHubAPIError.httpError(statusCode: http.statusCode, message: message)
        }

        let expectedTotal: Int64? = http.expectedContentLength > 0 ? http.expectedContentLength : nil
        guard fm.createFile(atPath: destinationURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: destinationURL)
        var succeeded = false
        defer {
            try? handle.close()
            if !succeeded {
                try? fm.removeItem(at: destinationURL)
            }
        }

        let chunkCapacity = 65_536
        var buffer = Data()
        buffer.reserveCapacity(chunkCapacity)
        var downloaded: Int64 = 0
        onProgress?(0, expectedTotal)

        for try await byte in asyncBytes {
            try Task.checkCancellation()
            buffer.append(byte)
            if buffer.count >= chunkCapacity {
                try handle.write(contentsOf: buffer)
                downloaded += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                onProgress?(downloaded, expectedTotal)
            }
        }
        if !buffer.isEmpty {
            try Task.checkCancellation()
            try handle.write(contentsOf: buffer)
            downloaded += Int64(buffer.count)
            buffer.removeAll(keepingCapacity: false)
        }
        onProgress?(downloaded, expectedTotal ?? downloaded)
        succeeded = true
        #else
        let response = try await send(request)
        try Task.checkCancellation()
        guard (200..<300).contains(response.statusCode) else {
            let message = String(data: response.body, encoding: .utf8) ?? "下载失败"
            if response.statusCode == 429 {
                let retryAfter = response.headerValue(for: "Retry-After").flatMap(TimeInterval.init)
                throw GitHubAPIError.rateLimited(
                    statusCode: 429,
                    message: message,
                    retryAfterSeconds: retryAfter,
                    resetAt: nil
                )
            }
            throw GitHubAPIError.httpError(statusCode: response.statusCode, message: message)
        }
        let total = Int64(response.body.count)
        try response.body.write(to: destinationURL, options: .atomic)
        onProgress?(total, total)
        #endif
    }

    #if !canImport(FoundationNetworking)
    private static func parseRetryAfter(from response: HTTPURLResponse) -> TimeInterval? {
        for (key, value) in response.allHeaderFields where String(describing: key).lowercased() == "retry-after" {
            let raw = String(describing: value).trimmingCharacters(in: .whitespacesAndNewlines)
            if let seconds = TimeInterval(raw), seconds >= 0 {
                return seconds
            }
        }
        return nil
    }
    #endif
}
