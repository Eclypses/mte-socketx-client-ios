import Foundation

/// The REQUEST payload, section 2.
///
/// ```
/// Offset  Size  Field
/// 0       1     MTE type: 0 standard MTE, 1 MKE. Connections require 1.
/// 1       1     Method byte: 0..8 for GET..CONNECT; 255 defers to metadata "method"
/// 2       16    Pair id, binary. All zero on a connection.
/// 18      2     Client token length: 40 on HTTP, 0 on a connection.
/// 20      var   Client token
/// var     4     Metadata length, uint32
/// var     var   Encoded metadata. The payload ends exactly here.
/// ```
///
/// One layout for every transport, so a reader never needs to know the transport to
/// parse it: a connection request keeps the id fields and zeroes them.
public struct RequestFrame: Equatable, Sendable {

    public static let pairIdSize = 16
    public static let tokenSize = 40

    /// The metadata `method` string is authoritative when the byte is this.
    public static let methodExtended: UInt8 = 255

    public let mteType: MteType
    /// 0...8, or ``methodExtended`` when the metadata `method` string is authoritative.
    public let methodByte: UInt8
    public let pairId: [UInt8]
    public let token: [UInt8]
    public let metadata: [UInt8]

    public init(mteType: MteType, methodByte: UInt8, pairId: [UInt8], token: [UInt8], metadata: [UInt8]) {
        self.mteType = mteType
        self.methodByte = methodByte
        self.pairId = pairId
        self.token = token
        self.metadata = metadata
    }

    /// True when this opens a connection: zeroed pair id and no token.
    public var isConnection: Bool {
        token.isEmpty && pairId.allSatisfy { $0 == 0 }
    }

    public var bytes: [UInt8] {
        precondition(pairId.count == RequestFrame.pairIdSize, "pair id must be \(RequestFrame.pairIdSize) bytes")
        precondition(!metadata.isEmpty, "metadata must not be empty")

        var out = [UInt8]()
        out.reserveCapacity(20 + token.count + 4 + metadata.count)
        out.append(mteType.rawValue)
        out.append(methodByte)
        out.append(contentsOf: pairId)
        out.append(UInt8(truncatingIfNeeded: token.count >> 8))
        out.append(UInt8(truncatingIfNeeded: token.count))
        out.append(contentsOf: token)
        let n = UInt32(metadata.count)
        out.append(UInt8(truncatingIfNeeded: n >> 24))
        out.append(UInt8(truncatingIfNeeded: n >> 16))
        out.append(UInt8(truncatingIfNeeded: n >> 8))
        out.append(UInt8(truncatingIfNeeded: n))
        out.append(contentsOf: metadata)
        return out
    }

    public static func read(_ p: [UInt8]) throws -> RequestFrame {
        guard p.count >= 20 else { throw WireError(.payload, "request under 20 bytes") }

        guard let mteType = MteType(rawValue: p[0]) else {
            throw WireError(.payload, "unknown MTE type \(p[0])")
        }

        let method = p[1]
        guard (0...8).contains(method) || method == methodExtended else {
            // Section 2: "Any other value MUST be rejected before any decoder is
            // touched." Rejecting late would cost a codec operation on a frame that was
            // never going to be delivered, and the counts never recover.
            throw WireError(.payload, "method byte \(method)")
        }

        let pairId = Array(p[2..<(2 + pairIdSize)])
        let tokenLen = Int(p[18]) << 8 | Int(p[19])
        guard tokenLen == tokenSize || tokenLen == 0 else {
            // "40 on HTTP, 0 on a connection" -- no other value parses.
            throw WireError(.payload, "token length \(tokenLen)")
        }
        guard p.count >= 20 + tokenLen + 4 else {
            throw WireError(.payload, "truncated before metadata length")
        }
        let token = Array(p[20..<(20 + tokenLen)])

        var i = 20 + tokenLen
        let metaLen = (UInt32(p[i]) << 24) | (UInt32(p[i + 1]) << 16)
            | (UInt32(p[i + 2]) << 8) | UInt32(p[i + 3])
        i += 4

        guard metaLen != 0 else { throw WireError(.payload, "empty metadata") }
        // "The payload ends exactly here": short is truncation, long is a trailing byte
        // an on-path party appended. Both are the same refusal.
        guard UInt32(p.count - i) == metaLen else {
            throw WireError(.payload, "metadata length \(metaLen) but \(p.count - i) bytes remain")
        }
        return RequestFrame(
            mteType: mteType,
            methodByte: method,
            pairId: pairId,
            token: token,
            metadata: Array(p[i...])
        )
    }
}

