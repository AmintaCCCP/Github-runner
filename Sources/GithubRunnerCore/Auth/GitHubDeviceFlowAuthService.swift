import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// GitHub OAuth 设备码授权响应模型。
public struct GitHubDeviceCodeResponse: Codable, Equatable, Sendable {
    public let deviceCode: String
    public let userCode: String
    public let verificationURI: URL
    public let expiresIn: Int
    public let interval: Int

    enum CodingKeys: String, CodingKey {
        case deviceCode = "device_code"
        case userCode = "user_code"
        case verificationURI = "verification_uri"
        case expiresIn = "expires_in"
        case interval
    }

    public init(
        deviceCode: String,
        userCode: String,
        verificationURI: URL,
        expiresIn: Int,
        interval: Int
    ) {
        self.deviceCode = deviceCode
        self.userCode = userCode
        self.verificationURI = verificationURI
        self.expiresIn = expiresIn
        self.interval = max(1, interval)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.deviceCode = try container.decode(String.self, forKey: .deviceCode)
        self.userCode = try container.decode(String.self, forKey: .userCode)
        self.verificationURI = try container.decode(URL.self, forKey: .verificationURI)
        self.expiresIn = try container.decode(Int.self, forKey: .expiresIn)
        self.interval = max(1, try container.decodeIfPresent(Int.self, forKey: .interval) ?? 5)
    }
}

/// GitHub OAuth 访问令牌换取结果。
public struct GitHubOAuthAccessToken: Codable, Equatable, Sendable {
    public let accessToken: String
    public let tokenType: String
    public let scope: String

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case scope
    }

    public init(accessToken: String, tokenType: String = "bearer", scope: String = "") {
        self.accessToken = accessToken
        self.tokenType = tokenType
        self.scope = scope
    }
}

/// GitHub OAuth 设备流认证错误。
public enum GitHubDeviceFlowError: Error, LocalizedError, Equatable, Sendable {
    case missingClientID
    case expiredToken
    case accessDenied
    case cancelled
    case invalidResponse(String)
    case httpError(statusCode: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .missingClientID:
            return "未配置 GitHub OAuth Client ID，请使用个人访问令牌（PAT）或从 GitHub CLI 导入登录。"
        case .expiredToken:
            return "设备验证码已过期，请重新发起浏览器授权。"
        case .accessDenied:
            return "您已在 GitHub 授权页面取消或拒绝本次登录请求。"
        case .cancelled:
            return "已取消 GitHub 浏览器登录。"
        case .invalidResponse(let detail):
            return "解析 GitHub OAuth 设备流响应失败：\(detail)"
        case .httpError(let statusCode, let message):
            return "GitHub OAuth 授权请求失败（状态码 \(statusCode)）：\(message)"
        }
    }
}

/// 基于 `HTTPClient` 的 GitHub OAuth Device Flow 认证服务（全跨平台可测，无需内置客户端密钥）。
public struct GitHubDeviceFlowAuthService: Sendable {
    public static let infoPlistClientIDKey = "GitHubOAuthClientID"
    public static let environmentClientIDKey = "GITHUB_RUNNER_OAUTH_CLIENT_ID"
    public static let defaultScope = "repo workflow"

    private let httpClient: any HTTPClient
    private let deviceCodeURL: URL
    private let accessTokenURL: URL
    private let sleepSeconds: @Sendable (TimeInterval) async throws -> Void
    private let nowProvider: @Sendable () -> Date

    public init(
        httpClient: any HTTPClient = URLSessionHTTPClient(),
        deviceCodeURL: URL = URL(string: "https://github.com/login/device/code")!,
        accessTokenURL: URL = URL(string: "https://github.com/login/oauth/access_token")!,
        sleepSeconds: (@Sendable (TimeInterval) async throws -> Void)? = nil,
        nowProvider: (@Sendable () -> Date)? = nil
    ) {
        self.httpClient = httpClient
        self.deviceCodeURL = deviceCodeURL
        self.accessTokenURL = accessTokenURL
        self.sleepSeconds = sleepSeconds ?? { seconds in
            let safeSeconds = max(0.05, seconds)
            try await Task.sleep(for: .milliseconds(Int64((safeSeconds * 1000.0).rounded())))
        }
        self.nowProvider = nowProvider ?? { Date() }
    }

