import Foundation

/// The personalization grammar of section 11.
///
/// ```
/// personalization = "mte-relay/" version "/" transport "/" randomness [ "/" host ]
/// version         = the frame version in decimal, derived from the envelope
/// transport       = "http" | "ws" | "tcp"
/// randomness      = 22 or more characters of [A-Za-z0-9_-], client chosen
/// host            = the relay origin host as the client sees it
/// ```
///
/// One grammar on every platform, because "two implementations that agree only on the
/// prefix will disagree on everything else". The server rejects a prefix that does not
/// match the negotiated version and the transport it arrived on, and checks **both**
/// strings of a pair, since the server's encoder takes the client's decoder string.
public enum Personalization {

    public static let maxBytes = 1024
    public static let randomnessMin = 22

    public enum Transport: String, Sendable, CaseIterable {
        case http
        case ws
        case tcp

        /// Includes the trailing slash: `mte-relay/2/ws/`.
        public var prefix: String { "mte-relay/\(Metadata.frameVersion)/\(rawValue)/" }
    }

    /// The base64url alphabet the grammar names.
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")

    /// Mints a string for `transport`, optionally naming `host`.
    ///
    /// The result always satisfies ``validate(_:transport:)`` for its own transport and
    /// fails it for the other two. That round trip is the property the prefix exists for,
    /// and the one a generator can get wrong without any single vector catching it.
    public static func mint(
        transport: Transport,
        host: String? = nil,
        randomnessCount: Int = 32
    ) throws -> String {
        precondition(randomnessCount >= randomnessMin, "randomness under the floor")

        var s = transport.prefix
        // Drawn from a CSPRNG: this string seeds the peer's DRBG.
        for byte in Entropy.bytes(randomnessCount) {
            s.append(alphabet[Int(byte) % alphabet.count])
        }
        if let host { s += "/" + host }

        // A host long enough to push the string over the cap is the caller's, not ours to
        // silently truncate: truncation by UTF-16 units is one of the two defects this
        // grammar exists to close.
        guard utf8Len(s) <= maxBytes else {
            throw WireError(.personalizationTooLarge, "minted string is \(utf8Len(s)) bytes, over \(maxBytes)")
        }
        return s
    }

    /// Validates `value` as offered on `transport`.
    ///
    /// The order of these checks is pinned by the vectors, not chosen: a case names the
    /// first failure and not every failure, so a reordering changes the reported reason
    /// for strings that break more than one rule. Cap, then prefix, then randomness, then
    /// control characters.
    public static func validate(_ value: String, transport: Transport) throws {
        // 1. The cap, in UTF-8 bytes. Never UTF-16 code units: the vectors carry two
        //    strings of 538 code units and 1038 bytes precisely to catch a length check
        //    that counts the wrong unit, which is the second defect closed here.
        guard utf8Len(value) <= maxBytes else {
            throw WireError(.personalizationTooLarge, "\(utf8Len(value)) bytes, over \(maxBytes)")
        }

        // 2. The prefix for *this* transport. "mte-relay/2/wss/" must not match ws, which
        //    is why the prefix carries its trailing slash.
        guard value.hasPrefix(transport.prefix) else {
            throw WireError(.personalizationPrefix, "does not begin with \"\(transport.prefix)\"")
        }

        // 3. The randomness floor, measured on the randomness **segment alone**, which
        //    ends at the first slash after the prefix. Measuring the whole string is the
        //    defect both earlier implementations shipped: it lets one random character
        //    pass behind a long host.
        let rest = value.dropFirst(transport.prefix.count)
        let randomness = rest.prefix(while: { $0 != "/" })
        // Measured in bytes, and the alphabet is not checked. The grammar says 22
        // characters of [A-Za-z0-9_-]; both shipped implementations count bytes and check
        // no alphabet, so eleven two-byte characters clear the floor. The vectors pin that
        // behaviour rather than the grammar, and they are normative.
        // `personalization.json` carries it as a known gap: closing it is a coordinated
        // change on every implementation at once, not a unilateral strictness we would
        // fail to pair over.
        guard utf8Len(String(randomness)) >= randomnessMin else {
            throw WireError(
                .personalizationRandomness,
                "randomness segment is \(utf8Len(String(randomness))) bytes, under \(randomnessMin)"
            )
        }

        // 4. Control characters anywhere in the string: under 0x20, or 0x7f.
        for scalar in value.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            throw WireError(
                .personalizationControl,
                String(format: "control character U+%04X", scalar.value)
            )
        }
    }

    private static func utf8Len(_ s: String) -> Int { s.utf8.count }
}
