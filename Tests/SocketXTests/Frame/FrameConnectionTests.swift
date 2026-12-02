import XCTest
import SocketXWire
@testable import SocketX

/// The connection state machine against an in-memory relay. The same cases as the Android
/// library's FrameConnectionTests.
///
/// The fake codec prefixes a 4 byte operation counter and refuses anything out of order, so
/// every test here also checks the invariant that matters most on a real pair: both ends
/// advance exactly one operation per REQUEST, RESPONSE and non-empty DATA.
final class FrameConnectionTests: XCTestCase {

    final class CountingCodec: FrameCodec {
        var sent = 0
        var received = 0
        var closed = false
        func encode(_ p: [UInt8]) throws -> [UInt8] {
            defer { sent += 1 }
            return withUnsafeBytes(of: UInt32(sent).bigEndian, Array.init) + p
        }
        func decode(_ c: [UInt8]) throws -> [UInt8] {
            let n = Int(c[0]) << 24 | Int(c[1]) << 16 | Int(c[2]) << 8 | Int(c[3])
            guard n == received else { throw FrameFailure.codec("operation \(n), expected \(received)") }
            received += 1
            return Array(c[4...])
        }
        func close() { closed = true }
    }

    final class FakeDraft: PairDraft {
        let codec: CountingCodec
        let pairId: String
        var destroyed = false
        init(_ codec: CountingCodec, _ pairId: String = "p1") { self.codec = codec; self.pairId = pairId }
        var pairJson: JsonObject { JsonObject(["pairId": .string(pairId)]) }
        func complete(_ r: JsonObject) throws -> FrameCodec {
            XCTAssertEqual(r["pairId"]?.stringValue, pairId)
            return codec
        }
        func destroy() { destroyed = true }
    }

    final class Factory: PairDraftFactory {
        var drafts: [FakeDraft] = []
        let first: FakeDraft
        init(_ first: FakeDraft) { self.first = first }
        func create(host: String) throws -> PairDraft {
            let d = drafts.isEmpty ? first : FakeDraft(CountingCodec(), "p\(drafts.count + 1)")
            drafts.append(d)
            return d
        }
    }

    final class Sink: MessageSink {
        var sent: [[UInt8]] = []
        var closed: (Int, String)?
        var cancelled = false
        func send(_ m: [UInt8]) -> Bool { sent.append(m); return true }
        func close(code: Int, reason: String) { closed = (code, reason) }
        func cancel() { cancelled = true }
        var queuedBytes: Int { 0 }
    }

    final class Recorder: FrameConnectionListener {
        var opened: Int?
        var openHeaders: [String: [String]] = [:]
        var texts: [String] = []
        var binaries: [[UInt8]] = []
        var goaway = false
        var rekeys = 0
        var closed: (code: Int, reason: String, failure: FrameFailure?)?
        func frameDidOpen(status: Int, headers: [String: [String]]) { opened = status; openHeaders = headers }
        func frameDidReceive(text: String) { texts.append(text) }
        func frameDidReceive(data: [UInt8]) { binaries.append(data) }
        func frameDidReceiveGoaway() { goaway = true }
        func frameDidRekey() { rekeys += 1 }
        func frameDidClose(code: Int, reason: String, failure: FrameFailure?) { closed = (code, reason, failure) }
    }

    let token = try! Token([UInt8](0..<UInt8(Token.size)))
    let clientCodec = CountingCodec()
    var relayCodec = CountingCodec()
    lazy var draft = FakeDraft(clientCodec)
    lazy var factory = Factory(draft)
    let sink = Sink()
    let listener = Recorder()
    var now: TimeInterval = 0

