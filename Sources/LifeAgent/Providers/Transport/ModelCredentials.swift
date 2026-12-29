import Foundation
#if os(macOS) && LIFEOS_NETWORK_SERVICE
import CryptoKit
import Security
#endif

/// The app never reads back a saved secret. Standalone tests and the CLI cannot use the app's keys.
enum ModelCredentials {
    /// The locally assigned physical-copy token is independent of all exported IDs.
    /// No unscoped lookup, fallback to older entries or sharing across providers.
    static func binding(_ request: TransportRequest, root: ServiceRoot) -> Data? {
        guard let scope = request.credentialScope else { return nil }
        let provider = request.loopbackOnly ? "lmStudio" : "compatible"
        return Data((scope.uuidString + "\n" + provider + "\n" + root.canonical).utf8)
    }

    #if os(macOS) && LIFEOS_NETWORK_SERVICE
    private static func query(_ binding: Data) -> [String: Any] {
        let account = Data(SHA256.hash(data: binding)).base64EncodedString()
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "dev.airanluo.LifeOS.provider.v2",
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }

    static func token(_ binding: Data?) throws -> String? {
        guard let binding else { return nil }
        var request = query(binding)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = result as? Data, TransportRequest.validToken(bytes)
        else { throw ModelError(.credentialUnavailable) }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func set(_ binding: Data?, bytes: Data?) throws {
        guard let binding else { throw ModelError(.credentialUnavailable) }
        var request = query(binding)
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
    static func token(_ binding: Data?) throws -> String? { nil }
    static func set(_ binding: Data?, bytes: Data?) throws { throw ModelError(.credentialUnavailable) }
    #endif
}
