import XCTest
@testable import SocketXWire

/// `vectors/control.json`: CLOSE, PING, and the canonical form of the OPEN bodies.
final class ControlVectorTests: XCTestCase {

    private func document() throws -> [String: Any] { try SpecVectors.object("control.json") }

    func testCloseVectors() throws {
        guard let rows = try document()["close"] as? [[String: Any]], !rows.isEmpty else {
            return XCTFail("control.json has no close section")
        }
        for row in rows {
            let name = row["name"] as? String ?? "?"
            let bytes = try SpecVectors.hex(row["hex"] as? String ?? "")

            if let token = row["error"] as? String {
                assertWireError(token, name) { _ = try Control.readClose(bytes) }
                continue
            }
            let close = try Control.readClose(bytes)
            guard let expect = row["expect"] as? [String: Any] else {
                XCTFail("\(name): no expect"); continue
            }
            XCTAssertEqual(expect["code"] as? Int, close.code, "\(name): code")
            XCTAssertEqual(expect["reason"] as? String, close.reason, "\(name): reason")

            // Round trip, so a writer that reads correctly cannot still write wrongly.
            XCTAssertEqual(
                SpecVectors.toHex(bytes),
                SpecVectors.toHex(try Control.writeClose(code: close.code, reason: close.reason)),
                "\(name): round trip"
            )
        }
    }

    func testPingVectors() throws {
        guard let rows = try document()["ping"] as? [[String: Any]], !rows.isEmpty else {
            return XCTFail("control.json has no ping section")
        }
        for row in rows {
            let name = row["name"] as? String ?? "?"
            let bytes = try SpecVectors.hex(row["hex"] as? String ?? "")

            if let token = row["error"] as? String {
                assertWireError(token, name) { _ = try Control.readPing(bytes) }
                continue
            }
            // PONG echoes the payload exactly; anything else breaks the liveness check.
            XCTAssertEqual(
                row["expect"] as? String,
                SpecVectors.toHex(try Control.readPing(bytes)),
                name
            )
        }
    }

    /// The OPEN and OPEN_ACK bodies are canonical JSON like everything else, including
    /// the nested `pair` object -- a nested object that kept its input order would make
    /// the same body encode two ways.
    ///
    /// Their required members are structural: the vectors refuse an OPEN missing `pair`,
    /// `host` or `clientId`, and they name every one of these failures `payload` rather
    /// than `metadata`, because these are frame payloads.
    func testOpenBodiesAreCanonicalized() throws {
        for (section, canonicalize) in [
            ("open", OpenBody.canonicalizeOpen),
            ("open_ack", OpenBody.canonicalizeOpenAck),
        ] as [(String, (String) throws -> String)] {
            guard let rows = try document()[section] as? [[String: Any]], !rows.isEmpty else {
                return XCTFail("control.json has no \(section) section")
            }
            for row in rows {
                let name = "\(section): \(row["name"] as? String ?? "?")"
                let input = row["input"] as? String ?? ""

                if let token = row["error"] as? String {
                    assertWireError(token, name) { _ = try canonicalize(input) }
                    continue
                }
                XCTAssertEqual(row["canonical"] as? String, try canonicalize(input), name)
            }
        }
    }

    /// A duplicate key is a metadata fault to the JSON reader and a payload fault on a
    /// frame. The vectors name the frame's view.
    func testADuplicateKeyInAnOpenBodyIsAPayloadFault() {
        assertWireError("payload", "duplicate host") {
            _ = try OpenBody.canonicalizeOpen(#"{"pair":{},"host":"a","host":"b","clientId":"t"}"#)
        }
    }

    /// `4000 + code - 400` puts 470..490 in 4070..4090, inside the RFC 6455 application
    /// range. Outside it a browser closes the socket with a protocol error instead.
    func testWebSocketCloseCodeMapping() {
        XCTAssertEqual(4070, Control.closeCode(forRelayCode: 470))
        XCTAssertEqual(4090, Control.closeCode(forRelayCode: 490))
        for code in 470...490 {
            XCTAssertTrue((4000...4999).contains(Control.closeCode(forRelayCode: code)), "\(code)")
        }
    }

    /// The reason is bounded at 123 bytes, which is what fits a WebSocket close frame
    /// alongside its two-byte code.
    func testCloseReasonIsBounded() throws {
        let tooLong = String(repeating: "x", count: Control.maxCloseReasonBytes + 1)
        assertWireError("payload", "writing an oversized reason") {
            _ = try Control.writeClose(code: 1000, reason: tooLong)
        }
    }
}
