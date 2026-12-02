import XCTest
@testable import SocketXWire

/// `vectors/envelope.json`, read as the specification rather than restated.
final class EnvelopeVectorTests: XCTestCase {

    func testEveryCase() throws {
        let cases = try SpecVectors.array("envelope.json")
        var accepted = 0
        var rejected = 0

        for c in cases {
            let name = c["name"] as? String ?? "?"
            let bytes = try SpecVectors.hex(c["hex"] as? String ?? "")

            if let token = c["error"] as? String {
                rejected += 1
                assertWireError(token, name) { _ = try Envelope.read(bytes) }
                continue
            }

            accepted += 1
            let envelope = try Envelope.read(bytes)
            guard let expect = c["expect"] as? [String: Any] else {
                XCTFail("\(name): no expect block"); continue
            }
            XCTAssertEqual(expect["kind"] as? Int, Int(envelope.kind.rawValue), "\(name): kind")
            XCTAssertEqual(expect["flags"] as? Int, Int(envelope.flags), "\(name): flags")
            XCTAssertEqual(expect["length"] as? Int, Int(envelope.length), "\(name): length")
            XCTAssertEqual(expect["version"] as? Int, Int(Envelope.version), "\(name): version")

            // Round trip: what we parsed must re-encode to the same bytes, which is what
            // makes this a codec test rather than a parser test.
            XCTAssertEqual(
                SpecVectors.toHex(bytes),
                SpecVectors.toHex(envelope.bytes),
                "\(name): round trip"
            )
        }

        // The file is the specification; an empty read would pass every assertion above.
        XCTAssertGreaterThanOrEqual(accepted, 8, "too few accepted cases ran")
        XCTAssertGreaterThanOrEqual(rejected, 5, "too few rejected cases ran")
    }

    /// A frame version 1 prefix is recognised forever and accepted never, and it has its
    /// own token because 478 is the one failure with a prescribed answer.
    func testFrameVersion1IsNamed() throws {
        let legacy: [UInt8] = Envelope.legacySignature + [0x00, 0x20] + [UInt8](repeating: 0, count: 7)
        assertWireError("legacy_signature", "v1 prefix") { _ = try Envelope.read(legacy) }
    }

    /// The check order is normative: a v1 frame has a different byte at offset 3, so
    /// checking the kind first would report the wrong failure for the one case that has a
    /// prescribed answer.
    func testSignatureIsCheckedBeforeKind() throws {
        // A bad signature AND an unassigned kind (0xEE). Signature must win.
        var bytes = [UInt8](repeating: 0, count: 12)
        bytes[0] = 0x00; bytes[1] = 0x00; bytes[2] = 0x00
        bytes[3] = Envelope.version
        bytes[4] = 0xEE
        assertWireError("signature", "signature before kind") { _ = try Envelope.read(bytes) }
    }

    func testVersionIsCheckedBeforeKind() throws {
        var bytes = [UInt8](repeating: 0, count: 12)
        bytes[0] = Envelope.signature[0]; bytes[1] = Envelope.signature[1]; bytes[2] = Envelope.signature[2]
        bytes[3] = 9      // not version 2
        bytes[4] = 0xEE   // and an unassigned kind
        assertWireError("version", "version before kind") { _ = try Envelope.read(bytes) }
    }
}
