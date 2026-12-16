import XCTest
import SocketXWire
@testable import SocketX

/// URLSessionWebSocketTask's contract over a frame connection: what a caller's existing
/// `resume`/`send`/`receive`/`cancel` code sees. Driven through a real FrameConnection against
/// the operation-counting fake relay of FrameConnectionTests.
final class SocketXWebSocketTaskTests: XCTestCase {

    typealias CountingCodec = FrameConnectionTests.CountingCodec
    typealias Sink = FrameConnectionTests.Sink

    /// A connection with a fake sink, standing in for FrameSocket.
    final class FakeHandle: FrameHandle {
        let sink = Sink()
        let clientCodec = CountingCodec()
        var relayCodec = CountingCodec()
        var connection: FrameConnection!
        var cancelled = false

        init(listener: FrameConnectionListener, maxMessageBytes: Int = 1 << 20) {
            let draft = FrameConnectionTests.FakeDraft(clientCodec)
            connection = FrameConnection(sink: sink, pairs: FrameConnectionTests.Factory(draft), listener: listener, params: .init(
                token: try! Token([UInt8](repeating: 1, count: Token.size)), host: "relay.example", path: "chat",
                headers: [:], maxFrameBytes: 65536, maxMessageBytes: maxMessageBytes, maxMetadataBytes: 61439, runTimeout: 0))
        }

        func frame(_ kind: Kind, _ flags: UInt8, _ payload: [UInt8]) -> [UInt8] {
            Envelope(kind: kind, flags: flags, length: UInt32(payload.count)).bytes + payload
        }

