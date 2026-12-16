import Foundation

/// What a frame failed on, named the way `spec/vectors/` names it.
///
/// The tokens are the vectors' own error strings, so a test can assert the *reason* a
/// frame was refused rather than only that it was. Several cases that read as one idea
/// are kept apart -- the four personalization tokens especially -- because the vectors
/// pin which failure is reported first when a value breaks more than one rule.
public enum WireErrorKind: String, Sendable {
    case short
    case signature
    case legacySignature = "legacy_signature"
    case version
    case reserved
    case kind

    /// A frame payload that does not parse: the vectors call every such case "payload".
    case payload

    /// A DATA plaintext whose bound flags byte disagrees with the envelope.
    case flagsMismatch = "flags_mismatch"

    /// Metadata that section 8 refuses. On a request this is 482, pair intact.
    case metadata

    // The personalization tokens of `vectors/personalization.json`.
    case personalizationPrefix = "prefix"
    case personalizationRandomness = "randomness"
    case personalizationTooLarge = "too_large"
    case personalizationControl = "control"

    /// A discovery document this build cannot read.
    case discovery

    /// A client token of the wrong size or encoding.
    case token
}

/// A frame this build will not accept, and why.
public struct WireError: Error, CustomStringConvertible, Equatable, Sendable {
    public let kind: WireErrorKind
    public let message: String

    public init(_ kind: WireErrorKind, _ message: String) {
        self.kind = kind
        self.message = message
    }

    /// The vectors' token for this failure. Tests assert on it.
    public var token: String { kind.rawValue }

    public var description: String { "\(token): \(message)" }
}

/// Section 2: 0 standard MTE, 1 MKE. Connections require MKE.
public enum MteType: UInt8, Sendable, CaseIterable {
    case mte = 0
    case mke = 1
}

/// The frame kinds of section 1.
///
/// Only assigned values parse. 11...199 are unassigned, 200...254 are experimental and
/// "never appear on a public relay", 255 is reserved -- all of them are rejected rather
/// than ignored, because a reader that skips an unknown kind on a stream has no way to
/// know whether the codec operation count moved.
public enum Kind: UInt8, Sendable, CaseIterable {
    case request = 0
    case response = 1
    case data = 2
    case error = 3
    case open = 4
    case openAck = 5
    case close = 6
    case ping = 7
    case pong = 8
    case goaway = 9
    case rekeyRequest = 10
}

/// The 12 byte prefix that begins every frame on every transport.
///
/// `spec/frame-v2.md` section 1:
/// ```
/// Offset  Size  Field
/// 0       3     Signature: 0x89 0x4D 0x54
/// 3       1     Version: 2. 0 is forbidden.
/// 4       1     Kind
/// 5       1     Flags: bit0 END, bit1 MORE, bit2 TEXT, bit3 HALF; bits 4..7 reserved
/// 6       2     Reserved, must be 0
/// 8       4     Length, uint32 big endian: payload bytes that follow this prefix
/// ```
///
/// Bytes are `[UInt8]` throughout this module rather than `Data`. A `Data` slice keeps
/// its parent's indices, so `slice[0]` traps on a sliced buffer -- a trap that shows up
/// only once a frame arrives split across reads, which is exactly when a codec is hardest
/// to debug. Arrays reindex from zero and the whole class of bug disappears.
public struct Envelope: Equatable, Sendable {

    public static let size = 12
    public static let version: UInt8 = 2
    public static let maxLength: UInt32 = .max

    public static let signature: [UInt8] = [0x89, 0x4D, 0x54]

    /// The frame version 1 prefix, `MTE`. Recognised forever, never accepted.
    public static let legacySignature: [UInt8] = [0x4D, 0x54, 0x45]

    public static let flagEnd: UInt8 = 1 << 0
    public static let flagMore: UInt8 = 1 << 1
    public static let flagText: UInt8 = 1 << 2
    public static let flagHalf: UInt8 = 1 << 3
    public static let reservedFlagMask: UInt8 = 0xF0

    public let kind: Kind
    public let flags: UInt8
    public let length: UInt32

    public init(kind: Kind, flags: UInt8 = 0, length: UInt32) {
        precondition(flags & Envelope.reservedFlagMask == 0, "reserved flag bit set")
        self.kind = kind
        self.flags = flags
        self.length = length
    }

    public var isEnd: Bool { flags & Envelope.flagEnd != 0 }
    public var isMore: Bool { flags & Envelope.flagMore != 0 }
    public var isText: Bool { flags & Envelope.flagText != 0 }
    public var isHalf: Bool { flags & Envelope.flagHalf != 0 }

    /// Writes this prefix. The payload is the caller's to append.
    public var bytes: [UInt8] {
        var out = [UInt8](repeating: 0, count: Envelope.size)
        out[0] = Envelope.signature[0]
        out[1] = Envelope.signature[1]
        out[2] = Envelope.signature[2]
        out[3] = Envelope.version
        out[4] = kind.rawValue
        out[5] = flags
        // bytes 6 and 7 stay zero
        out[8] = UInt8(truncatingIfNeeded: length >> 24)
        out[9] = UInt8(truncatingIfNeeded: length >> 16)
        out[10] = UInt8(truncatingIfNeeded: length >> 8)
        out[11] = UInt8(truncatingIfNeeded: length)
        return out
    }

    /// Reads the prefix from `src` at `offset`.
    ///
    /// The order of these checks is normative, not stylistic. Section 1 requires
    /// signature, then version, then reserved bits, then kind, then length, and says so
    /// because a frame version 1 frame has a different byte at offset 3: check the kind
    /// first and you interpret a v1 length as a v2 kind and report the wrong failure for
    /// the one case that has a prescribed answer (478, with the minimum SDK versions).
    public static func read(_ src: [UInt8], at offset: Int = 0) throws -> Envelope {
        guard src.count - offset >= size else {
            throw WireError(.short, "need \(size) bytes")
        }

        if !matches(src, offset, signature) {
            if matches(src, offset, legacySignature) {
                throw WireError(
                    .legacySignature,
                    "frame version 1 prefix; this build speaks frame version \(version)"
                )
            }
            throw WireError(.signature, "not an MTE Relay frame")
        }

        let declaredVersion = src[offset + 3]
        guard declaredVersion == version else {
            throw WireError(.version, "frame version \(declaredVersion) is not supported")
        }

        let flags = src[offset + 5]
        guard flags & reservedFlagMask == 0 else {
            throw WireError(.reserved, "reserved flag bit set")
        }
        guard src[offset + 6] == 0, src[offset + 7] == 0 else {
            throw WireError(.reserved, "reserved byte is nonzero")
        }

        let kindByte = src[offset + 4]
        guard let kind = Kind(rawValue: kindByte) else {
            throw WireError(.kind, "unknown kind \(kindByte)")
        }

        let length = (UInt32(src[offset + 8]) << 24)
            | (UInt32(src[offset + 9]) << 16)
            | (UInt32(src[offset + 10]) << 8)
            | UInt32(src[offset + 11])

        return Envelope(kind: kind, flags: flags, length: length)
    }

    private static func matches(_ src: [UInt8], _ offset: Int, _ other: [UInt8]) -> Bool {
        guard src.count - offset >= other.count else { return false }
        for i in other.indices where src[offset + i] != other[i] { return false }
        return true
    }
}
