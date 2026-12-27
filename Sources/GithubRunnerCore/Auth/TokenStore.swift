import Foundation
#if canImport(Security)
import Security
#endif

public enum TokenStoreError: Error, LocalizedError, Equatable, Sendable {
    case encodingFailed
    case keychainError(Int32)
    case unsupportedPlatform

    public var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return "Failed to encode token data."
        case .keychainError(let status):
            return "macOS Keychain operation failed with status \(status)."
        case .unsupportedPlatform:
            return "Keychain is only available on Apple platforms."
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
