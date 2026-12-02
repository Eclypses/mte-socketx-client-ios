import Foundation
import Security

/// The client certificate and key a `SocketXClient` presents when the relay asks for one.
///
/// Build it from PKCS#12 data, from a keychain identity by label, or from a `SecIdentity` you already hold. It is
/// presented on every connection the client opens (discovery and the WebSocket upgrade), only when the relay sends
/// a certificate request, so the same client still works against a relay that does not ask.
public struct SocketXClientIdentity: @unchecked Sendable, Equatable {

    enum Source {
        case pkcs12(SecIdentity, intermediates: [SecCertificate], leaf: Data)
        case keychain(label: String, accessGroup: String?)
        case identity(SecIdentity, certificates: [SecCertificate])
    }

    let source: Source

    /// Reads PKCS#12 data now. Intermediates in the file are sent after the leaf; the self signed root is not.
    ///
    /// Throws `SocketXError.invalidConfiguration` when the password is wrong, the data cannot be read (older iOS
    /// versions may not read PBES2, AES or a SHA256 MAC; the message gives an export command that every version
    /// reads), or it holds no private key.
    public static func pkcs12(_ data: Data, password: String) throws -> SocketXClientIdentity {
        let read = try PKCS12.read(data, password: password)
        return SocketXClientIdentity(source: .pkcs12(read.identity, intermediates: read.intermediates, leaf: read.leaf))
    }

    /// A `kSecClassIdentity` item by its `kSecAttrLabel`, in the app's own keychain access groups.
    ///
    /// It is read again for every connect, so a renewed certificate stored under the same label needs no call. A
    /// connect whose identity cannot be read (no such item, or the device is locked and the item is readable only
    /// while unlocked) fails with `SocketXError.clientIdentityUnavailable` and sends nothing. Identities installed by a
    /// configuration profile are in Apple's access group and are not readable here.
    public static func keychain(label: String, accessGroup: String? = nil) -> SocketXClientIdentity {
        SocketXClientIdentity(source: .keychain(label: label, accessGroup: accessGroup))
    }

    /// An identity you already hold. `certificates` are the intermediates sent after its leaf, leaf excluded.
    public static func identity(_ identity: SecIdentity, certificates: [SecCertificate] = []) -> SocketXClientIdentity {
        SocketXClientIdentity(source: .identity(identity, certificates: certificates))
    }

    /// PKCS#12 identities are equal when their leaf certificates are; keychain ones by label and access group.
    public static func == (lhs: SocketXClientIdentity, rhs: SocketXClientIdentity) -> Bool {
        switch (lhs.source, rhs.source) {
        case let (.pkcs12(_, _, a), .pkcs12(_, _, b)): return a == b
        case let (.keychain(l1, g1), .keychain(l2, g2)): return l1 == l2 && g1 == g2
        case let (.identity(a, _), .identity(b, _)): return CFEqual(a, b)
        default: return false
        }
    }

    /// Loads the identity for one connect. Throws `SocketXError.clientIdentityUnavailable`.
    func resolve() throws -> ResolvedClientIdentity {
        switch source {
        case let .pkcs12(identity, intermediates, _):
            return ResolvedClientIdentity(identity: identity, certificates: intermediates)
        case let .identity(identity, certificates):
            guard Self.leafCertificate(of: identity) != nil else {
                throw Self.unavailable("SecIdentity", "the SecIdentity has no certificate")
            }
            return ResolvedClientIdentity(identity: identity, certificates: certificates)
        case let .keychain(label, accessGroup):
            var query: [String: Any] = [
                kSecClass as String: kSecClassIdentity,
                kSecAttrLabel as String: label,
                kSecReturnRef as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            guard status == errSecSuccess else {
                throw Self.unavailable(label, Self.keychainStatus(status))
            }
            guard let result, CFGetTypeID(result) == SecIdentityGetTypeID() else {
                throw Self.unavailable(label, "the keychain item is not an identity")
            }
            let identity = result as! SecIdentity
            guard Self.leafCertificate(of: identity) != nil else {
                throw Self.unavailable(label, "the keychain identity has no certificate")
            }
            return ResolvedClientIdentity(identity: identity, certificates: [])
        }
    }

    private static func unavailable(_ label: String, _ detail: String) -> SocketXError {
        .clientIdentityUnavailable("The client identity \(label) could not be loaded: \(detail).")
    }

    static func leafCertificate(of identity: SecIdentity) -> SecCertificate? {
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess else { return nil }
        return certificate
    }

    static func keychainStatus(_ status: OSStatus) -> String {
        switch status {
        case errSecItemNotFound: return "no keychain identity has that label (errSecItemNotFound)"
        case errSecInteractionNotAllowed:
            return "the keychain is locked and the item is readable only while the device is unlocked (errSecInteractionNotAllowed)"
        case errSecMissingEntitlement:
            return "the app has no keychain entitlement for this access group (errSecMissingEntitlement)"
        default: return PKCS12.statusText(status)
        }
    }
}
