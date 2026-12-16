import Foundation

/// The ERROR payload of section 5: `uint16 code` then canonical JSON.
///
/// ```
/// {"reason":"<registry token>","message":"...","cause":{"code":N,"hop":N,"reason":"..."}}
/// ```
///
/// **It is not encoded.** The operation count rule names REQUEST, RESPONSE, DATA with a
/// length above zero, and encoded OPEN/OPEN_ACK -- "and nothing else". A relay that
/// refuses a frame usually cannot run a codec operation on the pair anyway, so an encoded
/// error would be unreadable exactly when it matters most.
///
/// On HTTP this payload is the body of every relay-generated response, `code` equals the
/// HTTP status, and the same code and reason repeat in the `X-MTE-Relay-Error` header so
/// a proxy that strips one does not hide the other. A body under a relay status that is
/// not a valid ERROR frame is a replaced page -- a captive portal, a WAF block -- and
/// section 5 is explicit that it is a transport error and never application data,
/// whatever the status or content type says.
public struct ErrorFrame: Equatable, Sendable {

    public static let maxMessageBytes = 4096

    /// The error that came first: a downstream relay's on a MAR hop (`hop` 2), or with
    /// `hop` 0 this relay's own earlier error that a later one replaced -- a 481 that a
    /// failed drain turned into 477 `eof_before_end`.
    ///
    /// A receiver acts on the **outer** code and reason alone. The cause is for the log.
    public struct Cause: Equatable, Sendable {
        public let code: Int
        public let hop: Int
        public let reason: String

        public init(code: Int, hop: Int, reason: String) {
            self.code = code
            self.hop = hop
            self.reason = reason
        }
    }

    public let code: Int
    public let reason: String
    public let message: String
    public let cause: Cause?

    public init(code: Int, reason: String, message: String = "", cause: Cause? = nil) {
        self.code = code
        self.reason = reason
        self.message = message
        self.cause = cause
    }

    /// The registry action for this error. Keyed on the reason, never the code alone.
    public var action: RelayAction { RelayRegistry.action(code: code, reason: reason) }

    public var relayError: RelayError {
        RelayError(code: code, reason: reason, message: message)
    }

    public var bytes: [UInt8] {
        var members: [String: JsonValue] = ["reason": .string(reason)]
        if !message.isEmpty { members["message"] = .string(message) }
        if let cause {
            members["cause"] = .object(JsonObject([
                "code": .number(String(cause.code)),
                "hop": .number(String(cause.hop)),
                "reason": .string(cause.reason),
            ]))
        }
        let json = Array(Json.canonical(JsonObject(members)).utf8)
        var out = [UInt8]()
        out.reserveCapacity(2 + json.count)
        out.append(UInt8(truncatingIfNeeded: code >> 8))
        out.append(UInt8(truncatingIfNeeded: code))
        out.append(contentsOf: json)
        return out
    }

    public static func read(_ p: [UInt8]) throws -> ErrorFrame {
        guard p.count >= 2 else {
            throw WireError(.payload, "error payload is \(p.count) bytes")
        }
        let code = Int(p[0]) << 8 | Int(p[1])
        let text = String(decoding: p[2...], as: UTF8.self)

        let obj: JsonObject
        do {
            // Json.parseObject refuses duplicate keys at any level, which the vectors
            // require: two "reason" members would otherwise let a writer show one reason
            // to a strict parser and another to a lenient one.
            obj = try Json.parseObject(text)
        } catch let e as WireError {
            throw WireError(.payload, "error json: \(e.message)")
        }

        guard let reason = obj["reason"]?.stringValue else {
            throw WireError(.payload, "error json has no \"reason\" string")
        }
        // The shape, not the membership. A receiver accepts a reason newer than its own
        // registry copy and falls back to the code's default action; refusing it would
        // make every new reason a breaking change for every shipped client.
        guard RelayError.isReasonToken(reason) else {
            throw WireError(.payload, "\"\(reason)\" is not a registry reason token")
        }

        var message = ""
        if let m = obj["message"] {
            if case .null = m {
                message = ""
            } else if let s = m.stringValue {
                message = s
            } else {
                throw WireError(.payload, "\"message\" is not a string")
            }
        }
        guard message.utf8.count <= maxMessageBytes else {
            throw WireError(.payload, "\"message\" over \(maxMessageBytes) bytes")
        }

        var cause: Cause?
        if let c = obj["cause"]?.objectValue {
            guard let causeReason = c["reason"]?.stringValue else {
                throw WireError(.payload, "\"cause\" has no \"reason\"")
            }
            guard RelayError.isReasonToken(causeReason) else {
                throw WireError(.payload, "cause reason \"\(causeReason)\" is not a token")
            }
            guard let rawCode = c["code"]?.numberText, let causeCode = Int(rawCode) else {
                throw WireError(.payload, "\"cause\" has no integer \"code\"")
            }
            guard (0...0xFFFF).contains(causeCode) else {
                throw WireError(.payload, "cause code \(causeCode) out of range")
            }
            let hop = c["hop"]?.numberText.flatMap(Int.init) ?? 0
            cause = Cause(code: causeCode, hop: hop, reason: causeReason)
        }

        // Unknown members are ignored rather than refused: the object is the protocol's
        // extension point on this frame as on every other.
        return ErrorFrame(code: code, reason: reason, message: message, cause: cause)
    }
}