/// The RESPONSE payload, section 3.
///
/// ```
/// Offset  Size  Field
/// 0       2     Status, uint16, 100 to 599
/// 2       4     Metadata length, uint32
/// 6       var   Encoded metadata
/// ```
///
/// No identifiers: a response is answered on the pair that asked.
public struct ResponseFrame: Equatable, Sendable {

    public let status: Int
    public let metadata: [UInt8]

    public init(status: Int, metadata: [UInt8]) {
        self.status = status
        self.metadata = metadata
    }

    public var bytes: [UInt8] {
        precondition((100...599).contains(status), "status \(status) out of range")
        precondition(!metadata.isEmpty, "metadata must not be empty")

        var out = [UInt8]()
        out.reserveCapacity(6 + metadata.count)
        out.append(UInt8(truncatingIfNeeded: status >> 8))
        out.append(UInt8(truncatingIfNeeded: status))
        let n = UInt32(metadata.count)
        out.append(UInt8(truncatingIfNeeded: n >> 24))
        out.append(UInt8(truncatingIfNeeded: n >> 16))
        out.append(UInt8(truncatingIfNeeded: n >> 8))
        out.append(UInt8(truncatingIfNeeded: n))
        out.append(contentsOf: metadata)
        return out
    }

    public static func read(_ p: [UInt8]) throws -> ResponseFrame {
        guard p.count >= 6 else { throw WireError(.payload, "response under 6 bytes") }
        let status = Int(p[0]) << 8 | Int(p[1])
        guard (100...599).contains(status) else { throw WireError(.payload, "status \(status)") }
        let metaLen = (UInt32(p[2]) << 24) | (UInt32(p[3]) << 16)
            | (UInt32(p[4]) << 8) | UInt32(p[5])
        guard metaLen != 0 else { throw WireError(.payload, "empty metadata") }
        guard UInt32(p.count - 6) == metaLen else {
            throw WireError(.payload, "metadata length \(metaLen) but \(p.count - 6) bytes remain")
        }
        return ResponseFrame(status: status, metadata: Array(p[6...]))
    }
}

/// The DATA plaintext binding, section 4.
///
/// The plaintext handed to `Encode` is one byte equal to the frame's flags byte, followed
/// by the application bytes. The receiver strips it and compares it to the envelope's
/// flags; a mismatch is 483 on HTTP and fatal on a connection.
///
/// That binding is the whole point: it puts END, MORE, TEXT and HALF inside the
/// ciphertext, so an on-path party cannot flip a truncation into a clean completion or an
/// empty text message into an empty binary one.
public enum DataPlaintext {

    /// Builds the plaintext to encode: flags byte, then the application bytes.
    public static func build(flags: UInt8, app: [UInt8]) -> [UInt8] {
        precondition(flags & Envelope.reservedFlagMask == 0, "reserved flag bit set")
        var out = [UInt8]()
        out.reserveCapacity(1 + app.count)
        out.append(flags)
        out.append(contentsOf: app)
        return out
    }

    /// Strips and verifies the leading flags byte against `envelopeFlags`.
    ///
    /// Never call this for a length 0 DATA: section 4 says no operation was performed, so
    /// there is no plaintext and the flags byte is bound into nothing. Such a frame must
    /// carry no flags at all, which the envelope reader checks.
    public static func split(_ plaintext: [UInt8], envelopeFlags: UInt8) throws -> [UInt8] {
        guard let bound = plaintext.first else {
            throw WireError(.payload, "DATA plaintext carries no flags byte")
        }
        guard bound == envelopeFlags else {
            throw WireError(
                .flagsMismatch,
                "flags byte \(bound) does not match envelope \(envelopeFlags)"
            )
        }
        return Array(plaintext.dropFirst())
    }
}