        /// OPEN, OPEN_ACK, REQUEST, RESPONSE 101 with the given upstream headers.
        func open(headers: String = "") throws {
            try connection.start()
            connection.receive(frame(.openAck, 0, Array(#"{"pair":{"pairId":"p1"}}"#.utf8)))
            _ = try relayCodec.decode(try RequestFrame.read(Array(sink.sent[1][Envelope.size...])).metadata)
            let meta = try relayCodec.encode(Array(#"{"v":2,"status":101\#(headers)}"#.utf8))
            connection.receive(frame(.response, 0, ResponseFrame(status: 101, metadata: meta).bytes))
            // OPEN and REQUEST only: anything after them is DATA the task flushed on open.
            sink.sent.removeFirst(2)
        }

        func relaySends(_ flags: UInt8, _ app: [UInt8]) throws {
            connection.receive(frame(.data, flags, try relayCodec.encode(DataPlaintext.build(flags: flags, app: app))))
        }

        /// What the relay decoded from our DATA frames, in order.
        func relayReceived() throws -> [String] {
            try sink.sent.map { m in
                let e = try Envelope.read(m)
                let app = try DataPlaintext.split(try relayCodec.decode(Array(m[Envelope.size...])), envelopeFlags: e.flags)
                return (e.isText ? "text:" : "data:") + String(decoding: app, as: UTF8.self)
            }
        }

        func cancel() { cancelled = true }
        func sendPing(_ handler: @escaping @Sendable (Error?) -> Void) { handler(nil) }
    }

    let task = SocketXClient().webSocketTask(with: URL(string: "wss://relay.example/chat")!)

    func attachedAndOpen(headers: String = "") throws -> FakeHandle {
        let h = FakeHandle(listener: task)
        task.attach(h)
        try h.open(headers: headers)
        return h
    }

    func sendSync(_ m: URLSessionWebSocketTask.Message) -> Error? {
        var result: Error?
        let done = expectation(description: "sent")
        task.send(m) { result = $0; done.fulfill() }
        wait(for: [done], timeout: 2)
        return result
    }

    func testMaxMessageBytesIsNilUntilTheOpenThenTheRelaysLimit() throws {
        XCTAssertNil(task.maxMessageBytes)
        let h = FakeHandle(listener: task, maxMessageBytes: 4096)
        task.attach(h)
        XCTAssertNil(task.maxMessageBytes)
        try h.open()
        XCTAssertEqual(task.maxMessageBytes, 4096)
        XCTAssertNil(sendSync(.data(Data(count: 4096))))
        guard case .messageTooLarge = sendSync(.data(Data(count: 4097))) as? SocketXError else {
            return XCTFail("a send one byte over maxMessageBytes should fail with messageTooLarge")
        }
    }

    func testMaxMessageBytesIsTheFragmentLimitWhenThatIsSmaller() throws {
        let h = FakeHandle(listener: task, maxMessageBytes: Int.max)
        task.attach(h)
        try h.open()
        XCTAssertEqual(task.maxMessageBytes, h.connection.chunkBudget * 1024)
    }

    func testMessagesSentBeforeTheOpenGoOutFirstInOrder() throws {
        var completions: [Error?] = []
        task.send(.string("one")) { completions.append($0) }
        task.send(.data(Data("two".utf8))) { completions.append($0) }
        XCTAssertTrue(completions.isEmpty)
        let h = try attachedAndOpen()
        XCTAssertEqual(completions.count, 2)
        XCTAssertNil(completions[0] ?? completions[1])
        XCTAssertNil(sendSync(.string("three")))
        XCTAssertEqual(try h.relayReceived(), ["text:one", "data:two", "text:three"])
        XCTAssertEqual(h.relayCodec.received, 4) // REQUEST, one, two, three
    }

    func testReceiveDeliversInOrderAsURLSessionMessages() async throws {
        let h = try attachedAndOpen()
        try h.relaySends(Envelope.flagText, Array("hi".utf8))
        try h.relaySends(0, [0x0a])
        guard case .string("hi") = try await task.receive() else { return XCTFail() }
        guard case .data(let d) = try await task.receive() else { return XCTFail() }
        XCTAssertEqual(d, Data([0x0a]))
    }

    func testAWaitingReceiveIsAnsweredWhenAMessageArrives() throws {
        let h = try attachedAndOpen()
        let got = expectation(description: "received")
        task.receive { result in
            if case .success(.string("late")) = result { got.fulfill() }
        }
        try h.relaySends(Envelope.flagText, Array("late".utf8))
        wait(for: [got], timeout: 2)
    }

    func testResponseCarriesTheUpstreamStatusAndHeaders() throws {
        _ = try attachedAndOpen(headers: #","headers":{"sec-websocket-protocol":"chat"}"#)
        let r = task.response as? HTTPURLResponse
        XCTAssertEqual(r?.statusCode, 101)
        XCTAssertEqual(r?.value(forHTTPHeaderField: "Sec-WebSocket-Protocol"), "chat")
    }

    func testACleanCloseSetsCloseCodeAndReceiveThrowsNotConnected() async throws {
        let h = try attachedAndOpen()
        h.connection.socketDidClose(code: 1001, reason: "going away")
        XCTAssertEqual(task.closeCode, .goingAway)
        XCTAssertEqual(task.closeReason, Data("going away".utf8))
        do {
            _ = try await task.receive()
            XCTFail("expected a throw")
        } catch let e as POSIXError {
            XCTAssertEqual(e.code, .ENOTCONN)
        }
    }

    func testMessagesThatArrivedBeforeTheEndAreStillDelivered() async throws {
        let h = try attachedAndOpen()
        try h.relaySends(Envelope.flagText, Array("last words".utf8))
        h.connection.socketDidClose(code: 1000, reason: "target_closed")
        guard case .string("last words") = try await task.receive() else { return XCTFail() }
        do { _ = try await task.receive(); XCTFail("expected a throw") } catch {}
    }

    func testARelayErrorThrowsRelayErrorWithItsCodeAndToken() async throws {
        let h = try attachedAndOpen()
        h.connection.receive(h.frame(.error, 0, ErrorFrame(code: 487, reason: "rekey_overdue").bytes))
        do {
            _ = try await task.receive()
            XCTFail("expected a throw")
        } catch SocketXError.relayError(let code, let token, _) {
            XCTAssertEqual(code, 487)
            XCTAssertEqual(token, "rekey_overdue")
        }
        XCTAssertEqual(task.closeCode, .invalid)
    }

    func testANetworkFailureIsThrownAsURLSessionRaisedIt() async throws {
        let h = try attachedAndOpen()
        h.connection.socketDidFail(URLError(.networkConnectionLost))
        do {
            _ = try await task.receive()
            XCTFail("expected a throw")
        } catch let e as URLError {
            XCTAssertEqual(e.code, .networkConnectionLost)
        }
    }

    func testSendAfterTheEndFailsNotConnected() throws {
        let h = try attachedAndOpen()
        h.connection.socketDidClose(code: 1000, reason: "")
        XCTAssertEqual((sendSync(.string("late")) as? POSIXError)?.code, .ENOTCONN)
    }

    func testAMessageOverTheRelayLimitThrowsMessageTooLarge() throws {
        let h = FakeHandle(listener: task, maxMessageBytes: 10)
        task.attach(h)
        try h.open()
        guard case .messageTooLarge? = sendSync(.data(Data(count: 11))) as? SocketXError else { return XCTFail() }
    }

    func testACancelWithCodeBeforeTheConnectionExistsIsAppliedWhenItDoes() throws {
        task.cancel(with: .normalClosure, reason: Data("bye".utf8))
        let h = FakeHandle(listener: task)
        try h.connection.start()
        task.attach(h)
        XCTAssertEqual(h.sink.closed?.0, 1000)
        XCTAssertEqual(h.sink.closed?.1, "bye")
    }

    func testACancelBeforeTheConnectionExistsEndsWithCancelled() async throws {
        task.cancel()
        do { _ = try await task.receive(); XCTFail() } catch let e as URLError { XCTAssertEqual(e.code, .cancelled) }
        let h = FakeHandle(listener: task)
        task.attach(h)
        XCTAssertTrue(h.cancelled)
    }

    func testAnOpenThatOutrunsAttachIsCompletedByAttach() throws {
        var sent: Error??
        task.send(.string("early")) { sent = $0 }
        let h = FakeHandle(listener: task)
        try h.open() // the open arrives before attach
        XCTAssertNil(sent as Any?)
        task.attach(h)
        XCTAssertNotNil(sent)
        XCTAssertEqual(try h.relayReceived(), ["text:early"])
        XCTAssertNotNil(task.response)
    }

    func testOpenedReturnsTheBackendResponseOnceItAccepts() async throws {
        let h = FakeHandle(listener: task)
        task.attach(h)
        async let response = task.opened()
        try h.open(headers: #","headers":{"x-a":"1"}"#)
        let r = try await response as? HTTPURLResponse
        XCTAssertEqual(r?.statusCode, 101)
        XCTAssertEqual(r?.value(forHTTPHeaderField: "x-a"), "1")
        // After the open it returns at once.
        _ = try await task.opened()
    }

    func testOpenedThrowsWhatEndedTheTaskFirst() async throws {
        task.cancel()
        do { _ = try await task.opened(); XCTFail("expected a throw") } catch let e as URLError {
            XCTAssertEqual(e.code, .cancelled)
        }
    }

    func testPublicErrorsMapEveryFrameFailure() {
        XCTAssertEqual(SocketXWebSocketTask.publicError(FrameFailure.refused(status: 403)) as? SocketXError, .upstreamRefused(status: 403))
        XCTAssertEqual(SocketXWebSocketTask.publicError(FrameFailure.protocolViolation("x")) as? SocketXError, .protocolError("x"))
        XCTAssertEqual(SocketXWebSocketTask.publicError(FrameFailure.codec("y")) as? SocketXError, .codecError("y"))
        XCTAssertEqual(SocketXError.relayError(code: 502, token: "upstream_connect_failed", message: "").errorDescription,
                       "relay error 502 upstream_connect_failed")
        let refused = SocketXError.clientCertificateRefused(token: "handshake_refused", message: "m")
        XCTAssertEqual(SocketXWebSocketTask.publicError(FrameFailure.tls(refused)) as? SocketXError, refused)
        XCTAssertEqual(refused.errorDescription, "client certificate refused, handshake_refused: m")
    }

    func testThe484ClientCertificateReasonsAreClientCertificateRefused() {
        for reason in ["client_cert_required", "client_cert_forbidden", "authz_revoked"] {
            let failure = FrameFailure.relay(RelayError(code: 484, reason: reason, message: "why"))
            XCTAssertEqual(SocketXWebSocketTask.publicError(failure) as? SocketXError,
                           .clientCertificateRefused(token: reason, message: "why"))
        }
        // Another 484 reason stays a relay error, and 4087 keeps its reconnect meaning.
        XCTAssertEqual(SocketXWebSocketTask.publicError(FrameFailure.relay(RelayError(code: 484, reason: "target_forbidden", message: "")))
                        as? SocketXError, .relayError(code: 484, token: "target_forbidden", message: ""))
        let overdue = FrameFailure.fromClose(code: 4087, reason: "rekey_overdue", peer: nil)!
        XCTAssertEqual(SocketXWebSocketTask.publicError(overdue) as? SocketXError,
                       .relayError(code: 487, token: "rekey_overdue", message: "rekey_overdue"))
    }

    func testClose4084AfterTheOpenIsAClientCertificateRefusal() async throws {
        let h = try attachedAndOpen()
        h.connection.socketDidClose(code: 4084, reason: "authz_revoked")
        do {
            _ = try await task.receive()
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? SocketXError, .clientCertificateRefused(token: "authz_revoked", message: ""))
        }
    }

    func testAnErrorFrame484AuthzRevokedIsAClientCertificateRefusal() async throws {
        let h = try attachedAndOpen()
        h.connection.receive(h.frame(.error, 0, ErrorFrame(code: 484, reason: "authz_revoked", message: "revoked").bytes))
        do {
            _ = try await task.receive()
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? SocketXError, .clientCertificateRefused(token: "authz_revoked", message: "revoked"))
        }
    }
}
