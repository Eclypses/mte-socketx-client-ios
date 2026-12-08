import Foundation
import Security

/// The test PKI from scripts/make_mtls_fixtures.sh, read with Security directly rather than the library's own path.
enum MtlsFixtures {

    static let password = "mte-test"

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func data(_ name: String) throws -> Data {
        guard let folder = Bundle.module.url(forResource: "mtls", withExtension: nil) else {
            throw Failure(description: "the mtls fixtures are not in the test bundle")
        }
        return try Data(contentsOf: folder.appendingPathComponent(name))
    }

    /// The identity in a fixture PKCS#12 and its leaf certificate's DER.
    static func identity(_ name: String) throws -> (identity: SecIdentity, leaf: Data) {
        var items: CFArray?
        let status = SecPKCS12Import(try data(name) as CFData, [kSecImportExportPassphrase as String: password] as CFDictionary, &items)
        guard status == errSecSuccess, let entry = (items as? [[String: Any]])?.first,
              let found = entry[kSecImportItemIdentity as String] else {
            throw Failure(description: "\(name): SecPKCS12Import returned \(status)")
        }
        let identity = found as! SecIdentity
        return (identity, try leaf(of: identity))
    }

    static func leaf(of identity: SecIdentity) throws -> Data {
        try SecCertificateCopyData(certificate(of: identity)) as Data
    }

    static func certificate(of identity: SecIdentity) throws -> SecCertificate {
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else {
            throw Failure(description: "the identity has no certificate")
        }
        return certificate
    }

    static func ca() throws -> SecCertificate {
        guard let ca = SecCertificateCreateWithData(nil, try data("ca.der") as CFData) else {
            throw Failure(description: "ca.der is not a certificate")
        }
        return ca
    }

    /// When the fixture server certificate expires.
    static func serverNotAfter() throws -> Date {
        let text = String(decoding: try data("server.notAfter"), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let seconds = TimeInterval(text) else { throw Failure(description: "server.notAfter holds \(text)") }
        return Date(timeIntervalSince1970: seconds)
    }
}
