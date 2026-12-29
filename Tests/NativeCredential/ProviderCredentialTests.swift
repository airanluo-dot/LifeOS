#if os(macOS) && LIFEOS_NETWORK_SERVICE
import Darwin
import Foundation
import Security

/// Compiled only into a temporary standalone executable. No app hooks, library,
/// network client, command-line inputs or existing credential names are needed.
@main
private enum ProviderCredentialTests {
    private enum Failure: Error { case badBinding, occupied, mismatch, interaction, cleanup }

    static func main() {
        guard CommandLine.arguments.count == 1,
              ProcessInfo.processInfo.environment["LIFEOS_TEST_EPHEMERAL_KEYCHAIN"] == "1" else {
            print("Explicit ephemeral Keychain test opt-in required.")
            exit(2)
        }
        do {
            try unattendedTest()
            print("Keychain test passed. Verified copy, provider and endpoint isolation, replacement, revocation and cleanup.")
        } catch Failure.cleanup {
            print("Keychain test failed. Unable to verify removal of every synthetic entry.")
            exit(1)
        } catch {
            // Never stringify Security.framework errors, bindings or generated tokens.
            print("Keychain test failed. The login Keychain must already be unlocked and writable.")
            exit(1)
        }
    }

    private static func unattendedTest() throws {
        // SecItem's default macOS store is file based. Suppress unlock and ACL
        // dialogs for this short-lived process only, restoring its prior policy.
        var previous = DarwinBoolean(false)
        guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
              SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { throw Failure.interaction }
        var cleaned = true
        let result = Result { try verify(cleaned: &cleaned) }
        let restored = SecKeychainSetUserInteractionAllowed(previous.boolValue)
        guard cleaned else { throw Failure.cleanup }
        guard restored == errSecSuccess else { throw Failure.interaction }
        try result.get()
    }

    private static func verify(cleaned: inout Bool) throws {
        let copy = UUID()
        let root = "https://\(UUID().uuidString.lowercased()).invalid/v1"
        func binding(_ id: UUID, _ endpoint: String, localProvider: Bool = false) throws -> Data {
            // Exercise the provider discriminator of the account function only.
            // This .invalid fixture is never an allowed LM Studio destination.
            let service = try ServiceRoot(endpoint, loopbackOnly: false)
            let request = TransportRequest(.models, service: endpoint, loopbackOnly: localProvider,
                                           credentialScope: id)
            guard let value = ModelCredentials.binding(request, root: service) else { throw Failure.badBinding }
            return value
        }
        let primary = try binding(copy, root)
        let bindings = try [primary, binding(UUID(), root), binding(copy, root, localProvider: true),
                            binding(copy, root + "/other")]
        guard try binding(copy, root + "/") == primary, Set(bindings).count == bindings.count
        else { throw Failure.badBinding }
        for key in bindings {
            guard try ModelCredentials.token(key) == nil else { throw Failure.occupied }
        }

        var touched = [Data]()
        defer {
            // Even a failure midway through an update must clean up earlier insertions.
            // Never delete an entry outside the just-checked set of random bindings.
            for key in touched {
                do {
                    try ModelCredentials.set(key, bytes: nil)
                    if try ModelCredentials.token(key) != nil { cleaned = false }
                } catch { cleaned = false }
            }
        }
        let tokens = bindings.map { _ in UUID().uuidString }
        for (key, value) in zip(bindings, tokens) {
            touched.append(key)
            try ModelCredentials.set(key, bytes: Data(value.utf8))
        }
        for (key, value) in zip(bindings, tokens) {
            guard try ModelCredentials.token(key) == value else { throw Failure.mismatch }
        }
        let replacement = UUID().uuidString
        try ModelCredentials.set(primary, bytes: Data(replacement.utf8))
        guard try ModelCredentials.token(primary) == replacement else { throw Failure.mismatch }
        try ModelCredentials.set(primary, bytes: nil)
        guard try ModelCredentials.token(primary) == nil else { throw Failure.mismatch }
        for (key, value) in zip(bindings.dropFirst(), tokens.dropFirst()) {
            guard try ModelCredentials.token(key) == value else { throw Failure.mismatch }
        }
    }
}
#endif
