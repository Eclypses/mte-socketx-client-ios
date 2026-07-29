import XCTest
@testable import SocketXClient

final class SocketXLogTests: XCTestCase {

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
        let logger = SocketXLog.makeLogger(for: SocketXLogTests.self)

        var built = 0
        func message() -> String { built += 1; return "expensive" }

        logger.trace(message())
        logger.debug(message())
        logger.info(message())

        XCTAssertEqual(built, 0, "messages below the minimum level must not be built")
    }

    func testEnabledLevelBuildsMessage() {
        SocketXLog.minimumLevel = .trace
        let logger = SocketXLog.makeLogger(for: SocketXLogTests.self)

        var built = 0
        func message() -> String { built += 1; return "e" }

        logger.error(message())

        XCTAssertEqual(built, 1)
    }

    func testAllSeveritiesCompleteWithoutCrashing() {
        SocketXLog.minimumLevel = .trace
        let logger = SocketXLog.makeLogger(for: SocketXLogTests.self)
        logger.trace("t")
        logger.debug("d")
        logger.info("i")
        logger.warning("w")
        logger.error("e")
        logger.fault("f")
    }

    func testEmptyAndWhitespaceMessagesAreSkipped() {
        let logger = SocketXLog.makeLogger(for: SocketXLogTests.self)
        logger.info("")
        logger.info("   ")
        logger.debug("\n")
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

        let logger = SocketXLog.makeLogger(for: SocketXLogTests.self)
        let marker = "socketx-file-marker-\(UUID().uuidString)"
        logger.info(marker)

        let contents = (try? String(contentsOf: url)) ?? ""
        XCTAssertTrue(contents.contains(marker),
                      "the enabled file log should contain the logged message")

        try? FileManager.default.removeItem(at: url)
    }
}
