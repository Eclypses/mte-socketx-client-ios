import Foundation
import SocketXWire

// One frame version 2 connection over one WebSocket: the client half of spec sections 4, 6,
// 7 and 9. The same state machine as the Android library's FrameConnection.kt.
//
// It owns the frame layer and nothing else. The socket is a MessageSink it writes whole
// messages to, and the pairing is a PairDraftFactory, so the whole state machine runs in unit
// tests against a fake relay; the MTE and URLSession implementations live beside it.
//
// The operation count is the invariant everything here protects: each side advances one codec
// operation per REQUEST, RESPONSE and DATA with Length above 0, and a strict verifier on the
// relay refuses anything out of order. So every encode and the write of its frame are one
// critical section (writeLock), and there is exactly one writer.

/// Where the frames go: one whole message per call.
protocol MessageSink: AnyObject {
    func send(_ message: [UInt8]) -> Bool
    func close(code: Int, reason: String)
    /// Drops the socket without a closing handshake, for a path that is already dead.
    func cancel()
    /// Bytes accepted by `send` and not yet written.
    var queuedBytes: Int { get }
}

/// One MKE encoder and decoder bound to one connection.
protocol FrameCodec: AnyObject {
    func encode(_ plaintext: [UInt8]) throws -> [UInt8]
    func decode(_ ciphertext: [UInt8]) throws -> [UInt8]
    func close()
}

/// The client half of one pairing, between OPEN and OPEN_ACK.
protocol PairDraft: AnyObject {
    /// The PairRequest item OPEN carries as its `pair` member.
    var pairJson: JsonObject { get }
    /// Completes the pair from the PairResponse item OPEN_ACK carries.
    func complete(_ pairResponse: JsonObject) throws -> FrameCodec
    func destroy()
}

protocol PairDraftFactory {
    func create(host: String) throws -> PairDraft
}

protocol FrameConnectionListener: AnyObject {
    func frameDidOpen(status: Int, headers: [String: [String]])
    func frameDidReceive(text: String)
    func frameDidReceive(data: [UInt8])
    /// The relay is shutting down (GOAWAY). A close follows.
    func frameDidReceiveGoaway()
    /// A rekey completed. Observability only.
    func frameDidRekey()
    /// The connection ended; `failure` is nil for a clean close.
    func frameDidClose(code: Int, reason: String, failure: FrameFailure?)
}

/// Why a connection ended badly.
enum FrameFailure: Error, CustomStringConvertible {
    /// The relay refused, with an ERROR frame or a 4xxx close.
    case relay(RelayError)
    /// The upstream answered the upgrade with something other than 101.
    case refused(status: Int)
    /// The relay sent something frame version 2 does not allow; 477 `invalid_frame`.
    case protocolViolation(String)
    /// This side's codec could not encode or decode; the pair is gone. 473.
    case codec(String)
    /// The socket failed underneath.
    case transport(Error)
    /// The TLS layer refused this client, or this client could not read its identity or trust the relay.
    case tls(SocketXError)

    /// The WebSocket close code this side sends for it.
    var closeCode: Int {
        switch self {
        case .relay(let e): return Control.closeCode(forRelayCode: e.code)
        case .refused: return 1000
        case .protocolViolation: return Control.closeCode(forRelayCode: 477)
        case .codec: return Control.closeCode(forRelayCode: 473)
        case .transport, .tls: return 1006
        }
    }

    var description: String {
        switch self {
        case .relay(let e): return "relay error \(e.code) \(e.reason)" + (e.message.isEmpty ? "" : ": \(e.message)")
        case .refused(let status): return "the upstream answered \(status), not 101"
        case .protocolViolation(let m), .codec(let m): return m
        case .transport(let e): return e.localizedDescription
        case .tls(let e): return e.localizedDescription
        }
    }

    /// A close with no failure is nil. A 4xxx close carries a relay code.
    static func fromClose(code: Int, reason: String, peer: Control.Close?) -> FrameFailure? {
        let info = WsClose.classify(code)
        switch info.kind {
        case .clean: return nil
        case .relayCode:
            return .relay(RelayError(code: info.relayCode ?? 0, reason: reason.isEmpty ? (peer?.reason ?? "") : reason, message: reason))
        default:
            return .protocolViolation("the socket closed with \(code)" + (reason.isEmpty ? "" : " (\(reason))"))
        }
    }
}

