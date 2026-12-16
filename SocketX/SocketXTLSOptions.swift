import Foundation
import Security

/// TLS settings for a `SocketXClient` built with `init(configuration:tls:)`.
///
/// `clientIdentity` is presented when the relay asks for a client certificate; change it later with
/// `SocketXClient.setClientIdentity(_:)`. `trustedCertificates`, when set, are the only anchors trusted for the
/// relay's certificate, and the host name is checked against it too; nil or empty uses the system's trust. Trust is
/// fixed for the client's life.
public struct SocketXTLSOptions: @unchecked Sendable, Equatable {

    public var clientIdentity: SocketXClientIdentity?
    public var trustedCertificates: [SecCertificate]?

    public init(clientIdentity: SocketXClientIdentity? = nil, trustedCertificates: [SecCertificate]? = nil) {
        self.clientIdentity = clientIdentity
        self.trustedCertificates = trustedCertificates
    }

    /// Trusted certificates compare as sets of DER bytes, in any order; nil and empty are equal.
    public static func == (lhs: SocketXTLSOptions, rhs: SocketXTLSOptions) -> Bool {
        lhs.clientIdentity == rhs.clientIdentity && derSet(lhs.trustedCertificates) == derSet(rhs.trustedCertificates)
    }

    var anchors: [SecCertificate]? {
        guard let trustedCertificates, !trustedCertificates.isEmpty else { return nil }
        return trustedCertificates
    }

    static func derSet(_ certificates: [SecCertificate]?) -> Set<Data> {
        Set((certificates ?? []).map { SecCertificateCopyData($0) as Data })
    }
}
