import XCTest
@testable import SocketXWire

/// `vectors/error.json`: the ERROR frame body.
final class ErrorFrameVectorTests: XCTestCase {

    private func payload(code: Int, json: String) -> [UInt8] {
        [UInt8(truncatingIfNeeded: code >> 8), UInt8(truncatingIfNeeded: code)] + Array(json.utf8)
    }

    func testEveryCase() throws {
        let cases = try SpecVectors.array("error.json")
        var accepted = 0, rejected = 0

        for c in cases {
            let name = c["name"] as? String ?? "?"
            let bytes: [UInt8]
            if let hex = c["hex"] as? String {
                bytes = try SpecVectors.hex(hex)
            } else {
                bytes = payload(code: c["code"] as? Int ?? 0, json: c["json"] as? String ?? "")
            }

            if let token = c["error"] as? String {
                rejected += 1
                assertWireError(token, name) { _ = try ErrorFrame.read(bytes) }
                continue
            }

            accepted += 1
            let frame = try ErrorFrame.read(bytes)
            guard let expect = c["expect"] as? [String: Any] else {
                XCTFail("\(name): no expect"); continue
            }
            XCTAssertEqual(c["code"] as? Int, frame.code, "\(name): code")
            XCTAssertEqual(expect["reason"] as? String, frame.reason, "\(name): reason")
            XCTAssertEqual(expect["message"] as? String ?? "", frame.message, "\(name): message")

            if let expectedCause = expect["cause"] as? [String: Any] {
                guard let cause = frame.cause else {
                    XCTFail("\(name): missing cause"); continue
                }
                XCTAssertEqual(expectedCause["code"] as? Int, cause.code, "\(name): cause code")
                XCTAssertEqual(expectedCause["hop"] as? Int, cause.hop, "\(name): cause hop")
                XCTAssertEqual(expectedCause["reason"] as? String, cause.reason, "\(name): cause reason")
            } else {
                XCTAssertNil(frame.cause, "\(name): unexpected cause")
            }

            // A case naming a canonical form pins what a re-serialisation drops: the
            // unknown member is ignored on the way in and absent on the way out.
            if let canonical = c["canonical"] as? String {
                let out = frame.bytes
                XCTAssertEqual(canonical, String(decoding: out[2...], as: UTF8.self), "\(name): canonical")
            }
        }

        // The file is the specification; an empty read would pass every assertion above.
        XCTAssertGreaterThanOrEqual(accepted, 6, "too few accepted error cases ran")
        XCTAssertGreaterThanOrEqual(rejected, 5, "too few rejected error cases ran")
    }

