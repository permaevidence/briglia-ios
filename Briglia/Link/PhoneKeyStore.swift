import BrigliaLink
import Foundation
import Security

/// Where the phone's key of a pairing lives. One key per pairing (plan
/// §4.1); it is saved before the pairing request leaves the phone.
protocol PhoneKeyStore: AnyObject {
    func load() -> Stored<LinkSecretKey>
    /// Durable when it returns.
    func save(_ key: LinkSecretKey) throws
    /// Also one that can't be read. Nothing to delete is no failure.
    func delete() throws
}

/// The key in the iOS Keychain: this device only, readable after the first
/// unlock (so a notification extension can use it later), never synchronized.
///
/// Not done yet, because it needs the company's identifiers: the Keychain
/// access group that shares the key with the notification extension.
final class KeychainPhoneKeyStore: PhoneKeyStore {
    struct Failure: Error {
        let status: OSStatus
    }

    private let service: String
    private let account: String

    init(service: String = "com.permaevidence.briglia.link", account: String) {
        self.service = service
        self.account = account
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }

    func load() -> Stored<LinkSecretKey> {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return .absent }
        guard status == errSecSuccess, let data = item as? Data, let key = try? LinkSecretKey(bytes: Array(data)) else {
            return .unreadable
        }
        return .value(key)
    }

    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }

    func save(_ key: LinkSecretKey) throws {
        let data = Data(key.secretBytes())
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(
                query as CFDictionary,
                [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
        // Read back: the key must be the one a later start finds.
        guard case .value(let stored) = load(), stored.secretBytes() == key.secretBytes() else {
            throw Failure(status: errSecItemNotFound)
        }
    }
}
