import Foundation
#if canImport(Security)
import Security
#endif

/// 环境变量与代理密码安全存储协议（支持钥匙串与内存测试替身）。
public protocol EnvironmentSecretStore: Sendable {
    func saveSecret(_ value: String, forKey key: String) throws
    func loadSecret(forKey key: String) throws -> String?
    func deleteSecret(forKey key: String) throws
}

public extension EnvironmentSecretStore {
    static var proxyPasswordKey: String { "proxy.password" }

    static func customEnvironmentKey(for entryID: UUID) -> String {
        "env.\(entryID.uuidString)"
    }

    func saveProxyPassword(_ password: String) throws {
        if password.isEmpty {
            try deleteSecret(forKey: Self.proxyPasswordKey)
        } else {
            try saveSecret(password, forKey: Self.proxyPasswordKey)
        }
    }

    func loadProxyPassword() throws -> String? {
        try loadSecret(forKey: Self.proxyPasswordKey)
    }

    func deleteProxyPassword() throws {
        try deleteSecret(forKey: Self.proxyPasswordKey)
    }

    func saveCustomEnvironmentSecret(_ value: String, for entryID: UUID) throws {
        let key = Self.customEnvironmentKey(for: entryID)
        if value.isEmpty {
            try deleteSecret(forKey: key)
        } else {
            try saveSecret(value, forKey: key)
        }
    }

    func loadCustomEnvironmentSecret(for entryID: UUID) throws -> String? {
        try loadSecret(forKey: Self.customEnvironmentKey(for: entryID))
    }

    func deleteCustomEnvironmentSecret(for entryID: UUID) throws {
        try deleteSecret(forKey: Self.customEnvironmentKey(for: entryID))
    }
}

/// 供单元测试使用的线程安全内存凭据存储。
public final class InMemoryEnvironmentSecretStore: EnvironmentSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String]

    public init(initialSecrets: [String: String] = [:]) {
        self.storage = initialSecrets
    }

    public func saveSecret(_ value: String, forKey key: String) throws {
        lock.withLock {
            storage[key] = value
        }
    }

    public func loadSecret(forKey key: String) throws -> String? {
        lock.withLock {
            storage[key]
        }
    }

    public func deleteSecret(forKey key: String) throws {
        _ = lock.withLock {
            storage.removeValue(forKey: key)
        }
    }
}

/// 使用 macOS 默认登录钥匙串（`kSecClassGenericPassword`）安全保存代理密码与敏感自定义环境变量。
/// 刻意不设置 `kSecAttrAccessGroup`、`kSecUseDataProtectionKeychain` 或受限 Entitlements，兼容本地临时签名。
public final class KeychainEnvironmentSecretStore: EnvironmentSecretStore, Sendable {
    public let service: String

    public init(service: String = "com.amintacccp.github-runner.env-secrets") {
        self.service = service
    }

    public func saveSecret(_ value: String, forKey key: String) throws {
        #if canImport(Security)
        guard let data = value.data(using: .utf8) else {
            throw TokenStoreError.encodingFailed
        }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]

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

    public func loadSecret(forKey key: String) throws -> String? {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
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
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            return nil
        }
        return value
        #else
        throw TokenStoreError.unsupportedPlatform
        #endif
    }

    public func deleteSecret(forKey key: String) throws {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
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
