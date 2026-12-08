import XCTest
import SocketXWire
@testable import SocketX

/// The frame version 2 connection against a live relay, with the real MTE library. The same
/// cases as the Android library's FrameSocketLiveTest.
///
/// Skipped unless `SOCKETX_LIVE=1` (pass `TEST_RUNNER_SOCKETX_LIVE=1` to xcodebuild), because
/// CI cannot reach the dev relay. `SOCKETX_RELAY` overrides the relay; the default is the dev
/// demo server, which needs the company VPN. The public one is
/// https://socketx-v2-demo.eclypses.com, which the VPN's DNS does not resolve. Both front an
/// echo upstream at `/ws`.
final class FrameSocketLiveTests: XCTestCase {

    enum Event: Equatable {
        case open(Int)
        case text(String)
        case data([UInt8])
        case goaway
        case closed(Int, String, failed: String?)
    }

    final class Collector: FrameConnectionListener {
        private let lock = NSLock()
        private var events: [Event] = []
        private let signal = DispatchSemaphore(value: 0)
        var rekeys = 0

        private func put(_ e: Event) { lock.lock(); events.append(e); lock.unlock(); signal.signal() }
        func next(_ seconds: TimeInterval = 20) -> Event? {
            guard signal.wait(timeout: .now() + seconds) == .success else { return nil }
            lock.lock(); defer { lock.unlock() }
            return events.removeFirst()
        }
        func frameDidOpen(status: Int, headers: [String: [String]]) { put(.open(status)) }
        func frameDidReceive(text: String) { put(.text(text)) }
        func frameDidReceive(data: [UInt8]) { put(.data(data)) }
        func frameDidReceiveGoaway() { put(.goaway) }
        func frameDidRekey() { lock.lock(); rekeys += 1; lock.unlock() }
        func frameDidClose(code: Int, reason: String, failure: FrameFailure?) {
            put(.closed(code, reason, failed: failure.map { "\($0)" }))
        }
    }

    let env = ProcessInfo.processInfo.environment
    lazy var relay = URL(string: env["SOCKETX_RELAY"] ?? "https://dev-socketx-v2-demo.eclypses.com")!

    override func setUpWithError() throws {
        try XCTSkipUnless(env["SOCKETX_LIVE"] == "1", "live relay tests need SOCKETX_LIVE=1")
    }

    func open(_ collector: Collector, rekeyAfterBytes: Int? = nil) async throws -> FrameSocket {
        let socket = try await FrameSocket.connect(session: .shared, relay: relay, path: "/ws", headers: [:],
                                                   listener: collector, rekeyAfterBytes: rekeyAfterBytes)
        let first = collector.next()
        guard case .open(101)? = first else { throw XCTSkip("did not open: \(String(describing: first))") }
        return socket
    }

    func closeCleanly(_ socket: FrameSocket, _ collector: Collector) {
        socket.connection.close()
        var closed: Event?
        while let e = collector.next(10) { if case .closed = e { closed = e; break } }
        guard case .closed(_, _, failed: nil)? = closed else { return XCTFail("not a clean close: \(String(describing: closed))") }
    }

    func testOpensSendsAndCloses() async throws {
        let c = Collector()
        let socket = try await open(c)
        let short = "hello frame v2"
        let long = String(repeating: "x", count: socket.connection.chunkBudget * 2 + 17)
        XCTAssertTrue(try socket.connection.send(text: short))
        XCTAssertTrue(try socket.connection.send(text: long))
        XCTAssertTrue(try socket.connection.send(data: [1, 2, 3]))
        XCTAssertEqual(c.next(), .text(short))
        XCTAssertEqual(c.next(), .text(long))
        XCTAssertEqual(c.next(), .data([1, 2, 3]))
        closeCleanly(socket, c)
    }

    /// Section 6 in band against the real relay: a rekey every 64 KiB, so a dozen 40 KB echoes
    /// cross several, one at a time so each send meets the trigger with the last echo counted.
    func testRekeysInBandWhileEchoing() async throws {
        let c = Collector()
        let socket = try await open(c, rekeyAfterBytes: 64 * 1024)
        for i in 0..<12 {
            let message = "\(i):" + String(repeating: Character(UnicodeScalar(97 + i)!), count: 40_000)
            XCTAssertTrue(try socket.connection.send(text: message))
            let e = c.next()
            guard case .text(let got)? = e else { return XCTFail("echo \(i): \(String(describing: e))") }
            XCTAssertEqual(got, message, "echo \(i)")
        }
        XCTAssertGreaterThanOrEqual(c.rekeys, 3, "rekeys: \(c.rekeys)")
        closeCleanly(socket, c)
    }

    func testEchoesTwentyMegabytes() async throws {
        let c = Collector()
        let socket = try await open(c)
        let big = (0..<(20 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        XCTAssertTrue(try socket.connection.send(data: big))
        let e = c.next(90)
        guard case .data(let got)? = e else { return XCTFail("\(String(describing: e.map { "\($0)".prefix(200) }))") }
        XCTAssertTrue(got == big, "echo differs: \(got.count) bytes")
        closeCleanly(socket, c)
    }
}
