import Foundation
#if canImport(Security)
import Security
#endif

public enum TokenStoreError: Error, LocalizedError, Equatable, Sendable {
    case encodingFailed
    case keychainError(Int32)
    case unsupportedPlatform

    /// 供技术详情区域渐进披露的底层诊断码。
    public var diagnosticCode: String? {
        switch self {
        case .encodingFailed:
            return "TOKEN_UTF8_ENCODE_FAILED"
        case .keychainError(let status):
            return "Keychain OSStatus \(status)"
        case .unsupportedPlatform:
            return "KEYCHAIN_UNSUPPORTED_PLATFORM"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return "无法编码访问令牌内容，请检查令牌是否包含异常字符后重试。"
        case .keychainError(let status):
            switch status {
            case -128: // errSecUserCanceled
                return "已取消钥匙串访问授权，访问令牌未保存或未读取。"
            case -25293: // errSecAuthFailed
                return "钥匙串身份验证失败，请先解锁登录钥匙串后再试。"
            case -25308: // errSecInteractionNotAllowed
                return "当前无法弹出钥匙串授权窗口，请解锁系统登录钥匙串后重试。"
            case -25299: // errSecDuplicateItem
                return "钥匙串中已存在同名令牌条目，请先在钥匙串访问中清理旧条目后重试。"
            case -25300: // errSecItemNotFound
                return "未在钥匙串中找到已保存的 GitHub 访问令牌，请重新连接账号。"
            case -25294: // errSecNoSuchKeychain
                return "未找到可用的登录钥匙串，请检查系统钥匙串访问设置。"
            case -26275: // errSecDecode
                return "钥匙串中保存的令牌数据已损坏，请重新输入并保存访问令牌。"
            default:
                return "访问 macOS 钥匙串失败，请检查登录钥匙串是否已解锁并重试。"
            }
        case .unsupportedPlatform:
            return "当前运行平台不支持 macOS 钥匙串存储。"
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .encodingFailed:
            return "请重新复制 GitHub 个人访问令牌并粘贴。"
        case .keychainError(let status):
            switch status {
            case -128:
                return "请在系统弹出钥匙串授权提示时点击“始终允许”或“允许”。"
            case -25293, -25308, -25294:
                return "打开“钥匙串访问”应用并确保“登录”钥匙串处于解锁状态，随后重新尝试连接。"
            case -25299:
                return "在“钥匙串访问”中删除旧的 GithubRunner 令牌条目后重新连接。"
            case -25300, -26275:
                return "请重新粘贴访问令牌，或使用本地 gh CLI 重新导入。"
            default:
                return "可在“钥匙串访问”中检查权限设置，或重新输入令牌后再试。"
            }
        case .unsupportedPlatform:
            return "请在 macOS 设备上运行 GithubRunner 应用。"
        }
    }
}

public protocol TokenStore: Sendable {
    func saveToken(_ token: String) throws
    func loadToken() throws -> String?
    func deleteToken() throws
}

public final class InMemoryTokenStore: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?

    public init(initialToken: String? = nil) {
        self.token = initialToken
    }

    public func saveToken(_ token: String) throws {
        lock.lock()
        defer { lock.unlock() }
        self.token = token
    }

    public func loadToken() throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return token
    }

    public func deleteToken() throws {
        lock.lock()
        defer { lock.unlock() }
        token = nil
    }
}

/// Stores the GitHub PAT in the standard macOS default login Keychain using
/// `kSecClassGenericPassword` with `kSecAttrService` and `kSecAttrAccount`.
///
/// Intentionally avoids `kSecAttrAccessGroup`, `kSecUseDataProtectionKeychain`,
/// and `kSecAttrAccessible` flags so ad-hoc signed ("Sign to Run Locally")
/// builds work cleanly without a paid Apple Developer account or entitlements.
public final class KeychainTokenStore: TokenStore, Sendable {
    public let service: String
    public let account: String

    public init(
        service: String = "com.amintacccp.github-runner",
        account: String = "github-pat"
    ) {
        self.service = service
        self.account = account
    }

    public func saveToken(_ token: String) throws {
        #if canImport(Security)
        guard let data = token.data(using: .utf8) else {
            throw TokenStoreError.encodingFailed
        }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        // Delete any existing entry first for clean upsert
        SecItemDelete(baseQuery as CFDictionary)

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data

        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw TokenStoreError.keychainError(status)
        }
        #else
        throw TokenStoreError.unsupportedPlatform
        #endif
    }

    public func loadToken() throws -> String? {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw TokenStoreError.keychainError(status)
        }
        guard let data = result as? Data, let token = String(data: data, encoding: .utf8) else {
            return nil
        }
        return token
        #else
        throw TokenStoreError.unsupportedPlatform
        #endif
    }

    public func deleteToken() throws {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw TokenStoreError.keychainError(status)
        }
        #else
        throw TokenStoreError.unsupportedPlatform
        #endif
    }
}
