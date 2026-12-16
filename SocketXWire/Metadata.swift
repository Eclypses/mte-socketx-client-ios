import Foundation

/// The metadata object of sections 8.1 to 8.3.
///
/// ``canonicalize(_:)`` takes whatever a caller wrote and returns the exact bytes that go
/// into one codec operation: validated against the member rules, stripped of what does
/// not travel, and written in canonical form.
///
/// It is one function rather than a builder because the output has to be byte exact and
/// there is only one correct answer for a given input. The vectors assert on that string.
public enum Metadata {

    public static let frameVersion = 2

    /// Header names a writer strips and a reader drops, section 8.2.
    ///
    /// These are hop by hop or are re-derived by the transport that carries the frame, so
    /// sending them would let a caller contradict the relay's own framing.
    public static let strippedHeaders: Set<String> = [
        "content-length",
        "transfer-encoding",
        "connection",
        "host",
        "keep-alive",
        "proxy-connection",
        "te",
        "trailer",
        "upgrade",
        "proxy-authenticate",
        "proxy-authorization",
    ]

    private static let maxHeaderNames = 256
    private static let maxValuesPerName = 64
    private static let maxValueBytes = 8 * 1024
    private static let maxHeaderNameBytes = 256
    private static let maxMethodBytes = 32
    private static let maxTargetBytes = 256

    /// RFC 9110 token: the characters a method name may use.
    private static let tokenChars = Set("!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")

    /// Header names are lowercase ASCII tokens on the wire, in both directions.
    private static let headerNameChars = Set("!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyz")

    /// Validates and canonicalizes `text`.
    ///
    /// - Throws: ``WireError`` of kind `.metadata` on anything section 8 refuses. On a
    ///   request that is 482 with the decoder state saved: the decoder already advanced to
    ///   produce this text, so the pair survives and only the message is refused.
    public static func canonicalize(_ text: String) throws -> String {
        Json.canonical(try validate(Json.parseObject(text)))
    }

    /// The same, returning the object, for callers that want to read a member.
    public static func validate(_ obj: JsonObject) throws -> JsonObject {
        var out = JsonObject()

        // `v` is required everywhere and is compared to the envelope version. It is
        // checked first because every other member is only meaningful under it.
        guard let v = obj["v"] else { throw WireError(.metadata, "\"v\" is required") }
        guard case .number(let vRaw) = v, v.isInteger else {
            throw WireError(.metadata, "\"v\" must be an integer")
        }
        guard vRaw == String(frameVersion) else {
            throw WireError(.metadata, "\"v\" is \(vRaw), expected \(frameVersion)")
        }
        out["v"] = v

        for (key, value) in obj.members {
            switch key {
            case "v":
                continue // already taken

            case "method":
                let s = try string(value, "method")
                guard utf8Len(s) <= maxMethodBytes, isToken(s) else {
                    throw WireError(.metadata, "\"method\" is not an RFC 9110 token")
                }
                out[key] = .string(s)

            case "status":
                let raw = try integer(value, "status")
                guard let code = Int(raw), (100...599).contains(code) else {
                    throw WireError(.metadata, "\"status\" \(raw) out of range")
                }
                out[key] = .number(raw)

            case "path":
                // The reader's rule, which is deliberately wider than the writer's: a
                // leading slash is tolerated here and never normalised away, and a
                // traversal passes through because `Path.toTarget` is what refuses it. A
                // writer calls `Path.write` before it gets here.
                let s = try string(value, "path")
                try Path.read(s)
                out[key] = .string(s)

            case "target":
                let s = try string(value, "target")
                guard utf8Len(s) <= maxTargetBytes else {
                    throw WireError(.metadata, "\"target\" over \(maxTargetBytes) bytes")
                }
                out[key] = .string(s)

            case "port":
                let raw = try integer(value, "port")
                guard let port = Int(raw), (1...65535).contains(port) else {
                    throw WireError(.metadata, "\"port\" \(raw) out of range")
                }
                out[key] = .number(raw)

            case "id":
                out[key] = .number(try integer(value, "id"))

            case "headers":
                if let h = try headers(value) { out[key] = h }

            default:
                if key.hasPrefix("x-") {
                    // Vendor members travel through unchanged, but still canonicalized:
                    // the bytes are part of one codec operation, so a nested object that
                    // kept its input order would make the same metadata encode two ways.
                    out[key] = value
                }
                // Experimental members (`_`) are ignored, and unknown members are dropped
                // rather than forwarded. A forwarded unknown member is a channel the
                // protocol does not describe and neither end validates.
            }
        }
        return out
    }