final class FrameConnection {

    /// What the open needs, all of it from discovery and the caller's request.
    struct Params {
        var token: Token
        /// The Host header value, which OPEN must repeat.
        var host: String
        /// The section 8.1 `path` member: path and query, no leading slash.
        var path: String
        /// Caller headers, carried encrypted in the REQUEST metadata.
        var headers: [String: [String]]
        var maxFrameBytes: Int
        var maxMessageBytes: Int
        /// The encrypted metadata bound for MKE, from discovery's `maxMetadataBytes`.
        var maxMetadataBytes: Int
        /// E6: a fragment run must finish within this, from `maxRequestSeconds`. 0 disables.
        var runTimeout: TimeInterval
        /// Discovery's rekey budget per pair; nil disables that trigger.
        var maxPairBytes: Int? = nil
        var maxPairSeconds: Int? = nil
        /// Overrides the byte trigger, so a test can rekey without moving a gigabyte.
        var rekeyAfterBytes: Int? = nil
        /// Discovery's `pingIntervalSeconds`. The client PINGs at this interval with jitter
        /// (section 7), and presumes the connection dead when the relay sends nothing for twice
        /// it. 0 disables both.
        var pingInterval: TimeInterval = 0
        var clock: () -> TimeInterval = { Date().timeIntervalSince1970 }
        /// In [0, 1); the jitter on each PING interval.
        var random: () -> Double = { Double.random(in: 0..<1) }
    }

    enum SendError: Error, CustomStringConvertible {
        /// Over `maxMessageBytes` (481) or needing more than 1024 fragments (477).
        case tooLarge(String)
        var description: String { if case .tooLarge(let m) = self { return m }; return "" }
    }

    /// Room for the MKE header and MAC; measured 260 bytes on the Relay side.
    static let mkeOverhead = 512
    /// Section 4: a non terminating fragment carries at least 1 KiB of application bytes.
    static let minFragment = 1024
    static let methodGet: UInt8 = 0
    /// Section 6: the client SHOULD rekey at 80 percent of either budget.
    static let rekeyFraction = 0.8
    /// Section 7: REKEY_REQUEST-triggered rekeys, at most one per 10 seconds.
    static let rekeyRequestInterval: TimeInterval = 10
    /// What a rekey may hold back before `send` answers false.
    static let maxPendingBytes = 16 << 20
    static let sinkHighWater = 4 << 20

    private enum State { case idle, awaitOpenAck, awaitResponse, open, closed }

    private let sink: MessageSink
    private let pairs: PairDraftFactory
    private weak var listener: FrameConnectionListener?
    private let params: Params

