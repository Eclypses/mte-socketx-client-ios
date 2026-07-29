import XCTest
@testable import SocketXClient

/// Unit tests for the close-code / recovery-action decision logic. This is the
/// part of the "report the server's close" feature worth testing: the mapping
/// table and the reason-prefix parsing. The Transport glue that reads the live
/// `closeCode`/`closeReason` off the task is thin formatting exercised at runtime.
final class RecoveryTests: XCTestCase {

    // MARK: - Reason-prefix parsing takes precedence over the code

    func testReasonPrefixIsPreferredAndStripped() {
        // The real failure that motivated this: an upstream-pathname rejection.
        let resolved = RecoveryAction.resolve(
            code: 1002,
            reason: "fail_permanently: Upstream connection failed")

        XCTAssertEqual(resolved.action, .failPermanently)
        XCTAssertEqual(resolved.detail, "Upstream connection failed")
    }

    func testEveryActionTokenParsesFromReason() {
        let cases: [(String, RecoveryAction)] = [
            ("none: benign", .none),
            ("close: closing", .close),
            ("retry_setup: try again", .retrySetup),
            ("reconnect_fresh_pair: codec fault", .reconnectFreshPair),
            ("fail_permanently: bad input", .failPermanently),
        ]
        for (reason, expected) in cases {
            // Pass a code that maps elsewhere to prove the reason wins.
            let resolved = RecoveryAction.resolve(code: 1000, reason: reason)
            XCTAssertEqual(resolved.action, expected, "reason: \(reason)")
        }
    }

    func testUnknownReasonTokenFallsBackToCodeMap() {
        // "1001" is not an action token, so the code map decides and the whole
        // reason is kept as the detail.
        let resolved = RecoveryAction.resolve(code: 1002, reason: "boom: something")
        XCTAssertEqual(resolved.action, .failPermanently)
        XCTAssertEqual(resolved.detail, "boom: something")
    }

    // MARK: - Close-code mapping when there is no usable reason

    func testCloseCodeMapping() {
        let expectations: [Int: RecoveryAction] = [
            1000: .none, 1001: .none, 1005: .none,
            1002: .failPermanently, 1003: .failPermanently,
            1008: .failPermanently, 1009: .failPermanently,
            1013: .retrySetup,
            1011: .reconnectFreshPair,
            1006: .retrySetup,   // abnormal — default
            4999: .retrySetup,   // any other — default
        ]
        for (code, expected) in expectations {
            XCTAssertEqual(RecoveryAction.resolve(code: code, reason: nil).action,
                           expected, "code: \(code)")
        }
    }

    func testNilAndEmptyReasonUseCodeMapAndPassDetailThrough() {
        let nilReason = RecoveryAction.resolve(code: 1011, reason: nil)
        XCTAssertEqual(nilReason.action, .reconnectFreshPair)
        XCTAssertNil(nilReason.detail)

        // An empty string has no ": " separator, so the code map decides.
        let emptyReason = RecoveryAction.resolve(code: 1011, reason: "")
        XCTAssertEqual(emptyReason.action, .reconnectFreshPair)
        XCTAssertEqual(emptyReason.detail, "")
    }
}
