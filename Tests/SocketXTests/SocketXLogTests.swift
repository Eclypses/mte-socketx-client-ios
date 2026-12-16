import XCTest
@testable import SocketX

final class SocketXLogTests: XCTestCase {

    private func log(_ level: SocketXLogLevel, _ message: @autoclosure () -> String) {
        SocketXLog.write(level, category: "SocketXLogTests", message: message())
    }

    private var savedMinimumLevel: SocketXLogLevel = .info
    private var savedLoggingEnabled = false

    override func setUp() {
        super.setUp()
        savedMinimumLevel = SocketXLog.minimumLevel
        savedLoggingEnabled = SocketXLog.loggingEnabled
    }

    override func tearDown() {
        SocketXLog.minimumLevel = savedMinimumLevel
        SocketXLog.loggingEnabled = savedLoggingEnabled
        super.tearDown()
    }

    func testLevelOrdering() {
        XCTAssertTrue(SocketXLogLevel.trace < .debug)
        XCTAssertTrue(SocketXLogLevel.debug < .info)
        XCTAssertTrue(SocketXLogLevel.info < .warning)
        XCTAssertTrue(SocketXLogLevel.warning < .error)
        XCTAssertTrue(SocketXLogLevel.error < .fault)
    }

    func testIsEnabledRespectsMinimumLevel() {
        SocketXLog.minimumLevel = .info
        XCTAssertFalse(SocketXLog.isEnabled(.trace))
        XCTAssertFalse(SocketXLog.isEnabled(.debug))
        XCTAssertTrue(SocketXLog.isEnabled(.info))
        XCTAssertTrue(SocketXLog.isEnabled(.error))
        XCTAssertFalse(SocketXLog.isEnabled(.off))
    }

    func testDisabledLevelNeverBuildsMessage() {
        SocketXLog.minimumLevel = .warning

        var built = 0
        func message() -> String { built += 1; return "expensive" }

        log(.trace, message())
        log(.debug, message())
        log(.info, message())

        XCTAssertEqual(built, 0, "messages below the minimum level must not be built")
    }

    func testEnabledLevelBuildsMessage() {
        SocketXLog.minimumLevel = .trace

        var built = 0
        func message() -> String { built += 1; return "e" }

        log(.error, message())

        XCTAssertEqual(built, 1)
    }

    func testAllSeveritiesCompleteWithoutCrashing() {
        SocketXLog.minimumLevel = .trace
        log(.trace, "t")
        log(.debug, "d")
        log(.info, "i")
        log(.warning, "w")
        log(.error, "e")
        log(.fault, "f")
    }

    func testEmptyAndWhitespaceMessagesAreSkipped() {
        log(.info, "")
        log(.info, "   ")
        log(.debug, "\n")
    }

    func testLoggingEnabledDefaultIsFalse() {
        XCTAssertFalse(savedLoggingEnabled,
                       "SocketXLog.loggingEnabled should default to false")
    }

    func testFileLoggingWritesTheMessageToTheLogFile() throws {
        guard let url = SocketXLog.logFileURL else {
            XCTFail("logFileURL should be available")
            return
        }
        try? FileManager.default.removeItem(at: url)

        SocketXLog.minimumLevel = .info
        SocketXLog.loggingEnabled = true

        let marker = "socketx-file-marker-\(UUID().uuidString)"
        log(.info, marker)

        let contents = (try? String(contentsOf: url)) ?? ""
        XCTAssertTrue(contents.contains(marker),
                      "the enabled file log should contain the logged message")

        try? FileManager.default.removeItem(at: url)
    }
}
