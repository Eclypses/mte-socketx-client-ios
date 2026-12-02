import XCTest
@testable import SocketXWire

/// The sections of `vectors/ws.json` that Relay's copy of the codec does not read. The same
/// five suites as the Android library's WsVectorsTest.
final class WsVectorsTests: XCTestCase {

    private func check(_ section: String, _ row: ([String: Any]) throws -> String?) throws {
        guard let rows = try SpecVectors.object("ws.json")[section] as? [[String: Any]], !rows.isEmpty else {
            return XCTFail("ws.json has no \(section) section")
        }
        let failures = try rows.compactMap { r -> String? in
            try row(r).map { "\(r["name"] as? String ?? "?"): \($0)" }
        }
        XCTAssert(failures.isEmpty, failures.joined(separator: "\n"))
    }

    /// nil when the block matched the row's expectation, else what went wrong.
    private func outcome(_ expectError: String?, _ block: () throws -> Void) -> String? {
        do {
            try block()
            return expectError.map { "expected '\($0)', accepted" }
        } catch let e as WsError {
            return e.token == expectError ? nil : "got '\(e.token)', expected \(expectError ?? "success")"
        } catch let e as WireError {
            return e.token == expectError ? nil : "got '\(e.token)', expected \(expectError ?? "success")"
        } catch {
            return "unexpected \(error)"
        }
    }

    private func expected(_ r: [String: Any]) -> String? {
        (r["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    func testEveryFlagsRowOnEveryTransport() throws {
        try check("flags") { r in
            guard let t = Personalization.Transport(rawValue: r["transport"] as! String),
                  let kind = Kind(rawValue: UInt8(r["kind"] as! Int)) else { return "unreadable row" }
            return outcome(expected(r)) {
                try TransportFlags.validate(t, kind: kind, flags: UInt8(r["flags"] as! Int),
                                            length: UInt32(r["length"] as! Int))
            }
        }
    }

    func testEveryMessageRow() throws {
        try check("messages") { r in
            let bytes = try SpecVectors.hex(r["hex"] as! String)
            let max = r["max_frame_bytes"] as? Int ?? .max
            var got: WsMessage.Frame?
            if let failure = outcome(expected(r), { got = try WsMessage.parse(bytes, maxFrameBytes: max) }) {
                return failure
            }
            guard let e = r["expect"] as? [String: Any], let f = got else { return nil }
            if Int(f.envelope.kind.rawValue) != e["kind"] as? Int { return "kind \(f.envelope.kind)" }
            if Int(f.envelope.flags) != e["flags"] as? Int { return "flags \(f.envelope.flags)" }
            if Int(f.envelope.length) != e["length"] as? Int { return "length \(f.envelope.length)" }
            if SpecVectors.toHex(f.payload) != e["payload"] as? String { return "payload \(SpecVectors.toHex(f.payload))" }
            return nil
        }
    }

    func testEveryRunRow() throws {
        try check("runs") { r in
            let frames = r["frames"] as! [[String: Any]]
            var assembler = WsRunAssembler()
            var messages: [WsRunAssembler.Message] = []
            if let failure = outcome(expected(r), {
                for f in frames {
                    let app = try SpecVectors.hex(f["app"] as! String)
                    // The vectors spell a length 0 DATA as an empty app with no flags.
                    if let m = try assembler.accept(flags: UInt8(f["flags"] as! Int), app: app, lengthZero: app.isEmpty) {
                        messages.append(m)
                    }
                }
            }) { return failure }
            guard let e = r["expect"] as? [String: Any] else { return nil }
            if messages.count != e["messages"] as? Int { return "\(messages.count) messages" }
            guard let m = messages.first else { return "no message" }
            if m.text != e["text"] as? Bool { return "text \(m.text)" }
            if SpecVectors.toHex(m.bytes) != e["app"] as? String { return "app \(SpecVectors.toHex(m.bytes))" }
            if m.fragments != e["fragments"] as? Int { return "fragments \(m.fragments)" }
            return nil
        }
    }

    func testNoRelayCodeIsReadOutOfACloseThatDoesNotCarryOne() throws {
        try check("close_codes_not_inverted") { r in
            WsClose.relayCode(fromClose: r["close_code"] as! Int).map { "inverted to \($0)" }
        }
    }

    func testEveryCloseClassifiesAsTheRegistrySays() throws {
        try check("close_classes") { r in
            let info = WsClose.classify(r["close_code"] as! Int)
            if info.kind.rawValue != r["class"] as? String { return "class \(info.kind.rawValue)" }
            if info.relayCode != r["code"] as? Int { return "code \(String(describing: info.relayCode))" }
            return nil
        }
    }
}