    /// A reason newer than this build's registry is accepted and takes the code's default.
    func testAnUnknownReasonTakesTheCodeDefaultAction() throws {
        let frame = try ErrorFrame.read(payload(code: 477, json: #"{"reason":"frame_shape_v3"}"#))
        XCTAssertEqual(.surface, frame.action)
        XCTAssertEqual(RelayRegistry.defaultAction(for: 477), frame.action)
    }

    /// Same code, opposite actions. This is why behaviour keys on the reason.
    func testOneCodeCarriesTwoActions() throws {
        XCTAssertEqual(
            .surface,
            try ErrorFrame.read(payload(code: 477, json: #"{"reason":"invalid_frame"}"#)).action
        )
        XCTAssertEqual(
            .replacePair,
            try ErrorFrame.read(payload(code: 477, json: #"{"reason":"eof_before_end"}"#)).action
        )
    }

    func testRoundTrip() throws {
        let frame = ErrorFrame(
            code: 502,
            reason: "upstream_response_failed",
            message: "downstream relay rejected the pair",
            cause: .init(code: 470, hop: 2, reason: "pair_not_found")
        )
        XCTAssertEqual(frame, try ErrorFrame.read(frame.bytes))
    }
}

/// The identity types: the token of section 10 and the pair id of section 2.
final class IdentityTests: XCTestCase {

    /// The three spellings are not interchangeable, and each is the only accepted form
    /// where it appears.
    func testPairIdSpellings() throws {
        let id = try PairId(SpecVectors.hex("000102030405060708090a0b0c0d0e0f"))
        XCTAssertEqual("AAECAwQFBgcICQoLDA0ODw", id.text)
        XCTAssertEqual("000102030405060708090a0b0c0d0e0f", id.hex)
        // 16 bytes is 22 base64 characters plus two pad characters that must not be sent.
        XCTAssertEqual(22, id.text.count)
        XCTAssertFalse(id.text.contains("="))
    }

    /// base64**url**, not standard base64. Kyber public keys in the same JSON object are
    /// standard base64 with padding; mixing the two is silent on both sides.
    func testPairIdUsesTheUrlAlphabet() throws {
        let id = try PairId(SpecVectors.hex("fbff00fbff00fbff00fbff00fbff0000"))
        XCTAssertFalse(id.text.contains("+"), id.text)
        XCTAssertFalse(id.text.contains("/"), id.text)
        XCTAssertEqual(id, try PairId.parse(id.text))
    }

    func testPairIdRoundTrips() throws {
        for _ in 0..<50 {
            let id = PairId.random()
            XCTAssertEqual(id, try PairId.parse(id.text))
            XCTAssertEqual(32, id.hex.count)
        }
        // Padding is tolerated on the way in and never emitted on the way out.
        let id = PairId.random()
        XCTAssertEqual(id, try PairId.parse(id.text + "=="))
    }

    func testPairIdRejectsTheWrongShape() throws {
        assertWireError("payload", "15 bytes") { _ = try PairId([UInt8](repeating: 1, count: 15)) }
        assertWireError("payload", "32 bytes") { _ = try PairId([UInt8](repeating: 1, count: 32)) }
        // All zero is the OPEN frame's "no pair" sentinel, so it cannot also be an id.
        assertWireError("payload", "all zero") { _ = try PairId([UInt8](repeating: 0, count: 16)) }
        // The previous generation's 32 random characters decode to 24 bytes, not 16.
        assertWireError("payload", "legacy 32-char id") {
            _ = try PairId.parse("abcdefghijklmnopqrstuvwxyz234567")
        }
    }

    func testPairIdsAreNotRepeated() {
        var seen = Set<String>()
        for _ in 0..<256 { seen.insert(PairId.random().hex) }
        XCTAssertEqual(256, seen.count, "pair ids repeated")
    }

    /// 40 bytes: 16 client id, 8 issued-at, 16 MAC. The text form is 54 characters.
    func testTokenShape() throws {
        let raw = (0..<40).map { UInt8($0) }
        let token = try Token(raw)
        XCTAssertEqual(54, token.text.count)
        XCTAssertEqual(32, token.clientIdHex.count)
        XCTAssertEqual("000102030405060708090a0b0c0d0e0f", token.clientIdHex)
        XCTAssertEqual(token, try Token.parse(token.text))
    }

    func testTokenRejectsTheWrongSize() {
        assertWireError("token", "39 bytes") { _ = try Token([UInt8](repeating: 0, count: 39)) }
        assertWireError("token", "short text") { _ = try Token.parse("abc") }
    }

    /// A token is a bearer credential on the plain hop, so it must never be printed.
    func testTokenNeverPrintsItself() throws {
        let token = try Token((0..<40).map { UInt8($0) })
        XCTAssertFalse(token.description.contains(token.text), token.description)
        XCTAssertTrue(token.description.contains(token.clientIdHex))
    }

    /// Refreshing at a fraction of the life rather than at expiry means a slow auth call
    /// does not strand the pool.
    func testTokenRefreshesBeforeExpiry() throws {
        var raw = [UInt8](repeating: 0, count: 40)
        raw[0] = 1
        let issued: UInt64 = 1_000_000
        for i in 0..<8 { raw[16 + i] = UInt8(truncatingIfNeeded: issued >> (8 * (7 - i))) }
        let token = try Token(raw)
        XCTAssertEqual(issued, token.issuedAt)

        XCTAssertFalse(token.needsRefresh(maxAgeSeconds: 100, now: issued + 79))
        XCTAssertTrue(token.needsRefresh(maxAgeSeconds: 100, now: issued + 80))
    }

    /// One call refreshes every pair the client holds; `drop` names only what to delete.
    /// A client that still sends `pairIds` gets 200 and no effect, silently.
    func testKeepaliveBody() throws {
        let token = try Token((1...40).map { UInt8($0) })
        XCTAssertEqual(#"{"clientId":"\#(token.text)"}"#, Keepalive.body(token: token))

        let drop = PairId.random()
        XCTAssertEqual(
            #"{"clientId":"\#(token.text)","drop":["\#(drop.text)"]}"#,
            Keepalive.body(token: token, drop: [drop.text])
        )
    }
}

/// The MTE profile of section 12, and the settings/probe split that decides whether this
/// client can pair at all.
final class MteProfileTests: XCTestCase {

    private let serverBuild = MteProfile.build(
        version: "4.2.1", tokBytes: 8, drbg: "CTR-AES256-DF", cipher: "AES-256-CTR",
        hash: "SHA-256", verifiers: "CRC32", kyberStrength: 1024, probe: "0011223344556677"
    )

    private let clientBuild = MteProfile.build(
        version: "4.2.1", tokBytes: 8, drbg: "CTR-AES256-DF", cipher: "AES-256-CTR",
        hash: "SHA-256", verifiers: "CRC32", kyberStrength: 1024, probe: "8899aabbccddeeff"
    )

    /// The probe inputs are pinned in the vector file; drifting from it is the bug.
    func testProbeInputsMatchTheVector() throws {
        let v = try SpecVectors.object("probe.json")
        XCTAssertEqual(v["entropy"] as? String, SpecVectors.toHex(MteProfile.probeEntropy))
        XCTAssertEqual(v["nonce"] as? Int, Int(MteProfile.probeNonce))
        XCTAssertEqual(v["personalization"] as? String, MteProfile.probePersonalization)
        XCTAssertEqual(v["operations"] as? Int, MteProfile.probeOperations)
        XCTAssertEqual(v["plaintext"] as? String, SpecVectors.toHex(MteProfile.probePlaintext))
    }

    /// The one that decides whether this client can pair at all. A client build and a
    /// server build produce different probe bytes by design, so comparing whole strings
    /// fails every deployment that is correct. Measured live on Android: the settings
    /// matched byte for byte while the probes differed.
    func testDifferingProbeAloneIsCompatible() {
        let c = clientBuild.compared(toServer: serverBuild)
        XCTAssertTrue(c.compatible, "a probe difference must not block pairing")
        XCTAssertTrue(c.probeDiffers)
        XCTAssertEqual(serverBuild.settings, clientBuild.settings)
        XCTAssertFalse(serverBuild.settings.contains("probe"))
    }

    func testDifferingSettingsAreNotCompatible() {
        let otherCipher = MteProfile.build(
            version: "4.2.1", tokBytes: 8, drbg: "CTR-AES256-DF", cipher: "AES-128-CTR",
            hash: "SHA-256", verifiers: "CRC32", kyberStrength: 1024, probe: "8899aabbccddeeff"
        )
        let c = otherCipher.compared(toServer: serverBuild)
        XCTAssertFalse(c.compatible)
        XCTAssertEqual(["cipher"], c.mismatched)
    }

    /// A member the relay does not advertise is not a disagreement: older relays and
    /// future ones may carry a different set.
    func testASparseServerProfileIsNotAMismatch() {
        XCTAssertTrue(clientBuild.compared(toServer: MteProfile("mte/4.2.1;kyber=1024")).compatible)
    }

    func testAFailedProbeIsRecognised() {
        let broken = MteProfile.build(
            version: "4.2.1", tokBytes: 8, drbg: "CTR-AES256-DF", cipher: "AES-256-CTR",
            hash: "SHA-256", verifiers: "CRC32", kyberStrength: 1024, probe: MteProfile.probeError
        )
        XCTAssertTrue(broken.probeFailed)
        XCTAssertFalse(clientBuild.probeFailed)
    }

    /// The settings are compared as one joined string server-side, so order is load-bearing.
    func testTheMemberOrderIsFixed() {
        XCTAssertEqual(
            "mte/4.2.1;tok=8;drbg=CTR-AES256-DF;cipher=AES-256-CTR;hash=SHA-256;verifiers=CRC32;kyber=1024",
            serverBuild.settings
        )
    }
}