    /// Section 8.2. A value is a string, or an array of strings only when the name
    /// repeats. The array is what keeps every `set-cookie` through a MAR chain, which a
    /// flat map could not.
    ///
    /// Returns nil when the member should be omitted entirely: null, or empty after
    /// stripping. An empty `headers` object is not written.
    private static func headers(_ value: JsonValue) throws -> JsonValue? {
        if case .null = value { return nil }
        guard case .object(let obj) = value else {
            throw WireError(.metadata, "\"headers\" must be an object")
        }

        var out = JsonObject()
        for (name, v) in obj.members {
            guard utf8Len(name) <= maxHeaderNameBytes, isHeaderName(name) else {
                // Uppercase fails here too: the rule is lowercase ASCII tokens on the
                // wire in both directions, so `Accept` is refused rather than folded.
                throw WireError(.metadata, "header name \"\(name)\" is not a lowercase token")
            }
            if strippedHeaders.contains(name) { continue }

            switch v {
            case .string(let s):
                out[name] = .string(try headerValue(name, s))
            case .array(let items):
                guard !items.isEmpty else {
                    throw WireError(.metadata, "header \"\(name)\" has an empty array")
                }
                guard items.count <= maxValuesPerName else {
                    throw WireError(.metadata, "header \"\(name)\" over \(maxValuesPerName) values")
                }
                var values = [JsonValue]()
                for item in items {
                    guard case .string(let s) = item else {
                        throw WireError(.metadata, "header \"\(name)\" has a non string value")
                    }
                    values.append(.string(try headerValue(name, s)))
                }
                out[name] = .array(values)
            default:
                throw WireError(.metadata, "header \"\(name)\" must be a string or an array of strings")
            }
        }

        guard out.members.count <= maxHeaderNames else {
            throw WireError(.metadata, "over \(maxHeaderNames) header names")
        }
        return out.members.isEmpty ? nil : .object(out)
    }

    private static func headerValue(_ name: String, _ value: String) throws -> String {
        guard utf8Len(value) <= maxValueBytes else {
            throw WireError(.metadata, "header \"\(name)\" value over \(maxValueBytes) bytes")
        }
        // No CR, LF or NUL. A newline inside a value is header injection on any hop that
        // rebuilds an HTTP message from this object -- the base64 line break the vectors
        // trap is exactly that, arriving by accident rather than by attack.
        for scalar in value.unicodeScalars where scalar == "\r" || scalar == "\n" || scalar.value == 0 {
            throw WireError(.metadata, "header \"\(name)\" value contains CR, LF or NUL")
        }
        return value
    }

    private static func string(_ v: JsonValue, _ member: String) throws -> String {
        guard case .string(let s) = v else {
            throw WireError(.metadata, "\"\(member)\" must be a string")
        }
        return s
    }

    private static func integer(_ v: JsonValue, _ member: String) throws -> String {
        guard case .number(let raw) = v else {
            throw WireError(.metadata, "\"\(member)\" must be a number")
        }
        guard v.isInteger else {
            throw WireError(.metadata, "\"\(member)\" must be an integer")
        }
        return raw
    }

    private static func isToken(_ s: String) -> Bool {
        !s.isEmpty && s.allSatisfy { tokenChars.contains($0) }
    }

    private static func isHeaderName(_ s: String) -> Bool {
        !s.isEmpty && s.allSatisfy { headerNameChars.contains($0) }
    }

    static func utf8Len(_ s: String) -> Int { s.utf8.count }
}
