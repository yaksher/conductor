import Foundation
import Security

protocol PhoneVault: Sendable {
    func read() throws -> Data?
    func write(_ data: Data) throws
    func clear() throws
}

/// All tokens, deadlines, device and origin move together in one Keychain item.
struct PhoneKeychain: PhoneVault {
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "ConductorMobile.pairing.v1",
         kSecAttrAccount as String: "active",
         kSecAttrSynchronizable as String: false,
         kSecUseDataProtectionKeychain as String: true]
    }

    func read() throws -> Data? {
        var search = query
        search[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw PhoneClientError.storage }
        return data
    }

    func write(_ data: Data) throws {
        let values = [kSecValueData as String: data,
                      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly] as [String: Any]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw PhoneClientError.storage }
    }

    func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw PhoneClientError.storage }
    }
}
