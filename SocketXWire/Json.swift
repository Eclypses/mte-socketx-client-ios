import Foundation

/// A JSON model, parser and canonical writer for frame version 2 metadata.
///
/// Hand written rather than delegated to `JSONSerialization`, for three reasons the
/// metadata vectors make concrete:
///
///  - **Duplicate keys must be rejected at any level.** Every mainstream parser accepts
///    them and keeps one, so a library turns `{"v":2,"v":2}` into valid input. The
///    vectors call that a trap and require a refusal.
///  - **Numbers must survive exactly.** `{"id":18446744073709551615}` is 2^64-1; parsing
///    it into an `Int` overflows and into a `Double` loses it. Numbers are kept as the
///    raw text they were written with, so canonical output is the input text and
///    "integers in plain decimal" is a check on that text.
///  - **Escaping is specified exactly.** Section 8.3: the quote, the backslash and
///    control characters only, using `\b \f \n \r \t` where they exist and otherwise
///    `\u00xx` with *lowercase* hex; no HTML escaping, no slash escaping.
///    `JSONSerialization` differs on all three and lets you choose none of them.
public indirect enum JsonValue: Equatable, Sendable {
    case string(String)
    /// The number as written. Never converted, so nothing is rounded or truncated.
    case number(String)
    case bool(Bool)
    case null
    case array([JsonValue])
    case object(JsonObject)

    /// Section 8.1 calls several members integers; this is that check, on the text.
    public var isInteger: Bool {
        guard case .number(let raw) = self else { return false }
        return !raw.isEmpty && !raw.contains(where: { $0 == "." || $0 == "e" || $0 == "E" })
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var numberText: String? {
        if case .number(let raw) = self { return raw }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var arrayValue: [JsonValue]? {
        if case .array(let items) = self { return items }
        return nil
    }

    public var objectValue: JsonObject? {
        if case .object(let o) = self { return o }
        return nil
    }
}

/// Key order is not kept: the canonical writer sorts at every level, so the only order
/// that ever reaches the wire is the sorted one.
public struct JsonObject: Equatable, Sendable {
    public private(set) var members: [String: JsonValue]

    public init(_ members: [String: JsonValue] = [:]) {
        self.members = members
    }

    public subscript(key: String) -> JsonValue? {
        get { members[key] }
        set { members[key] = newValue }
    }

    public var keys: Dictionary<String, JsonValue>.Keys { members.keys }
}

/// A strict JSON reader and the canonical writer of section 8.3.
public enum Json {

    /// Rejects what section 8.3 requires rejected: a duplicate key at any level, a top
    /// level that is not an object, and anything after the value. Whitespace around the
    /// whole document is allowed, which the vectors confirm.
    public static func parseObject(_ text: String) throws -> JsonObject {
        var p = Parser(text)
        p.skipWhitespace()
        let v = try p.value()
        p.skipWhitespace()
        guard p.atEnd else { throw WireError(.metadata, "trailing content after the object") }
        guard case .object(let o) = v else {
            throw WireError(.metadata, "top level is not an object")
        }
        return o
    }

    // MARK: - Writer

    /// Writes canonical form: keys sorted in byte order at every level, no insignificant
    /// whitespace, and the escaping of section 8.3 exactly.
    public static func canonical(_ value: JsonValue) -> String {
        var out = ""
        write(value, into: &out)
        return out
    }

    public static func canonical(_ object: JsonObject) -> String {
        canonical(.object(object))
    }

    private static func write(_ v: JsonValue, into out: inout String) {
        switch v {
        case .object(let o):
            out.append("{")
            // "Byte order", not the platform's string collation: sort the UTF-8 bytes.
            // For the ASCII member names in this protocol the two agree, but the rule is
            // about bytes, and Swift's `<` on String is Unicode canonical ordering -- a
            // difference that would only ever show up on someone else's data.
            var first = true
            for k in o.members.keys.sorted(by: lessByUTF8) {
                if !first { out.append(",") }
                first = false
                writeString(k, into: &out)
                out.append(":")
                write(o.members[k]!, into: &out)
            }
            out.append("}")
        case .array(let items):
            out.append("[")
            for (i, item) in items.enumerated() {
                if i > 0 { out.append(",") }
                write(item, into: &out)
            }
            out.append("]")
        case .string(let s):
            writeString(s, into: &out)
        case .number(let raw):
            out.append(raw)
        case .bool(let b):
            out.append(b ? "true" : "false")
        case .null:
            out.append("null")
        }
    }

    private static func writeString(_ s: String, into out: inout String) {
        out.append("\"")
        // Unicode scalars, not Characters: a Character is a grapheme cluster and could
        // carry a combining mark alongside the scalar being tested.
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out.append("\\\"")
            case "\\": out.append("\\\\")
            case "\u{08}": out.append("\\b")
            case "\u{0C}": out.append("\\f")
            case "\n": out.append("\\n")
            case "\r": out.append("\\r")
            case "\t": out.append("\\t")
            default:
                if scalar.value < 0x20 {
                    // Lowercase hex, and only for control characters. Not the slash, not
                    // < > &, and not non-ASCII text, which goes out as UTF-8.
                    out.append("\\u" + String(format: "%04x", scalar.value))
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out.append("\"")
    }

    private static func lessByUTF8(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8)
        let y = Array(b.utf8)
        for i in 0..<min(x.count, y.count) where x[i] != y[i] {
            return x[i] < y[i]
        }
        return x.count < y.count
    }

    // MARK: - Parser

    private struct Parser {
        private let s: [Character]
        private var i = 0

        init(_ text: String) { self.s = Array(text) }

        var atEnd: Bool { i >= s.count }

        mutating func skipWhitespace() {
            while i < s.count, s[i] == " " || s[i] == "\t" || s[i] == "\n" || s[i] == "\r" { i += 1 }
        }

        mutating func value() throws -> JsonValue {
            guard !atEnd else { throw WireError(.metadata, "unexpected end of input") }
            switch s[i] {
            case "{": return .object(try object())
            case "[": return .array(try array())
            case "\"": return .string(try stringLiteral())
            case "t": try literal("true"); return .bool(true)
            case "f": try literal("false"); return .bool(false)
            case "n": try literal("null"); return .null
            default: return try number()
            }
        }

        private mutating func literal(_ word: String) throws {
            let chars = Array(word)
            guard i + chars.count <= s.count, Array(s[i..<(i + chars.count)]) == chars else {
                throw WireError(.metadata, "bad literal")
            }
            i += chars.count
        }

        private mutating func object() throws -> JsonObject {
            try expect("{")
            var out = JsonObject()
            skipWhitespace()
            if peek() == "}" { i += 1; return out }
            while true {
                skipWhitespace()
                let key = try stringLiteral()
                // Section 8.3: duplicates are rejected "at any level". Keeping one, as
                // every library does, lets an on-path party append a second copy of a
                // member and change what the peer reads.
                guard out[key] == nil else {
                    throw WireError(.metadata, "duplicate key \"\(key)\"")
                }
                skipWhitespace()
                try expect(":")
                skipWhitespace()
                out[key] = try value()
                skipWhitespace()
                switch next() {
                case ",": continue
                case "}": return out
                default: throw WireError(.metadata, "expected , or }")
                }
            }
        }

        private mutating func array() throws -> [JsonValue] {
            try expect("[")
            var out = [JsonValue]()
            skipWhitespace()
            if peek() == "]" { i += 1; return out }
            while true {
                skipWhitespace()
                out.append(try value())
                skipWhitespace()
                switch next() {
                case ",": continue
                case "]": return out
                default: throw WireError(.metadata, "expected , or ]")
                }
            }
        }

        private mutating func stringLiteral() throws -> String {
            try expect("\"")
            // Accumulated as UTF-16 code units so a `😀` surrogate pair
            // recombines into one scalar. A Swift `Unicode.Scalar` cannot hold a lone
            // surrogate, so escapes cannot be appended one scalar at a time.
            var units = [UInt16]()
            while true {
                guard !atEnd else { throw WireError(.metadata, "unterminated string") }
                let c = s[i]; i += 1
                if c == "\"" {
                    return String(decoding: units, as: UTF16.self)
                } else if c == "\\" {
                    units.append(try escape())
                } else if let scalar = c.unicodeScalars.first,
                          c.unicodeScalars.count == 1, scalar.value < 0x20 {
                    throw WireError(.metadata, "raw control character in string")
                } else {
                    units.append(contentsOf: Array(String(c).utf16))
                }
            }
        }

        private mutating func escape() throws -> UInt16 {
            guard !atEnd else { throw WireError(.metadata, "unterminated escape") }
            let c = s[i]; i += 1
            switch c {
            case "\"": return 0x22
            case "\\": return 0x5C
            // Section 8.3 says a writer does not escape the slash; a reader still accepts
            // one, and the vectors require it be unescaped on the way out.
            case "/": return 0x2F
            case "b": return 0x08
            case "f": return 0x0C
            case "n": return 0x0A
            case "r": return 0x0D
            case "t": return 0x09
            case "u":
                guard i + 4 <= s.count else { throw WireError(.metadata, "short \\u escape") }
                let hex = String(s[i..<(i + 4)])
                i += 4
                guard let code = UInt16(hex, radix: 16) else {
                    throw WireError(.metadata, "bad \\u escape")
                }
                return code
            default:
                throw WireError(.metadata, "bad escape \\\(c)")
            }
        }

        private mutating func number() throws -> JsonValue {
            let start = i
            if peek() == "-" { i += 1 }
            while !atEnd, s[i].isNumber || s[i] == "." || s[i] == "e"
                || s[i] == "E" || s[i] == "+" || s[i] == "-" {
                i += 1
            }
            let raw = String(s[start..<i])
            guard !raw.isEmpty else { throw WireError(.metadata, "expected a value") }
            guard Parser.isValidNumber(raw) else { throw WireError(.metadata, "bad number \(raw)") }
            return .number(raw)
        }

        /// `-?(0|[1-9]\d*)(\.\d+)?([eE][+-]?\d+)?`, hand written so there is no regex
        /// engine between the vectors and the answer.
        static func isValidNumber(_ raw: String) -> Bool {
            let c = Array(raw)
            var j = 0
            if j < c.count, c[j] == "-" { j += 1 }
            guard j < c.count else { return false }
            if c[j] == "0" {
                j += 1
            } else if c[j].isNumber {
                while j < c.count, c[j].isNumber { j += 1 }
            } else {
                return false
            }
            if j < c.count, c[j] == "." {
                j += 1
                guard j < c.count, c[j].isNumber else { return false }
                while j < c.count, c[j].isNumber { j += 1 }
            }
            if j < c.count, c[j] == "e" || c[j] == "E" {
                j += 1
                if j < c.count, c[j] == "+" || c[j] == "-" { j += 1 }
                guard j < c.count, c[j].isNumber else { return false }
                while j < c.count, c[j].isNumber { j += 1 }
            }
            return j == c.count
        }

        private func peek() -> Character? { atEnd ? nil : s[i] }

        private mutating func next() -> Character? {
            guard !atEnd else { return nil }
            defer { i += 1 }
            return s[i]
        }

        private mutating func expect(_ c: Character) throws {
            guard next() == c else { throw WireError(.metadata, "expected \(c)") }
        }
    }
}
