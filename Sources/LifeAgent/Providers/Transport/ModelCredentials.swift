import Foundation
#if os(macOS) && LIFEOS_NETWORK_SERVICE
import CryptoKit
import Security
#endif

/// The app never reads back a saved secret. Standalone tests and the CLI cannot use the app's keys.
enum ModelCredentials {
    #if os(macOS) && LIFEOS_NETWORK_SERVICE
    private static func query(_ root: ServiceRoot) -> [String: Any] {
        let account = Data(SHA256.hash(data: Data(root.canonical.utf8))).base64EncodedString()
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "dev.airanluo.LifeOS.provider.v1",
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }

    static func token(_ root: ServiceRoot) throws -> String? {
        var request = query(root)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = result as? Data, TransportRequest.validToken(bytes)
        else { throw ModelError(.credentialUnavailable) }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func set(_ root: ServiceRoot, bytes: Data?) throws {
        var request = query(root)
        guard let bytes else {
            let status = SecItemDelete(request as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound
            else { throw ModelError(.credentialUnavailable) }
            return
        }
        guard TransportRequest.validToken(bytes) else { throw ModelError(.credentialUnavailable) }
        let update = [kSecValueData as String: bytes]
        var status = SecItemUpdate(request as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            request[kSecValueData as String] = bytes
            status = SecItemAdd(request as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ModelError(.credentialUnavailable) }
    }
    #else
    static func token(_ root: ServiceRoot) throws -> String? { nil }
    static func set(_ root: ServiceRoot, bytes: Data?) throws { throw ModelError(.credentialUnavailable) }
    #endif
}
