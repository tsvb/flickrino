import Foundation
import Security

/// Outcome of reading a Keychain item, distinguishing missing items from access errors.
public enum KeychainReadResult: Sendable, Equatable {
    case found(String)
    case notFound
    case error(OSStatus)
}

/// Thin wrapper over the login keychain for the handful of secrets this app holds.
public enum Keychain {
    public static let service = service(forBundleID: Bundle.main.bundleIdentifier)

    /// Trial builds, such as `com.flickrino.app.sandbox`, keep their own item, so that they never read
    /// or replace the credentials of the installed app.
    static func service(forBundleID bundleID: String?) -> String {
        guard let bundleID, bundleID.hasPrefix("com.flickrino.app.") else { return "com.flickrino.credentials" }
        return "\(bundleID).credentials"
    }

    /// Atomically updates an existing Keychain item in place, preserving its ACL,
    /// and only inserts a new item when none exists yet (`errSecItemNotFound`).
    public static func set(_ value: String, for account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let data = Data(value.utf8)
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw KeychainError(status: updateStatus)
        }

        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

        let addStatus = SecItemAdd(insert as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw KeychainError(status: addStatus) }
    }

    public static func read(_ account: String) -> KeychainReadResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data,
                  let decoded = String(data: data, encoding: .utf8) else {
                return .error(errSecDecode)
            }
            return .found(decoded)
        case errSecItemNotFound:
            return .notFound
        default:
            return .error(status)
        }
    }

    public static func get(_ account: String) -> String? {
        if case let .found(value) = read(account) {
            return value
        }
        return nil
    }

    public static func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

public struct KeychainError: LocalizedError, Equatable, Sendable {
    public let status: OSStatus

    public init(status: OSStatus) {
        self.status = status
    }

    public var errorDescription: String? {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "unknown error"
        return "Keychain error \(status): \(message)"
    }
}
