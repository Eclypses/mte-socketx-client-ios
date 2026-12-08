import Foundation

/// The 40 byte client token of section 10.
///
/// ```
/// Offset  Size  Field
/// 0       16    Client id
/// 16      8     Issued at, unix seconds, big endian
/// 24      16    First 16 bytes of HMAC-SHA256 under the domain secret over
///               "mte-relay/token/2" followed by the first 24 bytes
/// ```
///
/// A client never mints one: the MAC needs the domain secret, which only the relay has.
/// The client receives a token from auth, carries it, reads its issued-at to refresh
/// before expiry, and derives the client id for `X-MTE-Relay-Route`.
///
/// The text form is base64url with no padding, exactly 54 characters, and is what the
/// auth, pair, keepalive and OPEN bodies carry. The REQUEST frame carries the raw 40 bytes
/// instead, which is why both forms live here.
public struct Token: Equatable, Sendable, CustomStringConvertible {

    public static let size = 40
    public static let textLength = 54

    /// The HMAC domain separation string. Here for the registry test; we never MAC.
    public static let domain = "mte-relay/token/2"

    public let raw: [UInt8]

    public init(_ raw: [UInt8]) throws {
        guard raw.count == Token.size else {
            throw WireError(.token, "token is \(raw.count) bytes, expected \(Token.size)")
        }
        self.raw = raw
    }

    /// The 16 byte client id.
    public var clientId: [UInt8] { Array(raw[0..<16]) }

    /// The client id as 32 lowercase hex, which is the form it takes in logs, store keys,
    /// `X-MTE-Relay-Route` and the WebSocket `?route=`.
    public var clientIdHex: String { clientId.map { String(format: "%02x", $0) }.joined() }

    /// Issued at, unix seconds.
    public var issuedAt: UInt64 {
        var v: UInt64 = 0
        for i in 16..<24 { v = (v << 8) | UInt64(raw[i]) }
        return v
    }

    /// The text form: base64url, no padding, 54 characters.
    public var text: String { Base64URL.encode(raw) }

    /// Whether this token should be refreshed now.
    ///
    /// Section 10: the client refreshes proactively before `tokenMaxAgeSeconds` by calling
    /// auth with its current token; the client id and the pool are preserved. Refreshing
    /// at `fraction` of the life rather than at expiry means a slow auth call does not
    /// strand the pool.
    ///
    /// Max age is checked at pair, keepalive and the initial OPEN, never on the data path
    /// -- which verifies the signature only -- and never on a rekey OPEN. So an expired
    /// token does not break requests in flight; it breaks the next pairing.
    public func needsRefresh(
        maxAgeSeconds: UInt64,
        now: UInt64 = UInt64(Date().timeIntervalSince1970),
        fraction: Double = 0.8
    ) -> Bool {
        guard now >= issuedAt else { return false }
        return Double(now - issuedAt) >= Double(maxAgeSeconds) * fraction
    }

    /// Never log a token: it is a bearer credential on the plain hop.
    public var description: String { "Token(clientId=\(clientIdHex), issuedAt=\(issuedAt))" }

    public static func parse(_ text: String) throws -> Token {
        guard text.count == textLength else {
            throw WireError(.token, "token text is \(text.count) characters, expected \(textLength)")
        }
        guard let bytes = Base64URL.decode(text) else {
            throw WireError(.token, "token is not base64url")
        }
        return try Token(bytes)
    }
}

/// The keepalive body of section 11: `{"clientId":"<token>","drop":["<pairId>",...]}`.
///
/// The server refreshes every pair of the client in one operation and deletes the listed
/// ones. That is the whole change from the previous generation, which sent every pair id
/// and cost two store calls per pair; this is O(1) on the server.
///
/// A client that still sends `pairIds` gets 200 and no effect -- silently, which is why
/// this builder exists rather than a hand written object at the call site.
public enum Keepalive {

    public static func body(token: Token, drop: [String] = []) -> String {
        var members: [String: JsonValue] = ["clientId": .string(token.text)]
        // Omitted when empty, matching the browser and TypeScript socket clients. The
        // server accepts either form -- its field is `json:"drop,omitempty"` and it reads
        // len() -- so this is consistency rather than correctness, and consistency across
        // implementations is the whole point of the refactor. `drop` is bounded by
        // maxPairsPerClient.
        if !drop.isEmpty {
            members["drop"] = .array(drop.map { .string($0) })
        }
        return Json.canonical(JsonObject(members))
    }
}

/// CLOSE, PING and PONG payloads, section 7.
///
/// CLOSE is `uint16 code` plus a UTF-8 reason of at most 123 bytes -- the WebSocket close
/// code, or 0 on TCP. PING and PONG are exactly 8 opaque bytes, echoed.
public enum Control {

    public static let pingSize = 8
    public static let maxCloseReasonBytes = 123

    public struct Close: Equatable, Sendable {
        public let code: Int
        public let reason: String

        public init(code: Int, reason: String) {
            self.code = code
            self.reason = reason
        }
    }

    public static func readClose(_ p: [UInt8]) throws -> Close {
        guard p.count >= 2 else { throw WireError(.payload, "close under 2 bytes") }
        let code = Int(p[0]) << 8 | Int(p[1])
        guard p.count - 2 <= maxCloseReasonBytes else {
            throw WireError(.payload, "close reason over \(maxCloseReasonBytes) bytes")
        }
        return Close(code: code, reason: String(decoding: p[2...], as: UTF8.self))
    }

    public static func writeClose(code: Int, reason: String) throws -> [UInt8] {
        let r = Array(reason.utf8)
        guard r.count <= maxCloseReasonBytes else {
            throw WireError(.payload, "close reason over \(maxCloseReasonBytes) bytes")
        }
        var out = [UInt8]()
        out.reserveCapacity(2 + r.count)
        out.append(UInt8(truncatingIfNeeded: code >> 8))
        out.append(UInt8(truncatingIfNeeded: code))
        out.append(contentsOf: r)
        return out
    }

    public static func readPing(_ p: [UInt8]) throws -> [UInt8] {
        guard p.count == pingSize else {
            throw WireError(.payload, "ping is \(p.count) bytes, expected \(pingSize)")
        }
        return p
    }

    /// The WebSocket close code for a relay error: `4000 + code - 400`, which puts
    /// 470..490 in 4070..4090, inside the RFC 6455 application range. A code outside
    /// 400...1399 would land outside that range, so it closes as 1011, internal error.
    public static func closeCode(forRelayCode code: Int) -> Int {
        (400...1399).contains(code) ? 4000 + code - 400 : 1011
    }
}
