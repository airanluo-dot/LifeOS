#if os(macOS)
import Foundation
import Security

/// One connection handles one operation. Both sides are compiled with these same definitions.
/// Handshake completes before the app authorizes and sends any payload to the service.
@objc(LifeOSNetworkRequesting)
protocol NetworkRequesting {
    func handshake()
    func performRequest(_ packet: Data)
}

@objc(LifeOSNetworkReceiving)
protocol NetworkReceiving {
    func receiveEvent(_ packet: Data)
}

enum NetworkPacket: Sendable, Codable {
    case ready
    case data(Data)
    case failure(ModelError)
    case complete
}

enum NetworkPeer {
    static let app = "dev.airanluo.LifeOS"
    static let service = "dev.airanluo.LifeOS.Network"
    static let bundlePath = "Contents/XPCServices/LifeOSNetwork.xpc"

    /// A development build has no Team ID. Use the designated requirement of the actual
    /// peer in this bundle, including the ad-hoc code hash when signed for local development.
    static func requirement(at url: URL, identifier: String) throws -> String {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        guard Bundle(url: url)?.bundleIdentifier == identifier,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text
        else { throw ModelError(.unavailable) }
        return text as String
    }
}
#endif