    /// Recursive, as Kotlin's synchronized is: the "Locked" helpers call one another.
    private let writeLock = NSRecursiveLock()
    private let stateLock = NSLock()
    private var _state = State.idle
    /// Touched only by `tick`, on the watchdog's queue, and by `start` before it runs.
    private var nextPingAt: TimeInterval = 0
    private var pingsSent: UInt64 = 0
    /// When the relay last sent anything; read by `tick` on the watchdog's queue.
    private var _lastHeardAt: TimeInterval = 0
    private var lastHeardAt: TimeInterval {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _lastHeardAt }
        set { stateLock.lock(); _lastHeardAt = newValue; stateLock.unlock() }
    }
    private var state: State {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _state }
        set { stateLock.lock(); _state = newValue; stateLock.unlock() }
    }
    private var draft: PairDraft?
    /// Swapped on the reader while no sender holds writeLock, and cleared by `finish` on
    /// whichever thread ends the connection while the reader may be decoding: a Swift class
    /// reference read and written from two threads at once can be over-released, so the
    /// reference itself has a lock.
    private let codecLock = NSLock()
    private var _codec: FrameCodec?
    private var codec: FrameCodec? {
        get { codecLock.lock(); defer { codecLock.unlock() }; return _codec }
        set { codecLock.lock(); _codec = newValue; codecLock.unlock() }
    }
    private var assembler: WsRunAssembler
    private var runStartedAt: TimeInterval = 0
    private var peerClose: Control.Close?
    /// Set by `finish` before it takes writeLock, so a sender waiting on backpressure lets go.
    private var _closing = false
    private var closing: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _closing }
        set { stateLock.lock(); _closing = newValue; stateLock.unlock() }
    }
    private var draining = false

    // Rekey (section 6). Guarded by writeLock.
    private var rekeyDraft: PairDraft?
    private var pending: [(bytes: [UInt8], text: Bool)] = []
    private var pendingBytes = 0
    private var pairStartedAt: TimeInterval = 0
    private var sentBytes = 0
    private var receivedBytes = 0
    private var peerInRun = false
    private var rekeyRequested = false
    private var lastRequestedRekeyAt: TimeInterval = -.greatestFiniteMagnitude

    private let rekeyAtBytes: Int?
    private let rekeyAtSeconds: TimeInterval?

    /// Section 4: the largest application chunk one DATA frame carries under MKE.
    let chunkBudget: Int

    /// The largest message `send` accepts: the relay's maxMessageBytes, or 1024 fragments if that is less.
    var maxSendBytes: Int { min(params.maxMessageBytes, chunkBudget * WsRunAssembler.maxFragmentsDefault) }

    init(sink: MessageSink, pairs: PairDraftFactory, listener: FrameConnectionListener, params: Params) {
        self.sink = sink
        self.pairs = pairs
        self.listener = listener
        self.params = params
        self.assembler = WsRunAssembler(maxMessageBytes: params.maxMessageBytes)
        // Discovery: a maxPairBytes of zero, the server default, is no byte trigger, and a zero maxPairSeconds is never sent.
        self.rekeyAtBytes = params.rekeyAfterBytes
            ?? params.maxPairBytes.flatMap { $0 > 0 ? Int(Double($0) * Self.rekeyFraction) : nil }
        self.rekeyAtSeconds = params.maxPairSeconds.flatMap { $0 > 0 ? Double($0) * Self.rekeyFraction : nil }
        self.chunkBudget = max(params.maxFrameBytes - Envelope.size - Self.mkeOverhead - 1, Self.minFragment)
    }

    var isOpen: Bool { state == .open }

    /// Anything but closed: the receive loop keeps reading until the connection ends.
    var isOpenOrOpening: Bool { state != .closed }

    // MARK: Open

    /// Sends OPEN. Call once, after the WebSocket upgrade succeeded.
    func start() throws {
        writeLock.lock(); defer { writeLock.unlock() }
        precondition(state == .idle, "start() called twice")
        lastHeardAt = params.clock()
        nextPingAt = lastHeardAt + jittered(params.pingInterval)
        let d = try pairs.create(host: params.host)
        draft = d
        // The first OPEN is plaintext: there is no pair yet to encode it under.
        try writeLocked(.open, 0, try openBody(d))
        state = .awaitOpenAck
    }

    private func onOpenAck(_ payload: [UInt8]) throws {
        let ack = try Json.parseObject(try OpenBody.canonicalizeOpenAck(String(decoding: payload, as: UTF8.self)))
        guard let pair = ack["pair"]?.objectValue else { throw FrameFailure.protocolViolation("OPEN_ACK carries no pair object") }
        guard let d = draft else { throw FrameFailure.protocolViolation("OPEN_ACK with no OPEN outstanding") }
        defer { d.destroy(); draft = nil }
        codec = try d.complete(pair)
        startPair()
        try sendRequest()
        state = .awaitResponse
    }

    private func sendRequest() throws {
        try Path.write(params.path)
        var members: [String: JsonValue] = [
            "v": .number(String(Metadata.frameVersion)),
            "method": .string("GET"),
            "path": .string(params.path),
        ]
        if !params.headers.isEmpty { members["headers"] = .object(headersJson(params.headers)) }
        // Canonicalised and bounded before the encode: encoding then refusing would leave
        // this encoder one operation ahead of the relay's decoder.
        let metadata = Array(try Metadata.canonicalize(Json.canonical(JsonObject(members))).utf8)
        if metadata.count > params.maxMetadataBytes {
            throw FrameFailure.protocolViolation("request metadata is \(metadata.count) bytes, over the relay's \(params.maxMetadataBytes)")
        }
        writeLock.lock(); defer { writeLock.unlock() }
        let encoded = try encodeLocked(metadata)
        let frame = RequestFrame(
            mteType: .mke, methodByte: Self.methodGet,
            // A connection request keeps the id fields and zeroes them (section 2).
            pairId: [UInt8](repeating: 0, count: RequestFrame.pairIdSize), token: [], metadata: encoded)
        try writeLocked(.request, 0, frame.bytes)
    }

    private func onResponse(_ payload: [UInt8]) throws {
        let response = try ResponseFrame.read(payload)
        let plain = try decode(response.metadata)
        let meta = try Metadata.validate(Json.parseObject(String(decoding: plain, as: UTF8.self)))
        // Section 3: the status is required inside the metadata and equals the plaintext one,
        // which is what authenticates the 101 the open is decided on.
        let declared = meta["status"]?.numberText.flatMap { Int($0) }
        guard declared == response.status else {
            throw FrameFailure.protocolViolation(
                "the RESPONSE metadata says status \(declared.map(String.init) ?? "nil"), the frame says \(response.status)")
        }
        let headers = readHeaders(meta["headers"])
        // An upgrade wants exactly 101; anything else is the origin refusing the socket.
        guard response.status == 101 else { throw FrameFailure.refused(status: response.status) }
        state = .open
        listener?.frameDidOpen(status: response.status, headers: headers)
    }

    // MARK: Send

    /// Queues one application message. False when the connection is not open, is draining after
    /// GOAWAY, or when a rekey has held back more than `maxPendingBytes`.
    func send(text: String) throws -> Bool { try sendMessage(Array(text.utf8), text: true) }

    func send(data: [UInt8]) throws -> Bool { try sendMessage(data, text: false) }

    private func sendMessage(_ bytes: [UInt8], text: Bool) throws -> Bool {
        guard bytes.count <= params.maxMessageBytes else {
            throw SendError.tooLarge("a \(bytes.count) byte message is over the relay's maxMessageBytes \(params.maxMessageBytes)")
        }
        let fragments = max(1, (bytes.count + chunkBudget - 1) / chunkBudget)
        guard fragments <= WsRunAssembler.maxFragmentsDefault else {
            throw SendError.tooLarge("a \(bytes.count) byte message needs \(fragments) fragments; the relay allows \(WsRunAssembler.maxFragmentsDefault)")
        }
        writeLock.lock(); defer { writeLock.unlock() }
        guard state == .open, !draining, !closing else { return false }
        try maybeRekeyLocked()
        if rekeyDraft != nil {
            // Section 6: no DATA between a rekey OPEN and its OPEN_ACK.
            guard pendingBytes + bytes.count <= Self.maxPendingBytes else { return false }
            pending.append((bytes, text))
            pendingBytes += bytes.count
            return true
        }
        return try sendLocked(bytes, text: text)
    }

    /// One message as one DATA, or as a fragment run: MORE on every fragment but the last,
    /// TEXT on all of them (E3). An empty message is still one DATA whose plaintext is the
    /// flags byte alone (E2). The whole run is inside writeLock, so no rekey can begin in the
    /// middle of it (E5).
    private func sendLocked(_ bytes: [UInt8], text: Bool) throws -> Bool {
        let textFlag: UInt8 = text ? Envelope.flagText : 0
        var offset = 0
        repeat {
            awaitSinkRoom()
            let end = min(bytes.count, offset + chunkBudget)
            let last = end == bytes.count
            let flags = textFlag | (last ? 0 : Envelope.flagMore)
            let plaintext = DataPlaintext.build(flags: flags, app: Array(bytes[offset..<end]))
            guard try writeLocked(.data, flags, try encodeLocked(plaintext)) else { return false }
            offset = end
        } while offset < bytes.count
        return true
    }

    /// A large message would pile up in the socket's queue, so fragments wait here for it to drain.
    private func awaitSinkRoom() {
        while sink.queuedBytes > Self.sinkHighWater && !closing { usleep(5_000) }
    }

    /// Must be called holding writeLock.
    @discardableResult
    private func writeLocked(_ kind: Kind, _ flags: UInt8, _ payload: [UInt8]) throws -> Bool {
        guard payload.count <= params.maxFrameBytes else {
            throw FrameFailure.protocolViolation("a \(payload.count) byte payload is over maxFrameBytes \(params.maxFrameBytes)")
        }
        return sink.send(Envelope(kind: kind, flags: flags, length: UInt32(payload.count)).bytes + payload)
    }

    // MARK: Receive

    /// One binary WebSocket message from the relay. Messages must be delivered in order.
    func receive(_ message: [UInt8]) {
        guard state != .closed else { return }
        lastHeardAt = params.clock()
        do {
            let frame = try WsMessage.parse(message, maxFrameBytes: params.maxFrameBytes)
            let payload = frame.payload
            switch frame.envelope.kind {
            case .error:
                let error = try ErrorFrame.read(payload).relayError
                // The relay closes after an ERROR; report it rather than guess at the close.
                finish(code: 1000, reason: error.reason, failure: .relay(error))
            case .close:
                peerClose = try Control.readClose(payload)
            case .ping:
                // Echoed, plaintext, through the one writer so it cannot interleave.
                writeLock.lock(); defer { writeLock.unlock() }
                try writeLocked(.pong, 0, try Control.readPing(payload))
            case .pong:
                break
            case .goaway:
                // The relay closes right after GOAWAY with 1001 and no drain window.
                writeLock.lock(); draining = true; writeLock.unlock()
                listener?.frameDidReceiveGoaway()
            case .rekeyRequest:
                // Advisory and idempotent; honoured at most once per 10 s, deferred mid run.
                writeLock.lock(); rekeyRequested = true; writeLock.unlock()
            case .openAck:
                if state == .open { try onRekeyAck(payload) } else {
                    try expect(.awaitOpenAck, "OPEN_ACK") { try onOpenAck(payload) }
                }
            case .response:
                try expect(.awaitResponse, "RESPONSE") { try onResponse(payload) }
            case .data:
                try expect(.open, "DATA") { try onData(frame.envelope, payload) }
            case .open, .request:
                throw FrameFailure.protocolViolation("a relay does not send \(frame.envelope.kind)")
            }
            // Every inbound frame is a chance to notice the time trigger: the relay PINGs
            // every pingIntervalSeconds, far inside maxPairSeconds, so no timer is needed.
            if state == .open {
                writeLock.lock(); defer { writeLock.unlock() }
                try maybeRekeyLocked()
            }
        } catch let failure as FrameFailure {
            finish(code: failure.closeCode, reason: failure.description, failure: failure)
        } catch let e as WsError {
            let failure = FrameFailure.protocolViolation(e.description)
            finish(code: failure.closeCode, reason: e.token, failure: failure)
        } catch let e as WireError {
            let failure = FrameFailure.protocolViolation(e.description)
            finish(code: failure.closeCode, reason: e.token, failure: failure)
        } catch {
            let failure = FrameFailure.protocolViolation(String(describing: error))
            finish(code: failure.closeCode, reason: "internal", failure: failure)
        }
    }

    private func onData(_ envelope: Envelope, _ payload: [UInt8]) throws {
        let lengthZero = envelope.length == 0
        let app = lengthZero ? [] : try DataPlaintext.split(try decode(payload), envelopeFlags: envelope.flags)
        // E6: a run carries a wall clock deadline that nothing refreshes.
        if !assembler.inRun && !lengthZero { runStartedAt = params.clock() }
        if assembler.inRun && params.runTimeout > 0 && params.clock() - runStartedAt > params.runTimeout {
            throw FrameFailure.protocolViolation("a fragment run outlived maxRequestSeconds")
        }
        let message = try assembler.accept(flags: envelope.flags, app: app, lengthZero: lengthZero)
        writeLock.lock(); peerInRun = assembler.inRun; writeLock.unlock()
        guard let message else { return }
        if message.text {
            listener?.frameDidReceive(text: String(decoding: message.bytes, as: UTF8.self))
        } else {
            listener?.frameDidReceive(data: message.bytes)
        }
    }

    private func expect(_ wanted: State, _ what: String, _ block: () throws -> Void) throws {
        guard state == wanted else { throw FrameFailure.protocolViolation("\(what) while \(state)") }
        try block()
    }

    // MARK: Rekey

    /// Section 6: at 80 percent of either direction's `maxPairBytes` or of `maxPairSeconds`,
    /// send an OPEN encoded under the current pair. Never while a run is open in either
    /// direction (E5): ours cannot be, because a run holds writeLock from its first fragment
    /// to its last; the relay's is checked on the assembler.
    private func maybeRekeyLocked() throws {
        guard state == .open, rekeyDraft == nil, !draining, !closing, !peerInRun else { return }
        let now = params.clock()
        let requested = rekeyRequested && now - lastRequestedRekeyAt >= Self.rekeyRequestInterval
        let byBytes = rekeyAtBytes.map { sentBytes >= $0 || receivedBytes >= $0 } ?? false
        let byAge = rekeyAtSeconds.map { now - pairStartedAt >= $0 } ?? false
        guard requested || byBytes || byAge else { return }
        if requested { lastRequestedRekeyAt = now }
        rekeyRequested = false

        let d = try pairs.create(host: params.host)
        rekeyDraft = d
        // The rekey OPEN carries the current token and is one codec operation.
        try writeLocked(.open, 0, try encodeLocked(try openBody(d)))
    }

    /// OPEN_ACK on an established connection: encoded under the relay's current pair.
    private func onRekeyAck(_ payload: [UInt8]) throws {
        let plain = try decode(payload)
        writeLock.lock()
        do {
            guard let d = rekeyDraft else { throw FrameFailure.protocolViolation("an OPEN_ACK with no rekey outstanding") }
            defer { d.destroy(); rekeyDraft = nil }
            let ack = try Json.parseObject(try OpenBody.canonicalizeOpenAck(String(decoding: plain, as: UTF8.self)))
            guard let pair = ack["pair"]?.objectValue else { throw FrameFailure.protocolViolation("OPEN_ACK carries no pair object") }
            let next = try d.complete(pair)
            // Everything before this frame was on the old pair and everything after is on the
            // new one, in both directions.
            codec?.close()
            codec = next
            startPair()
            while !pending.isEmpty && !closing {
                let (bytes, text) = pending.removeFirst()
                pendingBytes -= bytes.count
                guard try sendLocked(bytes, text: text) else { break }
            }
        } catch {
            writeLock.unlock()
            throw error
        }
        writeLock.unlock()
        listener?.frameDidRekey()
    }

    private func startPair() {
        pairStartedAt = params.clock()
        sentBytes = 0
        receivedBytes = 0
    }

    // MARK: Close

    /// The socket closed. A clean close carries no failure (E1: no END on WebSocket).
    func socketDidClose(code: Int, reason: String) {
        guard state != .closed else { return }
        let failure: FrameFailure? = state != .open && code != 1000
            ? .protocolViolation("the socket closed with \(code) before the connection opened")
            : FrameFailure.fromClose(code: code, reason: reason, peer: peerClose)
        finish(code: code, reason: reason, failure: failure, closeSocket: false)
    }

    func socketDidFail(_ error: Error) {
        let failure = error as? FrameFailure ?? .transport(error)
        finish(code: 1006, reason: failure.description, failure: failure, closeSocket: false)
    }

    /// The connection's clock, called a few times per PING interval: sends this side's PING
    /// when one is due (section 7), and fails the connection if the relay has sent nothing for
    /// twice the interval.
    ///
    /// Both sides PING, so silence means the path is gone: a network that dropped without a FIN
    /// or RST leaves the socket looking open, and a client that only receives would otherwise
    /// never find out. Reported as URLSession reports a connection that stopped answering,
    /// `URLError(.timedOut)`.
    func tick() {
        let interval = params.pingInterval
        guard interval > 0, state != .idle, state != .closed else { return }
        let now = params.clock()
        let silent = now - lastHeardAt
        if silent > 2 * interval {
            let error = URLError(.timedOut, userInfo: [
                NSLocalizedDescriptionKey: "the relay sent nothing for \(Int(silent)) s; the connection is presumed dead",
            ])
            finish(code: 1006, reason: error.localizedDescription, failure: .transport(error), closeSocket: false)
            sink.cancel()
            return
        }
        guard state == .open, now >= nextPingAt else { return }
        nextPingAt = now + jittered(interval)
        pingsSent += 1
        var failure: FrameFailure?
        writeLock.lock()
        if state == .open {
            do {
                _ = try writeLocked(.ping, 0, Self.pingPayload(pingsSent))
            } catch {
                failure = error as? FrameFailure ?? .transport(error)
            }
        }
        writeLock.unlock()
        if let failure { finish(code: 1006, reason: failure.description, failure: failure) }
    }

    /// 70 to 90 percent of `interval`, so many clients do not PING in step.
    private func jittered(_ interval: TimeInterval) -> TimeInterval { interval * (0.7 + 0.2 * params.random()) }

    /// Eight opaque bytes; a counter, so a PONG can be matched in a capture.
    private static func pingPayload(_ n: UInt64) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: n >> (8 * (7 - $0))) } }

    /// Closes from this side.
    func close(code: Int = 1000, reason: String = "") {
        finish(code: code, reason: reason, failure: nil)
    }

    private func finish(code: Int, reason: String, failure: FrameFailure?, closeSocket: Bool = true) {
        closing = true
        writeLock.lock()
        guard state != .closed else { writeLock.unlock(); return }
        state = .closed
        draft?.destroy(); draft = nil
        rekeyDraft?.destroy(); rekeyDraft = nil
        pending.removeAll()
        codec?.close(); codec = nil
        writeLock.unlock()
        if closeSocket { sink.close(code: code, reason: Self.truncateUTF8(reason, Control.maxCloseReasonBytes)) }
        listener?.frameDidClose(code: code, reason: reason, failure: failure)
    }

    // MARK: Helpers

    /// Canonical form is normative for OPEN (section 6); the codec also enforces the required
    /// members, so a malformed OPEN fails here rather than at the relay.
    private func openBody(_ d: PairDraft) throws -> [UInt8] {
        let body = JsonObject([
            "clientId": .string(params.token.text),
            "host": .string(params.host),
            "pair": .object(d.pairJson),
        ])
        return Array(try OpenBody.canonicalizeOpen(Json.canonical(body)).utf8)
    }

    /// Must be called holding writeLock. Counts toward the rekey budget.
    private func encodeLocked(_ plaintext: [UInt8]) throws -> [UInt8] {
        guard let codec else { throw FrameFailure.protocolViolation("no pair yet") }
        let out = try codec.encode(plaintext)
        sentBytes += plaintext.count
        return out
    }

    /// Reader only. Counts toward the rekey budget.
    private func decode(_ ciphertext: [UInt8]) throws -> [UInt8] {
        guard let codec else { throw FrameFailure.protocolViolation("no pair yet") }
        let out = try codec.decode(ciphertext)
        writeLock.lock(); receivedBytes += out.count; writeLock.unlock()
        return out
    }

    private func headersJson(_ headers: [String: [String]]) -> JsonObject {
        var out: [String: JsonValue] = [:]
        for (name, values) in headers where !values.isEmpty {
            out[name.lowercased()] = values.count == 1 ? .string(values[0]) : .array(values.map { .string($0) })
        }
        return JsonObject(out)
    }

    private func readHeaders(_ value: JsonValue?) -> [String: [String]] {
        guard let obj = value?.objectValue else { return [:] }
        var out: [String: [String]] = [:]
        for (k, v) in obj.members {
            if let s = v.stringValue { out[k] = [s] } else if let a = v.arrayValue { out[k] = a.compactMap(\.stringValue) }
        }
        return out
    }

    /// A close reason is bounded in bytes; cut on a character boundary.
    static func truncateUTF8(_ s: String, _ max: Int) -> String {
        if s.utf8.count <= max { return s }
        var out = ""
        for ch in s {
            if out.utf8.count + String(ch).utf8.count > max { break }
            out.append(ch)
        }
        return out
    }
}
