import Foundation

/// The OPEN and OPEN_ACK bodies of section 6.
///
/// These open a connection -- a WebSocket or a TCP tunnel -- so nothing on the HTTP path
/// sends one. They live here because `vectors/control.json` is normative for all three
/// implementations and SocketX consumes this same codec: a body shape that only SocketX
/// exercises still belongs with the rest of the wire, tested against the same file.
///
/// Two things the vectors pin that a plain JSON round trip would miss:
///
///  - **Required members are structural, not advisory.** An OPEN without `pair`, `host`
///    or `clientId` is refused rather than sent and rejected by the relay.
///  - **The failure token is `payload`, not `metadata`.** These are frame payloads, and
///    the vectors name every payload failure that way -- including a duplicate key, which
///    the JSON reader reports as a metadata fault and which is re-labelled here.
public enum OpenBody {

    /// The members an OPEN must carry.
    public static let openRequired = ["clientId", "host", "pair"]

    /// The members an OPEN_ACK must carry.
    public static let openAckRequired = ["pair"]

    /// Validates and canonicalizes an OPEN body.
    public static func canonicalizeOpen(_ text: String) throws -> String {
        try canonicalize(text, requiring: openRequired, what: "OPEN")
    }

    /// Validates and canonicalizes an OPEN_ACK body.
    public static func canonicalizeOpenAck(_ text: String) throws -> String {
        try canonicalize(text, requiring: openAckRequired, what: "OPEN_ACK")
    }

    private static func canonicalize(
        _ text: String,
        requiring required: [String],
        what: String
    ) throws -> String {
        let obj: JsonObject
        do {
            obj = try Json.parseObject(text)
        } catch let e as WireError {
            // A duplicate key is a metadata fault to the JSON reader and a payload fault
            // on a frame. The vectors name the frame's view, so that is what travels.
            throw WireError(.payload, "\(what) body: \(e.message)")
        }

        for member in required where obj[member] == nil {
            throw WireError(.payload, "\(what) body has no \"\(member)\"")
        }

        // Canonical at every level, including the nested `pair` object: the bytes are part
        // of one codec operation, so a nested object that kept its input order would make
        // the same body encode two ways.
        return Json.canonical(obj)
    }
}
