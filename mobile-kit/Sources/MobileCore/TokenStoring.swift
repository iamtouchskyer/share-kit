import Foundation
import Security

/// Persistence seam for the session bearer token. Implementations must keep
/// the token out of UserDefaults, logs, and iCloud-synced storage.
public protocol TokenStoring: Sendable {
    func save(_ token: String) throws
    func load() -> String?
    func delete()
}

public enum TokenStoreError: Error, Equatable {
    case secFailure(OSStatus)
}

/// Generic-password keychain entry pinned to this device. The accessibility
/// class is non-synchronizing, so the token never leaves the device.
public struct KeychainTokenStore: TokenStoring {
    public let service: String
    public let account: String

    public init(
        service: String,
        account: String = "bearer"
    ) {
        self.service = service
        self.account = account
    }

    public func save(_ token: String) throws {
        let data = Data(token.utf8)
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = baseQuery
            update.forEach { addQuery[$0.key] = $0.value }
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw TokenStoreError.secFailure(status) }
    }

    public func load() -> String? {
        var result: AnyObject?
        let query = baseQuery.merging(
            [
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
        ) { current, _ in current }
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public func delete() {
        SecItemDelete(baseQuery as CFDictionary)
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

/// Volatile store for tests and previews. Never ship as a silent fallback.
///
/// @unchecked Sendable: token is only touched under the lock.
public final class InMemoryTokenStore: TokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?

    public init() {}

    public func save(_ token: String) throws {
        lock.lock()
        defer { lock.unlock() }
        self.token = token
    }

    public func load() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return token
    }

    public func delete() {
        lock.lock()
        defer { lock.unlock() }
        token = nil
    }
}
