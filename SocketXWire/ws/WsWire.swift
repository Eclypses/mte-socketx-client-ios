import Foundation

// The WebSocket half of frame version 2 that the HTTP codec copied from Relay never needed:
// which flags each transport allows, one frame per message, fragment runs, and close codes.
// SocketX's own, so it lives here in ws/ where scripts/sync_wire.py never writes. Driven by
// spec/vectors/ws.json; spec/frame-v2.md sections 4, 7 and 9 and errata E1 to E4. The same
// rules as the Android library's wire/ws/WsWire.kt.

/// Why the WebSocket layer refused something. Raw values are ws.json's tokens.
public enum WsErrorKind: String, Sendable {
    case short
    case tooLarge = "too_large"
    case messageLength = "message_length"
    case payload
    case emptyInRun = "empty_in_run"
    case textChanged = "text_changed"
    /// E4: the reassembled message is over `maxMessageBytes`; relay code 481 `message_too_large`.
    case messageTooLarge = "message_too_large"
    case tooManyFragments = "too_many_fragments"
}

public struct WsError: Error, CustomStringConvertible, Equatable, Sendable {
    public let kind: WsErrorKind
    public let message: String

    public init(_ kind: WsErrorKind, _ message: String) {
        self.kind = kind
        self.message = message
    }

    public var token: String { kind.rawValue }
    public var description: String { "\(token): \(message)" }
}

/// Which flags a frame may carry, per transport (section 4, E1, E2).
public enum TransportFlags {

    private static let endKinds: Set<Kind> = [.request, .response, .data]

    public static func validate(
        _ transport: Personalization.Transport, kind: Kind, flags: UInt8, length: UInt32
    ) throws {
        func refuse(_ why: String) -> WsError { WsError(.payload, why) }

        // E2: a length 0 DATA performed no codec operation, so nothing binds its flags.
        if kind == .data, length == 0, flags != 0 { throw refuse("a length 0 DATA carries no flags") }

        let end = flags & Envelope.flagEnd != 0
        let more = flags & Envelope.flagMore != 0
        let text = flags & Envelope.flagText != 0
        let half = flags & Envelope.flagHalf != 0

        switch transport {
        case .ws:
            // E1: END is forbidden on every kind; the close handshake ends a direction.
            if end { throw refuse("END is not a WebSocket flag") }
            if half { throw refuse("HALF is not a WebSocket flag") }
            if kind != .data, flags != 0 { throw refuse("only DATA carries flags on WebSocket") }
        case .http:
            if more || text || half { throw refuse("MORE, TEXT and HALF are not HTTP flags") }
            if end, !endKinds.contains(kind) { throw refuse("END on a \(kind)") }
        case .tcp:
            if more || text { throw refuse("MORE and TEXT are not TCP flags") }
            if half, kind != .data { throw refuse("HALF on a \(kind)") }
            if end, !endKinds.contains(kind) { throw refuse("END on a \(kind)") }
        }
    }
}

/// Section 9: exactly one frame per binary message, whose length is 12 plus Length.
public enum WsMessage {

    public struct Frame: Sendable {
        public let envelope: Envelope
        public let payload: [UInt8]
    }

    public static func parse(_ message: [UInt8], maxFrameBytes: Int) throws -> Frame {
        guard message.count >= Envelope.size else {
            throw WsError(.short, "\(message.count) bytes; an envelope is \(Envelope.size)")
        }
        let envelope = try Envelope.read(message)
        // The bound comes first, so an absurd declared length is refused as too large rather
        // than as a length mismatch.
        if UInt64(envelope.length) > UInt64(max(maxFrameBytes, 0)) {
            throw WsError(.tooLarge, "Length \(envelope.length) is over maxFrameBytes \(maxFrameBytes)")
        }
        if UInt64(message.count) != UInt64(Envelope.size) + UInt64(envelope.length) {
            throw WsError(.messageLength, "a \(message.count) byte message declaring Length \(envelope.length)")
        }
        try TransportFlags.validate(.ws, kind: envelope.kind, flags: envelope.flags, length: envelope.length)
        return Frame(envelope: envelope, payload: Array(message[Envelope.size...]))
    }
}

