import Foundation
import Security

protocol SecretStore: Sendable {
    func secret(for key: String) throws -> String?
    func setSecret(_ value: String, for key: String) throws
    func removeSecret(for key: String) throws
}

/// Хранилище секретов на основе Keychain. API-ключи и пароли никогда не
/// попадают в settings.json.
struct KeychainSecretStore: SecretStore {
    let service: String

    init(service: String = "com.kibrycker.mediastack") {
        self.service = service
    }

    func secret(for key: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw MediaStackError.keychain(status: status)
        }
        guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
            throw MediaStackError.keychain(status: errSecInvalidData)
        }
        return value
    }

    func setSecret(_ value: String, for key: String) throws {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]

        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            attributes as CFDictionary
        )
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw MediaStackError.keychain(status: updateStatus)
        }

        var insert = query
        insert.merge(attributes) { _, new in new }
        let addStatus = SecItemAdd(insert as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw MediaStackError.keychain(status: addStatus)
        }
    }

    func removeSecret(for key: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw MediaStackError.keychain(status: status)
        }
    }
}

/// Потокобезопасное хранилище в памяти для тестов и превью.
final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]

    init(values: [String: String] = [:]) {
        self.values = values
    }

    func secret(for key: String) throws -> String? {
        lock.withLock { values[key] }
    }

    func setSecret(_ value: String, for key: String) throws {
        lock.withLock { values[key] = value }
    }

    func removeSecret(for key: String) throws {
        _ = lock.withLock { values.removeValue(forKey: key) }
    }
}
