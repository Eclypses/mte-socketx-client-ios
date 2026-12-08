import XCTest
@testable import SocketX

/// The public API against a live relay, written the way an app writes URLSessionWebSocketTask
/// code: create the task, `resume()`, `send`, a `receive()` loop, `cancel(with:reason:)`.
///
/// Skipped unless `SOCKETX_LIVE=1` (pass `TEST_RUNNER_SOCKETX_LIVE=1` to xcodebuild).
/// `SOCKETX_URL` overrides the socket URL; the default is the dev demo relay (company VPN).
final class SocketXClientLiveTests: XCTestCase {

    let env = ProcessInfo.processInfo.environment

    override func setUpWithError() throws {
        try XCTSkipUnless(env["SOCKETX_LIVE"] == "1", "live relay tests need SOCKETX_LIVE=1")
    }

    func testEchoesThroughTheURLSessionShape() async throws {
        let url = URL(string: env["SOCKETX_URL"] ?? "wss://dev-socketx-v2-demo.eclypses.com/ws")!
        let task = SocketXClient(session: .shared).webSocketTask(with: url)

        // Sent before resume, as URLSessionWebSocketTask allows; it must arrive first.
        task.send(.string("sent early")) { XCTAssertNil($0) }
        task.resume()

        guard case .string("sent early") = try await task.receive() else { return XCTFail("early echo") }
        try await task.send(.string("hello"))
        guard case .string("hello") = try await task.receive() else { return XCTFail("text echo") }
        try await task.send(.data(Data([1, 2, 3])))
        guard case .data(let d) = try await task.receive() else { return XCTFail("binary echo") }
        XCTAssertEqual(d, Data([1, 2, 3]))
        XCTAssertEqual((task.response as? HTTPURLResponse)?.statusCode, 101)

        task.cancel(with: .normalClosure, reason: nil)
        do {
            _ = try await task.receive()
            XCTFail("receive after close should throw")
        } catch let e as POSIXError {
            XCTAssertEqual(e.code, .ENOTCONN)
        }
        XCTAssertEqual(task.closeCode, .normalClosure)
    }

    /// The room server greets each socket, then echoes. One connection per iteration, the way the
    /// demo app reconnects; a lost echo was once seen in the Release demo and not reproduced.
    func testRepeatedConnectGreetSendEcho() async throws {
        let relay = env["SOCKETX_RELAY"] ?? "wss://dev-socketx-v2-demo.eclypses.com"
        for i in 0..<30 {
            let task = SocketXClient(session: .shared).webSocketTask(with: URL(string: relay)!)
            task.resume()
            guard case .string(let welcome) = try await task.receive() else { return XCTFail("welcome \(i)") }
            XCTAssertTrue(welcome.hasPrefix("Welcome"), "iteration \(i): \(welcome)")
            try await task.send(.string("echo \(i)"))
            guard case .string("echo \(i)") = try await task.receive() else { return XCTFail("echo \(i)") }
            task.cancel(with: .normalClosure, reason: nil)
        }
    }

    /// One socket in each of the room server's text rooms, all at once: each gets its own
    /// messages, in order, and nothing from the others. (Members of one room share messages;
    /// a named room prefixes its echo with `[room]: `.)
    func testConcurrentConnectionsStaySeparate() async throws {
        let relay = env["SOCKETX_RELAY"] ?? "wss://dev-socketx-v2-demo.eclypses.com"
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (i, room) in ["", "/dogs", "/cats", "/fish"].enumerated() {
                group.addTask {
                    let url = URL(string: relay + room)!
                    let task = SocketXClient(session: .shared).webSocketTask(with: url)
                    task.resume()
                    guard case .string(let welcome) = try await task.receive(), welcome.hasPrefix("Welcome") else {
                        return XCTFail("welcome \(i)")
                    }
                    for n in 0..<10 {
                        try await task.send(.string("socket \(i) message \(n)"))
                        guard case .string(let echo) = try await task.receive() else { return XCTFail("echo \(i)/\(n)") }
                        let prefix = room.isEmpty ? "" : "[\(room.dropFirst())]: "
                        XCTAssertEqual(echo, "\(prefix)socket \(i) message \(n)")
                    }
                    task.cancel(with: .normalClosure, reason: nil)
                }
            }
            try await group.waitForAll()
        }
    }

    /// Silent for longer than the relay's idle timeout (90 s on both Eclypses relays): answering the
    /// relay's PINGs must keep the connection open. Takes 150 s, so it also needs SOCKETX_IDLE=1.
    func testSurvivesIdlingPastTheRelayTimeout() async throws {
        try XCTSkipUnless(env["SOCKETX_IDLE"] == "1", "the idle test needs SOCKETX_IDLE=1")
        let relay = env["SOCKETX_RELAY"] ?? "wss://dev-socketx-v2-demo.eclypses.com"
        let task = SocketXClient(session: .shared).webSocketTask(with: URL(string: relay)!)
        task.resume()
        guard case .string(let welcome) = try await task.receive(), welcome.hasPrefix("Welcome") else {
            return XCTFail("welcome")
        }
        try await Task.sleep(nanoseconds: 150 * 1_000_000_000)
        try await task.send(.string("still here"))
        guard case .string("still here") = try await task.receive() else { return XCTFail("echo after idle") }
        task.cancel(with: .normalClosure, reason: nil)
    }

    /// A network that drops without closing the socket. Needs SOCKETX_DEAD=1 and the path cut
    /// from outside once the log says so (on a simulator, drop the VPN under the dev relay). It
    /// must surface as a network failure within twice the ping interval plus a tick: the watchdog's
    /// `URLError(.timedOut)` if writes vanish, or the platform's error if the client's own PING
    /// fails first. Dropping the VPN gave `POSIXError` 49 (no route) about 15 s after the cut.
    func testASilentlyDeadNetworkIsNoticed() async throws {
        try XCTSkipUnless(env["SOCKETX_DEAD"] == "1", "the dead-network test needs SOCKETX_DEAD=1")
        let relay = env["SOCKETX_RELAY"] ?? "wss://dev-socketx-v2-demo.eclypses.com"
        let task = SocketXClient(session: .shared).webSocketTask(with: URL(string: relay)!)
        task.resume()
        guard case .string(let welcome) = try await task.receive(), welcome.hasPrefix("Welcome") else {
            return XCTFail("welcome")
        }
        NSLog("SOCKETX-DEAD: CONNECTED, cut the network now")
        let started = Date()
        do {
            _ = try await task.receive()
            XCTFail("expected the connection to fail")
        } catch {
            let seconds = Date().timeIntervalSince(started)
            NSLog("SOCKETX-DEAD: after %d s: %@", Int(seconds), "\(error)")
            XCTAssertFalse(error is SocketXError, "a dead network is a network failure: \(error)")
            XCTAssertLessThan(seconds, 120, "the cut must be noticed within twice the ping interval")
        }
    }

    func testAnUnreachableRelayThrowsTheURLSessionError() async throws {
        let task = SocketXClient().webSocketTask(with: URL(string: "wss://no-such-relay.invalid/ws")!)
        task.resume()
        do {
            _ = try await task.receive()
            XCTFail("expected a throw")
        } catch let e as URLError {
            XCTAssertEqual(e.code, .cannotFindHost)
        }
    }
}
