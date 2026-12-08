import XCTest
@testable import SocketXWire

/// `vectors/registry.json`, measured **in both directions**.
///
/// One direction alone is not enough and that is the whole point of this file. Checking
/// only that every vector row exists here would pass a table that invented extra rows;
/// checking only that every row here exists upstream would pass a table missing half the
/// registry. Five rows in the Android table were wrong until this test was written in
/// both directions, all five from reading section 5's prose into an action token.
final class RegistryVectorTests: XCTestCase {

    private func document() throws -> [String: Any] { try SpecVectors.object("registry.json") }

    /// Every registered code and reason maps to the action the registry names.
    func testEveryRegisteredReasonHasTheRightAction() throws {
        guard let codes = try document()["codes"] as? [[String: Any]], !codes.isEmpty else {
            return XCTFail("registry.json has no codes")
        }

        var rows = 0
        for entry in codes {
            guard let code = entry["code"] as? Int else { continue }
            guard let reasons = entry["reasons"] as? [[String: Any]] else { continue }
            for r in reasons {
                guard let reason = r["reason"] as? String,
                      let action = r["action"] as? String else { continue }
                rows += 1
                XCTAssertEqual(
                    action,
                    RelayRegistry.action(code: code, reason: reason).token,
                    "\(code) \(reason)"
                )
            }
        }
        XCTAssertGreaterThanOrEqual(rows, 30, "too few registry rows checked")
    }

    /// The other direction: this table invents nothing the registry does not carry.
    func testThisTableInventsNothing() throws {
        guard let codes = try document()["codes"] as? [[String: Any]] else {
            return XCTFail("registry.json has no codes")
        }

        var upstream = [Int: Set<String>]()
        for entry in codes {
            guard let code = entry["code"] as? Int,
                  let reasons = entry["reasons"] as? [[String: Any]] else { continue }
            upstream[code] = Set(reasons.compactMap { $0["reason"] as? String })
        }

        for code in RelayRegistry.codes {
            guard let theirs = upstream[code] else {
                XCTFail("this table carries code \(code), the registry does not")
                continue
            }
            let extra = RelayRegistry.reasons(for: code).subtracting(theirs)
            XCTAssertTrue(extra.isEmpty, "code \(code) carries reasons the registry does not: \(extra.sorted())")
        }

        // And nothing upstream is missing here.
        for (code, reasons) in upstream {
            let missing = reasons.subtracting(RelayRegistry.reasons(for: code))
            XCTAssertTrue(missing.isEmpty, "code \(code) is missing registry reasons: \(missing.sorted())")
        }
    }

    /// What an unregistered *reason* resolves to.
    ///
    /// The rows carry a placeholder reason no build knows, and they deliberately include
    /// unregistered **codes** too (404, 491, 559): under a registered code the answer is
    /// that code's default, and under an unregistered one it is `surface`, because
    /// nothing is known and a pair is never replaced on a guess. Both paths go through
    /// the same call, which is why this asserts on `action(code:reason:)` rather than on
    /// the stored defaults.
    func testAnUnregisteredReasonResolvesCorrectly() throws {
        guard let defaults = try document()["action_defaults"] as? [[String: Any]] else {
            return XCTFail("registry.json has no action_defaults")
        }
        var rows = 0
        for entry in defaults {
            // The first row is prose, not a case.
            guard let code = entry["code"] as? Int,
                  let reason = entry["reason"] as? String,
                  let action = entry["action"] as? String else { continue }
            rows += 1
            XCTAssertEqual(
                action,
                RelayRegistry.action(code: code, reason: reason).token,
                "\(code) \(reason)"
            )
        }
        XCTAssertGreaterThanOrEqual(rows, 10, "too few action-default rows checked")
    }

    /// An unregistered code has no default at all and surfaces.
    func testUnregisteredCodesSurface() throws {
        guard let codes = try document()["unregistered_codes"] as? [Int], !codes.isEmpty else {
            return XCTFail("registry.json has no unregistered_codes")
        }
        for code in codes {
            XCTAssertFalse(RelayRegistry.codes.contains(code), "\(code) must not be registered")
            XCTAssertNil(RelayRegistry.defaultAction(for: code), "\(code) must have no default")
            XCTAssertEqual(.surface, RelayRegistry.action(code: code, reason: "anything"), "\(code)")
        }
    }

    /// The action tokens this build knows are exactly the ones the registry names.
    func testActionTokensMatch() throws {
        guard let actions = try document()["actions"] as? [String], !actions.isEmpty else {
            return XCTFail("registry.json has no actions")
        }
        let upstream = Set(actions)
        let ours = Set(RelayAction.allCases.map(\.token))
        XCTAssertEqual(upstream, ours, "action tokens differ")
    }

    /// The retired 559..569 codes must not have crept back in. They are the previous
    /// generation's range, and the whole reason behaviour now keys on the reason.
    func testRetiredCodesAreNotCarried() throws {
        guard let retired = try document()["retired_codes"] as? [[String: Any]] else {
            return XCTFail("registry.json has no retired_codes")
        }
        for entry in retired {
            guard let code = entry["code"] as? Int else { continue }
            XCTAssertFalse(RelayRegistry.codes.contains(code), "retired code \(code) is still carried")
            // An unregistered code has no default and is surfaced: never a pair
            // replacement on a guess.
            XCTAssertEqual(.surface, RelayRegistry.action(code: code, reason: "whatever"))
        }
    }

    /// The reason token shape, which is what makes a newer reason forward compatible.
    func testReasonTokenShape() throws {
        XCTAssertTrue(RelayError.isReasonToken("pair_not_found"))
        XCTAssertTrue(RelayError.isReasonToken("frame_shape_v3"), "a newer reason is accepted")
        XCTAssertFalse(RelayError.isReasonToken(""), "empty")
        XCTAssertFalse(RelayError.isReasonToken("Decode_Failed"), "uppercase")
        XCTAssertFalse(RelayError.isReasonToken("2fast"), "must start with a letter")
        XCTAssertFalse(RelayError.isReasonToken("has-a-dash"))
        XCTAssertFalse(RelayError.isReasonToken(String(repeating: "a", count: 65)), "over 64 bytes")
    }

    /// Same code, opposite actions. This is why behaviour keys on the reason.
    func testOneCodeCarriesTwoActions() {
        XCTAssertEqual(.surface, RelayRegistry.action(code: 477, reason: "invalid_frame"))
        XCTAssertEqual(.replacePair, RelayRegistry.action(code: 477, reason: "eof_before_end"))
        XCTAssertEqual(.fullRepair, RelayRegistry.action(code: 475, reason: "invalid_token"))
        XCTAssertEqual(.stop, RelayRegistry.action(code: 475, reason: "unknown_key"))
        XCTAssertEqual(.retrySame, RelayRegistry.action(code: 503, reason: "state_store_unavailable"))
        XCTAssertEqual(.replacePair, RelayRegistry.action(code: 503, reason: "state_store_write_failed"))
    }

    func testHeaderParsing() {
        let e = RelayError.parseHeader("470 pair_not_found")
        XCTAssertEqual(470, e?.code)
        XCTAssertEqual("pair_not_found", e?.reason)
        XCTAssertEqual(.replacePair, e?.action)

        XCTAssertNil(RelayError.parseHeader("470"), "no reason")
        XCTAssertNil(RelayError.parseHeader("notanumber pair_not_found"))
        XCTAssertNil(RelayError.parseHeader("470 Not_A_Token"), "uppercase is not a reason token")
    }
}