/// Reassembles fragment runs arriving on one direction (section 4, E2, E3, E4).
///
/// A run is DATA with MORE set until a DATA with MORE clear. TEXT is chosen by the first
/// fragment and may not change. A length 0 DATA outside a run is a heartbeat; inside one it
/// would end the message unauthenticated, so it is refused. Size bounds: `maxMessageBytes` on
/// the reassembled message and at most `maxFragments` per run.
public struct WsRunAssembler {

    /// Section 4: at most 1024 fragments per run.
    public static let maxFragmentsDefault = 1024

    public struct Message: Sendable {
        public let text: Bool
        public let bytes: [UInt8]
        public let fragments: Int
    }

    private let maxMessageBytes: Int
    private let maxFragments: Int
    private var buffer: [UInt8] = []
    private var runOpen = false
    private var runText = false
    private var fragments = 0

    public init(maxMessageBytes: Int = .max, maxFragments: Int = WsRunAssembler.maxFragmentsDefault) {
        self.maxMessageBytes = maxMessageBytes
        self.maxFragments = maxFragments
    }

    /// True while a run has begun and not ended; the sender must not start a rekey (E5).
    public var inRun: Bool { runOpen }

    /// Accepts one decoded DATA. `lengthZero` is whether the frame's Length was 0, which is not
    /// the same as empty `app`: a terminator may carry no application bytes and still be one
    /// codec operation. Returns the completed message, or nil.
    public mutating func accept(flags: UInt8, app: [UInt8], lengthZero: Bool) throws -> Message? {
        if lengthZero {
            if runOpen { throw WsError(.emptyInRun, "a length 0 DATA inside a fragment run") }
            return nil
        }
        let text = flags & Envelope.flagText != 0
        let more = flags & Envelope.flagMore != 0
        if runOpen, text != runText { throw WsError(.textChanged, "TEXT changed inside a run") }
        if !runOpen {
            runText = text
            buffer.removeAll(keepingCapacity: true)
            fragments = 0
        }
        fragments += 1
        if fragments > maxFragments {
            throw WsError(.tooManyFragments, "over \(maxFragments) fragments in one message")
        }
        if buffer.count + app.count > maxMessageBytes {
            throw WsError(.messageTooLarge, "a message over maxMessageBytes \(maxMessageBytes)")
        }
        buffer.append(contentsOf: app)
        if more {
            runOpen = true
            return nil
        }
        runOpen = false
        return Message(text: runText, bytes: buffer, fragments: fragments)
    }
}

/// The residual WebSocket close codes (W10a) and the relay-code window (W10).
public enum WsClose {

    public enum Class: String, Sendable {
        case clean
        case invalidFrame = "invalid_frame"
        case transport
        case unknown
        case relayCode = "relay_code"
    }

    /// What a close means; `relayCode` is nil when the close implies none.
    public struct Info: Equatable, Sendable {
        public let kind: Class
        public let relayCode: Int?
    }

    /// 477 `invalid_frame`.
    private static let invalidFrameCode = 477

    /// The inverse of `Control.closeCode(forRelayCode:)`: 4000 to 4999 back to 400 to 1399, else nil.
    public static func relayCode(fromClose closeCode: Int) -> Int? {
        (4000...4999).contains(closeCode) ? closeCode - 4000 + 400 : nil
    }

    public static func classify(_ closeCode: Int) -> Info {
        switch closeCode {
        case 1000, 1001: return Info(kind: .clean, relayCode: nil)
        // Raised inside the WebSocket library, never by application code.
        case 1002, 1003, 1009: return Info(kind: .invalidFrame, relayCode: invalidFrameCode)
        case 1006, 1011: return Info(kind: .transport, relayCode: nil)
        case 4000...4999: return Info(kind: .relayCode, relayCode: relayCode(fromClose: closeCode))
        default: return Info(kind: .unknown, relayCode: nil)
        }
    }
}