    /// 按优先级读取 OAuth `client_id`：先读 `Info.plist` 字段 `GitHubOAuthClientID`，再读环境变量 `GITHUB_RUNNER_OAUTH_CLIENT_ID`；均为空时返回 `nil`。
    public static func resolveClientID(
        bundleInfo: [String: Any]? = Bundle.main.infoDictionary,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let rawPlist = bundleInfo?[infoPlistClientIDKey] as? String {
            let trimmed = rawPlist.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        if let rawEnv = environment[environmentClientIDKey] {
            let trimmed = rawEnv.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    /// 第一步：向 GitHub 申请设备码与 8 位用户验证码。
    public func requestDeviceCode(
        clientID: String,
        scope: String = GitHubDeviceFlowAuthService.defaultScope
    ) async throws -> GitHubDeviceCodeResponse {
        let trimmedClientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedClientID.isEmpty else {
            throw GitHubDeviceFlowError.missingClientID
        }

        let bodyString = Self.formURLEncoded([
            ("client_id", trimmedClientID),
            ("scope", scope)
        ])
        var request = URLRequest(url: deviceCodeURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("GithubRunnerMacApp/1.0", forHTTPHeaderField: "User-Agent")
        request.httpBody = Data(bodyString.utf8)

        let response = try await httpClient.send(request)
        guard (200..<300).contains(response.statusCode) else {
            let message = String(data: response.body, encoding: .utf8) ?? "HTTP \(response.statusCode)"
            throw GitHubDeviceFlowError.httpError(statusCode: response.statusCode, message: message)
        }

        do {
            let decoded = try JSONDecoder().decode(GitHubDeviceCodeResponse.self, from: response.body)
            guard GitHubURLSafety.isSafeGitHubURL(decoded.verificationURI) else {
                throw GitHubDeviceFlowError.invalidResponse("验证地址不受信任：\(decoded.verificationURI.absoluteString)")
            }
            return decoded
        } catch let error as GitHubDeviceFlowError {
            throw error
        } catch {
            throw GitHubDeviceFlowError.invalidResponse(error.localizedDescription)
        }
    }

    /// 第二步：按 GitHub Device Flow 规范轮询换取 OAuth 访问令牌，完整处理 `authorization_pending`、`slow_down`、`expired_token`、`access_denied` 与任务取消。
    public func pollForAccessToken(
        clientID: String,
        deviceCode: String,
        interval: Int,
        expiresIn: Int,
        onIntervalAdjusted: (@Sendable (Int) -> Void)? = nil
    ) async throws -> GitHubOAuthAccessToken {
        let trimmedClientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedClientID.isEmpty else {
            throw GitHubDeviceFlowError.missingClientID
        }

        let deadline = nowProvider().addingTimeInterval(TimeInterval(max(1, expiresIn)))
        var currentInterval = max(1, interval)

        struct PollResponsePayload: Decodable {
            let accessToken: String?
            let tokenType: String?
            let scope: String?
            let error: String?
            let errorDescription: String?
            let interval: Int?

            enum CodingKeys: String, CodingKey {
                case accessToken = "access_token"
                case tokenType = "token_type"
                case scope
                case error
                case errorDescription = "error_description"
                case interval
            }
        }

        while true {
            if Task.isCancelled {
                throw GitHubDeviceFlowError.cancelled
            }
            if nowProvider() >= deadline {
                throw GitHubDeviceFlowError.expiredToken
            }

            do {
                try await sleepSeconds(TimeInterval(currentInterval))
            } catch is CancellationError {
                throw GitHubDeviceFlowError.cancelled
            }

            if Task.isCancelled {
                throw GitHubDeviceFlowError.cancelled
            }
            if nowProvider() >= deadline {
                throw GitHubDeviceFlowError.expiredToken
            }

            let bodyString = Self.formURLEncoded([
                ("client_id", trimmedClientID),
                ("device_code", deviceCode),
                ("grant_type", "urn:ietf:params:oauth:grant-type:device_code")
            ])
            var request = URLRequest(url: accessTokenURL)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue("GithubRunnerMacApp/1.0", forHTTPHeaderField: "User-Agent")
            request.httpBody = Data(bodyString.utf8)

            let response = try await httpClient.send(request)
            guard (200..<300).contains(response.statusCode) else {
                let message = String(data: response.body, encoding: .utf8) ?? "HTTP \(response.statusCode)"
                throw GitHubDeviceFlowError.httpError(statusCode: response.statusCode, message: message)
            }

            let payload: PollResponsePayload
            do {
                payload = try JSONDecoder().decode(PollResponsePayload.self, from: response.body)
            } catch {
                throw GitHubDeviceFlowError.invalidResponse(error.localizedDescription)
            }

            if let token = payload.accessToken, !token.isEmpty {
                return GitHubOAuthAccessToken(
                    accessToken: token,
                    tokenType: payload.tokenType ?? "bearer",
                    scope: payload.scope ?? ""
                )
            }

            switch payload.error {
            case "authorization_pending":
                continue
            case "slow_down":
                if let serverInterval = payload.interval, serverInterval > currentInterval {
                    currentInterval = serverInterval
                } else {
                    currentInterval += 5
                }
                onIntervalAdjusted?(currentInterval)
                continue
            case "expired_token":
                throw GitHubDeviceFlowError.expiredToken
            case "access_denied":
                throw GitHubDeviceFlowError.accessDenied
            case let other?:
                let detail = payload.errorDescription ?? other
                throw GitHubDeviceFlowError.invalidResponse(detail)
            case nil:
                throw GitHubDeviceFlowError.invalidResponse("响应缺少 access_token 与 error 字段。")
            }
        }
    }

    private static func formURLEncoded(_ pairs: [(String, String)]) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return pairs.map { key, value in
            let encodedKey = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let encodedValue = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(encodedKey)=\(encodedValue)"
        }.joined(separator: "&")
    }
}