    func connection(maxFrameBytes: Int = 65536, runTimeout: TimeInterval = 60, rekeyAfterBytes: Int? = nil,
                    maxPairSeconds: Int? = nil, maxMessageBytes: Int = 1 << 20,
                    pingInterval: TimeInterval = 0, maxPairBytes: Int? = nil) -> FrameConnection {
        FrameConnection(sink: sink, pairs: factory, listener: listener, params: .init(
            token: token, host: "relay.example", path: "chat?room=1",
            headers: ["Authorization": ["Bearer x"], "Host": ["dropped"]],
            maxFrameBytes: maxFrameBytes, maxMessageBytes: maxMessageBytes, maxMetadataBytes: 61439,
            runTimeout: runTimeout, maxPairBytes: maxPairBytes, maxPairSeconds: maxPairSeconds, rekeyAfterBytes: rekeyAfterBytes,
            pingInterval: pingInterval, clock: { [unowned self] in self.now }, random: { 0.5 }))
    }

    func frame(_ kind: Kind, _ flags: UInt8, _ payload: [UInt8]) -> [UInt8] {
        Envelope(kind: kind, flags: flags, length: UInt32(payload.count)).bytes + payload
    }
    func envelope(_ m: [UInt8]) -> Envelope { try! Envelope.read(m) }
    func payload(_ m: [UInt8]) -> [UInt8] { Array(m[Envelope.size...]) }
    func openAck() -> [UInt8] { frame(.openAck, 0, Array(#"{"pair":{"pairId":"p1"}}"#.utf8)) }
    func response(_ status: Int, _ headers: String = "") throws -> [UInt8] {
        frame(.response, 0, ResponseFrame(status: status, metadata: try relayCodec.encode(Array(#"{"v":2,"status":\#(status)\#(headers)}"#.utf8))).bytes)
    }
    func relayData(_ flags: UInt8, _ app: [UInt8]) throws -> [UInt8] {
        frame(.data, flags, try relayCodec.encode(DataPlaintext.build(flags: flags, app: app)))
    }
    /// Our DATA messages as the relay decodes them.
    func decodeClientData(_ m: [UInt8]) throws -> (UInt8, [UInt8]) {
        let e = envelope(m)
        XCTAssertEqual(e.kind, .data)
        return (e.flags, try DataPlaintext.split(try relayCodec.decode(payload(m)), envelopeFlags: e.flags))
    }
    func opened(rekeyAfterBytes: Int? = nil, maxPairSeconds: Int? = nil, maxMessageBytes: Int = 1 << 20,
                maxPairBytes: Int? = nil) throws -> FrameConnection {
        let c = connection(rekeyAfterBytes: rekeyAfterBytes, maxPairSeconds: maxPairSeconds, maxMessageBytes: maxMessageBytes,
                           maxPairBytes: maxPairBytes)
        try c.start()
        c.receive(openAck())
        _ = try relayCodec.decode(try RequestFrame.read(payload(sink.sent[1])).metadata)
        c.receive(try response(101))
        sink.sent.removeAll()
        return c
    }
    func closeCode(_ relay: Int) -> Int { Control.closeCode(forRelayCode: relay) }

    // MARK: Open

    func testOpenSendsACanonicalPlaintextOpen() throws {
        try connection().start()
        let open = sink.sent[0]
        XCTAssertEqual(envelope(open).kind, .open)
        XCTAssertEqual(String(decoding: payload(open), as: UTF8.self),
                       #"{"clientId":"\#(token.text)","host":"relay.example","pair":{"pairId":"p1"}}"#)
    }

    func testOpenAckCompletesThePairAndSendsAnMkeConnectionRequest() throws {
        let c = connection()
        try c.start()
        c.receive(openAck())
        XCTAssertTrue(draft.destroyed)
        let request = try RequestFrame.read(payload(sink.sent[1]))
        XCTAssertEqual(request.mteType, .mke)
        XCTAssertEqual(request.methodByte, 0)
        XCTAssertTrue(request.isConnection)
        XCTAssertEqual(String(decoding: try relayCodec.decode(request.metadata), as: UTF8.self),
                       #"{"headers":{"authorization":"Bearer x"},"method":"GET","path":"chat?room=1","v":2}"#)
        XCTAssertFalse(c.isOpen)
    }

    func testResponse101OpensWithTheUpstreamHeaders() throws {
        let c = connection()
        try c.start()
        c.receive(openAck())
        _ = try relayCodec.decode(try RequestFrame.read(payload(sink.sent[1])).metadata)
        c.receive(try response(101, #","headers":{"sec-websocket-protocol":"chat","x-a":["1","2"]}"#))
        XCTAssertTrue(c.isOpen)
        XCTAssertEqual(listener.opened, 101)
        XCTAssertEqual(listener.openHeaders["sec-websocket-protocol"], ["chat"])
        XCTAssertEqual(listener.openHeaders["x-a"], ["1", "2"])
    }

    func testAResponseOtherThan101IsTheUpstreamRefusing() throws {
        let c = connection()
        try c.start()
        c.receive(openAck())
        _ = try relayCodec.decode(try RequestFrame.read(payload(sink.sent[1])).metadata)
        c.receive(try response(403))
        XCTAssertFalse(c.isOpen)
        guard case .refused(403)? = listener.closed?.failure else { return XCTFail("\(String(describing: listener.closed))") }
        XCTAssertTrue(clientCodec.closed)
        XCTAssertNil(listener.opened)
    }

    func testAResponseWhoseMetadataStatusDiffersFromTheFrameIsRefused() throws {
        let c = connection()
        try c.start()
        c.receive(openAck())
        _ = try relayCodec.decode(try RequestFrame.read(payload(sink.sent[1])).metadata)
        let meta = try relayCodec.encode(Array(#"{"v":2,"status":200}"#.utf8))
        c.receive(frame(.response, 0, ResponseFrame(status: 101, metadata: meta).bytes))
        XCTAssertFalse(c.isOpen)
        XCTAssertNil(listener.opened)
        guard case .protocolViolation? = listener.closed?.failure else { return XCTFail("\(String(describing: listener.closed))") }
    }

    // MARK: Send

    func testASmallTextMessageIsOneDataWithTextAndNoMore() throws {
        let c = try opened()
        XCTAssertTrue(try c.send(text: "hello"))
        let (flags, app) = try decodeClientData(sink.sent[0])
        XCTAssertEqual(flags, Envelope.flagText)
        XCTAssertEqual(String(decoding: app, as: UTF8.self), "hello")
    }

    func testAnEmptyBinaryMessageIsStillOneCodecOperation() throws {
        let c = try opened()
        XCTAssertTrue(try c.send(data: []))
        XCTAssertGreaterThan(envelope(sink.sent[0]).length, 0)
        let (flags, app) = try decodeClientData(sink.sent[0])
        XCTAssertEqual(flags, 0)
        XCTAssertTrue(app.isEmpty)
    }

    func testAMessageOverTheChunkBudgetIsAMoreRunWithTextOnEveryFragment() throws {
        let c = try opened()
        let big = String(repeating: "x", count: c.chunkBudget * 2 + 10)
        XCTAssertTrue(try c.send(text: big))
        XCTAssertEqual(sink.sent.count, 3)
        let parts = try sink.sent.map(decodeClientData)
        XCTAssertEqual(parts.map(\.0), [Envelope.flagText | Envelope.flagMore, Envelope.flagText | Envelope.flagMore, Envelope.flagText])
        XCTAssertEqual(parts.map { String(decoding: $0.1, as: UTF8.self) }.joined(), big)
    }

    func testSendsBeforeTheConnectionOpensAreRefused() throws {
        let c = connection()
        try c.start()
        XCTAssertFalse(try c.send(text: "early"))
        XCTAssertEqual(sink.sent.count, 1)
    }

    func testDataInBothDirectionsKeepsTheOperationCountsInStep() throws {
        let c = try opened()
        c.receive(try relayData(Envelope.flagText, Array("one".utf8)))
        _ = try c.send(text: "two")
        c.receive(try relayData(0, [1, 2, 3]))
        _ = try c.send(data: [9])
        for m in sink.sent { _ = try decodeClientData(m) }
        XCTAssertEqual(listener.texts, ["one"])
        XCTAssertEqual(listener.binaries, [[1, 2, 3]])
        XCTAssertEqual(clientCodec.sent, 3)
        XCTAssertEqual(relayCodec.received, 3)
        XCTAssertEqual(relayCodec.sent, 3)
        XCTAssertEqual(clientCodec.received, 3)
    }

    // MARK: Receive

    func testAReceivedRunIsDeliveredOnceReassembled() throws {
        let c = try opened()
        c.receive(try relayData(Envelope.flagText | Envelope.flagMore, Array("ab".utf8)))
        c.receive(try relayData(Envelope.flagText | Envelope.flagMore, Array("cd".utf8)))
        XCTAssertTrue(listener.texts.isEmpty)
        c.receive(try relayData(Envelope.flagText, Array("e".utf8)))
        XCTAssertEqual(listener.texts, ["abcde"])
    }

    func testALengthZeroDataOutsideARunIsAHeartbeat() throws {
        let c = try opened()
        c.receive(frame(.data, 0, []))
        XCTAssertTrue(listener.texts.isEmpty && listener.binaries.isEmpty)
        XCTAssertEqual(clientCodec.received, 1)
        XCTAssertTrue(c.isOpen)
    }

    func testALengthZeroDataInsideARunIsRefused() throws {
        let c = try opened()
        c.receive(try relayData(Envelope.flagMore, [1]))
        c.receive(frame(.data, 0, []))
        XCTAssertFalse(c.isOpen)
        XCTAssertEqual(sink.closed?.0, closeCode(477))
    }

    func testARunThatOutlivesMaxRequestSecondsIsRefused() throws {
        let c = try opened()
        c.receive(try relayData(Envelope.flagMore, [1]))
        now += 60.001
        c.receive(try relayData(0, [2]))
        XCTAssertFalse(c.isOpen)
        guard case .protocolViolation? = listener.closed?.failure else { return XCTFail() }
    }

    func testPingIsAnsweredWithAPongEchoingTheSameEightBytes() throws {
        let c = try opened()
        let ping: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        c.receive(frame(.ping, 0, ping))
        XCTAssertEqual(envelope(sink.sent[0]).kind, .pong)
        XCTAssertEqual(payload(sink.sent[0]), ping)
        XCTAssertEqual(clientCodec.sent, 1)
    }

    func testAnErrorFrameClosesWithTheRelayError() throws {
        let c = try opened()
        c.receive(frame(.error, 0, ErrorFrame(code: 487, reason: "rekey_overdue", message: "too long").bytes))
        XCTAssertFalse(c.isOpen)
        guard case .relay(let e)? = listener.closed?.failure else { return XCTFail() }
        XCTAssertEqual(e.code, 487)
        XCTAssertEqual(e.reason, "rekey_overdue")
        XCTAssertTrue(clientCodec.closed)
    }

    func testGoawayThenA1001CloseIsACleanEnd() throws {
        let c = try opened()
        c.receive(frame(.goaway, 0, []))
        XCTAssertTrue(listener.goaway)
        c.socketDidClose(code: 1001, reason: "going away")
        XCTAssertEqual(listener.closed?.code, 1001)
        XCTAssertNil(listener.closed?.failure)
    }

    func testA4xxxCloseCarriesTheRelayCode() throws {
        try opened().socketDidClose(code: 4087, reason: "rekey_overdue")
        guard case .relay(let e)? = listener.closed?.failure else { return XCTFail() }
        XCTAssertEqual(e.code, 487)
    }

    func testASocketClosedBeforeTheResponseIsAFailureEvenWith1001() throws {
        let c = connection()
        try c.start()
        c.socketDidClose(code: 1001, reason: "")
        guard case .protocolViolation? = listener.closed?.failure else { return XCTFail() }
    }

    func testDataBeforeTheResponseIsAProtocolError() throws {
        let c = connection()
        try c.start()
        c.receive(openAck())
        c.receive(frame(.data, 0, [0, 0, 0, 0, 0]))
        XCTAssertEqual(sink.closed?.0, closeCode(477))
    }

    func testAFrameWithEndIsRefusedOnWebSocket() throws {
        let c = try opened()
        c.receive(try relayData(Envelope.flagEnd, [1]))
        XCTAssertFalse(c.isOpen)
        XCTAssertEqual(sink.closed?.0, closeCode(477))
    }

    func testADecodeFailureClosesRatherThanDelivering() throws {
        let c = try opened()
        relayCodec.sent += 1 // the relay skips an operation
        c.receive(try relayData(Envelope.flagText, Array("lost".utf8)))
        XCTAssertTrue(listener.texts.isEmpty)
        guard case .codec? = listener.closed?.failure else { return XCTFail() }
        XCTAssertEqual(sink.closed?.0, closeCode(473))
    }

    func testCloseEndsOnceAndReportsNoFailure() throws {
        let c = try opened()
        c.close()
        c.close()
        XCTAssertEqual(sink.closed?.0, 1000)
        XCTAssertNil(listener.closed?.failure)
        XCTAssertFalse(try c.send(text: "after"))
    }

    // MARK: Rekey, limits, GOAWAY

    /// The relay's side of a rekey: decode the encoded OPEN, answer on the old pair, swap.
    func relayAnswersRekey(_ c: FrameConnection, _ open: [UInt8]) throws {
        XCTAssertEqual(envelope(open).kind, .open)
        let body = try Json.parseObject(String(decoding: try relayCodec.decode(payload(open)), as: UTF8.self))
        XCTAssertEqual(body["clientId"]?.stringValue, token.text)
        let pairId = body["pair"]?.objectValue?["pairId"]?.stringValue ?? ""
        let ack = try relayCodec.encode(Array(#"{"pair":{"pairId":"\#(pairId)"}}"#.utf8))
        relayCodec = CountingCodec()
        c.receive(frame(.openAck, 0, ack))
    }

    func testPastTheByteBudgetASendStartsAnEncodedOpenAndHoldsTheMessage() throws {
        let c = try opened(rekeyAfterBytes: 100)
        XCTAssertTrue(try c.send(text: String(repeating: "a", count: 200)))
        _ = try decodeClientData(sink.sent[0])
        sink.sent.removeAll()
        XCTAssertTrue(try c.send(text: "held"))
        let open = sink.sent.removeFirst()
        XCTAssertTrue(sink.sent.isEmpty)
        try relayAnswersRekey(c, open)
        XCTAssertEqual(listener.rekeys, 1)
        XCTAssertTrue(clientCodec.closed)
        let (_, app) = try decodeClientData(sink.sent[0])
        XCTAssertEqual(String(decoding: app, as: UTF8.self), "held")
        XCTAssertEqual(relayCodec.received, 1)
    }

    func testRelayDataBeforeItsOpenAckDecodesOnTheOldPairAndAfterItOnTheNew() throws {
        let c = try opened(rekeyAfterBytes: 150)
        _ = try c.send(text: String(repeating: "a", count: 200))
        _ = try c.send(text: "trigger")
        _ = try decodeClientData(sink.sent[0])
        let open = sink.sent[1]
        c.receive(try relayData(Envelope.flagText, Array("old".utf8)))
        try relayAnswersRekey(c, open)
        c.receive(try relayData(Envelope.flagText, Array("new".utf8)))
        XCTAssertEqual(listener.texts, ["old", "new"])
        XCTAssertEqual(String(decoding: try decodeClientData(sink.sent.last!).1, as: UTF8.self), "trigger")
        XCTAssertTrue(c.isOpen)
    }

    func testARelaySilentPastTheTimeoutFailsTheConnectionAsATimeout() throws {
        let c = connection(pingInterval: 25)
        try c.start()
        c.receive(openAck())
        c.receive(try response(101))
        now += 50
        c.tick()
        XCTAssertNil(listener.closed)
        now += 0.001
        c.tick()
        guard case .transport(let error as URLError)? = listener.closed?.failure else {
            return XCTFail("expected a transport failure, got \(String(describing: listener.closed))")
        }
        XCTAssertEqual(error.code, .timedOut)
        XCTAssertEqual(listener.closed?.code, 1006)
        XCTAssertTrue(sink.cancelled)
        XCTAssertNil(sink.closed)
    }

    func testAnyInboundFrameAPingIncludedResetsTheSilenceClock() throws {
        let c = connection(pingInterval: 25)
        try c.start()
        c.receive(openAck())
        c.receive(try response(101))
        for _ in 0..<5 {
            now += 40
            c.receive(frame(.ping, 0, [UInt8](repeating: 0, count: 8)))
            c.tick()
        }
        XCTAssertNil(listener.closed)
        XCTAssertTrue(c.isOpen)
    }

    func testTheClientPingsOnTheRelaysIntervalWithJitterOnceOpen() throws {
        let c = connection(pingInterval: 25)
        try c.start()
        now += 30 // due, but not open yet
        c.tick()
        XCTAssertEqual(sink.sent.map { envelope($0).kind }, [.open])
        c.receive(openAck())
        c.receive(try response(101))
        sink.sent.removeAll()
        c.tick() // due since 20 s (0.7 + 0.2 * 0.5 of 25 s)
        XCTAssertEqual(sink.sent.count, 1)
        XCTAssertEqual(envelope(sink.sent[0]).kind, .ping)
        XCTAssertEqual(payload(sink.sent[0]), [0, 0, 0, 0, 0, 0, 0, 1])
        now += 19.5
        c.receive(frame(.pong, 0, payload(sink.sent[0])))
        c.tick()
        XCTAssertEqual(sink.sent.count, 1)
        now += 0.5 // exactly 20 s later; binary fractions keep the sum exact
        c.tick()
        XCTAssertEqual(sink.sent.map { envelope($0).kind }, [.ping, .ping])
        guard sink.sent.count == 2 else { return }
        XCTAssertEqual(payload(sink.sent[1]), [0, 0, 0, 0, 0, 0, 0, 2])
    }

    func testNoSilenceTimeoutWithoutAPingIntervalAndNoneBeforeStart() throws {
        let off = connection()
        try off.start()
        now += 10_000_000
        off.tick()
        XCTAssertNil(listener.closed)
        let unstarted = connection(pingInterval: 1)
        now += 10_000_000
        unstarted.tick()
        XCTAssertNil(listener.closed)
    }

    func testTheTimeBudgetIsNoticedOnAnInboundPing() throws {
        let c = try opened(maxPairSeconds: 100)
        now += 79
        c.receive(frame(.ping, 0, [UInt8](repeating: 0, count: 8)))
        XCTAssertEqual(sink.sent.map { envelope($0).kind }, [.pong])
        now += 1
        c.receive(frame(.ping, 0, [UInt8](repeating: 0, count: 8)))
        XCTAssertEqual(sink.sent.map { envelope($0).kind }, [.pong, .pong, .open])
    }

    func testAZeroMaxPairBytesTheServerDefaultNeverStartsARekey() throws {
        let c = try opened(maxPairSeconds: 43200, maxPairBytes: 0)
        for n in 0..<5 {
            XCTAssertTrue(try c.send(text: String(repeating: "a", count: 200)))
            c.receive(try relayData(Envelope.flagText, Array("reply \(n)".utf8)))
        }
        XCTAssertEqual(sink.sent.map { envelope($0).kind }, [Kind](repeating: .data, count: 5))
        XCTAssertEqual(listener.rekeys, 0)
    }

    func testAZeroMaxPairSecondsIsNoTimeTrigger() throws {
        let c = try opened(maxPairSeconds: 0)
        now += 10
        c.receive(frame(.ping, 0, [UInt8](repeating: 0, count: 8)))
        XCTAssertEqual(sink.sent.map { envelope($0).kind }, [.pong])
    }

    func testNoRekeyBeginsWhileTheRelaysRunIsOpen() throws {
        let c = try opened(rekeyAfterBytes: 150)
        c.receive(try relayData(Envelope.flagMore, [UInt8](repeating: 0, count: 200)))
        c.receive(try relayData(Envelope.flagMore, [2]))
        XCTAssertTrue(sink.sent.isEmpty)
        c.receive(try relayData(0, [3]))
        XCTAssertEqual(sink.sent.map { envelope($0).kind }, [.open])
    }

    func testRekeyRequestRekeysThenAtMostOncePer10Seconds() throws {
        let c = try opened()
        c.receive(frame(.rekeyRequest, 0, []))
        try relayAnswersRekey(c, sink.sent[0])
        sink.sent.removeAll()
        now += 5
        c.receive(frame(.rekeyRequest, 0, []))
        XCTAssertTrue(sink.sent.isEmpty)
        now += 5
        c.receive(frame(.ping, 0, [UInt8](repeating: 0, count: 8)))
        XCTAssertEqual(sink.sent.map { envelope($0).kind }, [.pong, .open])
    }

    func testAnOpenAckWithNoRekeyOutstandingIsAProtocolError() throws {
        let c = try opened()
        c.receive(frame(.openAck, 0, try relayCodec.encode(Array(#"{"pair":{"pairId":"p9"}}"#.utf8))))
        XCTAssertFalse(c.isOpen)
        XCTAssertEqual(sink.closed?.0, closeCode(477))
    }

    func testAfterGoawayNothingMoreIsSent() throws {
        let c = try opened()
        c.receive(frame(.goaway, 0, []))
        XCTAssertFalse(try c.send(text: "late"))
        XCTAssertTrue(sink.sent.isEmpty)
    }

    func testAMessageOverMaxMessageBytesIsRefusedBeforeAnyEncode() throws {
        let c = try opened(maxMessageBytes: 1000)
        XCTAssertThrowsError(try c.send(data: [UInt8](repeating: 0, count: 1001)))
        XCTAssertTrue(sink.sent.isEmpty)
        XCTAssertEqual(clientCodec.sent, 1)
    }

    func testAMessageNeedingMoreThan1024FragmentsIsRefused() throws {
        let c = try opened(maxMessageBytes: .max)
        XCTAssertThrowsError(try c.send(data: [UInt8](repeating: 0, count: c.chunkBudget * 1024 + 1)))
        XCTAssertTrue(sink.sent.isEmpty)
    }

    func testTheOpenBodyIsCanonicalEvenWhenPairMembersArriveUnordered() throws {
        final class Unordered: PairDraftFactory, PairDraft {
            var pairJson: JsonObject { JsonObject(["z": .string("1"), "a": .string("2")]) }
            func complete(_ r: JsonObject) throws -> FrameCodec { CountingCodec() }
            func destroy() {}
            func create(host: String) throws -> PairDraft { self }
        }
        let c = FrameConnection(sink: sink, pairs: Unordered(), listener: listener, params: .init(
            token: token, host: "h", path: "", headers: [:], maxFrameBytes: 65536,
            maxMessageBytes: 1 << 20, maxMetadataBytes: 61439, runTimeout: 0))
        try c.start()
        XCTAssertTrue(String(decoding: payload(sink.sent[0]), as: UTF8.self).contains(#""pair":{"a":"2","z":"1"}"#))
    }
}
