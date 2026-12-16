import XCTest
@testable import SocketXWire

/// `vectors/request.json`, `vectors/response.json` and `vectors/data.json`.
final class FrameVectorTests: XCTestCase {

    func testRequestVectors() throws {
        let cases = try SpecVectors.array("request.json")
        var accepted = 0, rejected = 0

        for c in cases {
            let name = c["name"] as? String ?? "?"
            let bytes = try SpecVectors.hex(c["hex"] as? String ?? "")

            if let token = c["error"] as? String {
                rejected += 1
                assertWireError(token, name) { _ = try RequestFrame.read(bytes) }
                continue
            }

            accepted += 1
            let frame = try RequestFrame.read(bytes)
            guard let expect = c["expect"] as? [String: Any] else {
                XCTFail("\(name): no expect block"); continue
            }
            XCTAssertEqual(expect["mteType"] as? Int, Int(frame.mteType.rawValue), "\(name): mteType")
            XCTAssertEqual(expect["method"] as? Int, Int(frame.methodByte), "\(name): method")
            XCTAssertEqual(expect["pairId"] as? String, SpecVectors.toHex(frame.pairId), "\(name): pairId")
            XCTAssertEqual(expect["token"] as? String, SpecVectors.toHex(frame.token), "\(name): token")
            XCTAssertEqual(expect["metadata"] as? String, SpecVectors.toHex(frame.metadata), "\(name): metadata")
            if let connection = expect["connection"] as? Bool {
                XCTAssertEqual(connection, frame.isConnection, "\(name): connection")
            }

            // Round trip: a parser that reads correctly and writes differently is still
            // a codec that cannot talk to the relay.
            XCTAssertEqual(
                SpecVectors.toHex(bytes),
                SpecVectors.toHex(frame.bytes),
                "\(name): round trip"
            )
        }

        XCTAssertGreaterThanOrEqual(accepted, 3, "too few accepted request cases ran")
        XCTAssertGreaterThanOrEqual(rejected, 5, "too few rejected request cases ran")
    }

    func testResponseVectors() throws {
        let cases = try SpecVectors.array("response.json")
        var accepted = 0, rejected = 0

        for c in cases {
            let name = c["name"] as? String ?? "?"
            let bytes = try SpecVectors.hex(c["hex"] as? String ?? "")

            if let token = c["error"] as? String {
                rejected += 1
                assertWireError(token, name) { _ = try ResponseFrame.read(bytes) }
                continue
            }

            accepted += 1
            let frame = try ResponseFrame.read(bytes)
            guard let expect = c["expect"] as? [String: Any] else {
                XCTFail("\(name): no expect block"); continue
            }
            XCTAssertEqual(expect["status"] as? Int, frame.status, "\(name): status")
            XCTAssertEqual(expect["metadata"] as? String, SpecVectors.toHex(frame.metadata), "\(name): metadata")
            XCTAssertEqual(
                SpecVectors.toHex(bytes),
                SpecVectors.toHex(frame.bytes),
                "\(name): round trip"
            )
        }

        XCTAssertGreaterThanOrEqual(accepted, 2, "too few accepted response cases ran")
        XCTAssertGreaterThanOrEqual(rejected, 2, "too few rejected response cases ran")
    }

    /// The DATA flags binding: the plaintext is the flags byte then the application
    /// bytes. That is what puts END inside the ciphertext, so an on-path party cannot
    /// turn a truncation into a clean completion.
    func testDataPlaintextVectors() throws {
        let doc = try SpecVectors.object("data.json")

        guard let plaintextRows = doc["plaintext"] as? [[String: Any]], !plaintextRows.isEmpty else {
            return XCTFail("data.json has no plaintext section")
        }
        for row in plaintextRows {
            let name = row["name"] as? String ?? "?"
            let flags = UInt8(row["flags"] as? Int ?? 0)
            let app = try SpecVectors.hex(row["app"] as? String ?? "")
            XCTAssertEqual(
                row["plaintext"] as? String,
                SpecVectors.toHex(DataPlaintext.build(flags: flags, app: app)),
                "\(name): build"
            )
        }

        guard let splitRows = doc["split"] as? [[String: Any]], !splitRows.isEmpty else {
            return XCTFail("data.json has no split section")
        }
        for row in splitRows {
            let name = row["name"] as? String ?? "?"
            let plaintext = try SpecVectors.hex(row["plaintext"] as? String ?? "")
            let want = UInt8(row["want"] as? Int ?? 0)

            if let token = row["error"] as? String {
                assertWireError(token, name) { _ = try DataPlaintext.split(plaintext, envelopeFlags: want) }
                continue
            }
            XCTAssertEqual(
                row["app"] as? String,
                SpecVectors.toHex(try DataPlaintext.split(plaintext, envelopeFlags: want)),
                "\(name): split"
            )
        }
    }

    /// A method byte outside 0...8 and 255 is refused "before any decoder is touched".
    /// Rejecting late would cost a codec operation on a frame that was never going to be
    /// delivered, and the counts never recover.
    func testMethodByteIsRefusedBeforeAnyDecode() throws {
        var bytes = [UInt8]()
        bytes.append(MteType.mke.rawValue)
        bytes.append(9)                                   // not a method
        bytes.append(contentsOf: [UInt8](repeating: 1, count: 16))
        bytes.append(contentsOf: [0x00, 0x00])            // no token
        bytes.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        bytes.append(0xAA)
        assertWireError("payload", "method byte 9") { _ = try RequestFrame.read(bytes) }
    }
}
