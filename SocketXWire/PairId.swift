import Foundation

/// A pair id: 16 random bytes with three spellings.
///
/// The three are not interchangeable and each is the only accepted form where it appears,
/// which is why this type exists rather than a String passed around:
///
///  - **raw** -- what the REQUEST frame carries, at offset 2 of its payload.
///  - ``text`` -- base64url **without padding**, what the pair request and the keepalive
///    `drop` list carry. Kyber public keys in the *same* JSON object are standard base64
///    **with** padding; mixing the two is silent on both sides until the decode fails.
///  - ``hex`` -- 32 lowercase hex, which is how the relay keys its own store, so it is
///    the spelling that appears in server logs.
///
/// The previous generation used 32 random alphanumeric characters here. Nothing decoded
/// it; it was an opaque string. Frame v2 puts it in the envelope at a fixed width, so it
/// is bytes now and the length is checked on both sides.
public struct PairId: Hashable, Sendable, CustomStringConvertible {

    public let raw: [UInt8]

    public init(_ raw: [UInt8]) throws {
        guard raw.count == RequestFrame.pairIdSize else {
            throw WireError(.payload, "pair id is \(raw.count) bytes, expected \(RequestFrame.pairIdSize)")
        }
        // The server rejects an all-zero id: it is the "no pair" sentinel an OPEN frame
        // carries, so accepting it as a real id would make the two indistinguishable.
        guard raw.contains(where: { $0 != 0 }) else {
            throw WireError(.payload, "pair id must not be all zero")
        }
        self.raw = raw
    }

    /// base64url, no padding. The wire form in every control-plane body.
    public var text: String { Base64URL.encode(raw) }

    /// 32 lowercase hex. The relay's own store key, and what its logs print.
    public var hex: String { raw.map { String(format: "%02x", $0) }.joined() }

    public var description: String { text }

    public static func random() -> PairId {
        var bytes = [UInt8](repeating: 0, count: RequestFrame.pairIdSize)
        repeat {
            bytes = Entropy.bytes(RequestFrame.pairIdSize)
        } while bytes.allSatisfy { $0 == 0 }
        // The invariants are satisfied by construction, so this cannot throw.
        return try! PairId(bytes)
    }

    /// Parses the base64url text form. Padding is tolerated on the way in.
    public static func parse(_ text: String) throws -> PairId {
        guard let bytes = Base64URL.decode(text) else {
            throw WireError(.payload, "pair id is not base64url")
        }
        return try PairId(bytes)
    }
}

/// base64url without padding, which several members of this protocol use and Foundation
/// does not provide. The standard alphabet appears in the same JSON objects (Kyber keys,
/// Kyber secrets), so the two are kept apart deliberately.
enum Base64URL {

    static func encode(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> [UInt8]? {
        var s = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        // Padding is tolerated on the way in and never emitted on the way out.
        while s.hasSuffix("=") { s.removeLast() }
        let remainder = s.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 { s += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: s) else { return nil }
        return [UInt8](data)
    }
}

/// Cryptographically secure bytes.
///
/// This material seeds a peer's DRBG -- personalization strings and pair ids -- so it
/// cannot come from a general-purpose random source. The previous generation on Android
/// used `Math.random()` here, which has no cryptographic guarantee at all.
enum Entropy {
    static func bytes(_ count: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &out)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with \(status)")
        return out
    }
}
