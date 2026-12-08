import XCTest
@testable import SocketXWire

/// `vectors/ws.json`: the relay-code to WebSocket close-code mapping.
///
/// Only the close-code tables are read here, because the mapping is the only part of this
/// file the codec implements. The rest -- per-transport flag rules, one frame per message,
/// fragment runs and close classes -- describes the WebSocket transport and is SocketX's to
/// adopt with the codec. Its HTTP flag rows included: nothing here yet refuses MORE, TEXT or
/// HALF on an HTTP DATA, which the spec makes a `payload` error. Deferred past 5.3.0.
final class WsVectorTests: XCTestCase {

    private func rows(_ section: String) throws -> [[String: Any]] {
        guard let rows = try SpecVectors.object("ws.json")[section] as? [[String: Any]],
              !rows.isEmpty else {
            throw XCTSkip("ws.json has no \(section) section")
        }
        return rows
    }

    /// Every relay code in the mapped window, registered or not, lands at `4000 + code - 400`.
    func testCloseCodes() throws {
        for row in try rows("close_codes") {
            let name = row["name"] as? String ?? "?"
            guard let code = row["code"] as? Int, let close = row["close_code"] as? Int else {
                XCTFail("\(name): malformed row"); continue
            }
            XCTAssertEqual(close, Control.closeCode(forRelayCode: code), name)
        }
    }

    /// A code outside the window has no application close code of its own and closes as
    /// 1011, internal error -- never as a number outside the RFC 6455 application range.
    func testCloseCodesOutOfDomain() throws {
        for row in try rows("close_codes_out_of_domain") {
            let name = row["name"] as? String ?? "?"
            guard let code = row["code"] as? Int, let close = row["close_code"] as? Int else {
                XCTFail("\(name): malformed row"); continue
            }
            XCTAssertEqual(close, Control.closeCode(forRelayCode: code), name)
        }
    }
}
