import XCTest
@testable import SocketX

final class MteLicenseTests: XCTestCase {

    func testNoInfoPlistKeysUsesTheBuiltInLicense() {
        XCTAssertEqual(MteLicense.source(from: nil), .builtIn)
        XCTAssertEqual(MteLicense.source(from: [:]), .builtIn)
        XCTAssertEqual(MteLicense.source(from: ["MteLicenseCompany": "  ", "MteLicenseKey": ""]), .builtIn)
    }

    func testBothInfoPlistKeysAreTheAppsLicense() {
        let source = MteLicense.source(from: ["MteLicenseCompany": " Acme Corp ", "MteLicenseKey": "abc123\n"])
        XCTAssertEqual(source, .appConfiguration(company: "Acme Corp", key: "abc123"))
    }

    func testOneKeyWithoutTheOtherIsAnErrorNotAFallback() {
        XCTAssertEqual(MteLicense.source(from: ["MteLicenseCompany": "Acme Corp"]), .incomplete(missing: "MteLicenseKey"))
        XCTAssertEqual(MteLicense.source(from: ["MteLicenseKey": "abc123"]), .incomplete(missing: "MteLicenseCompany"))
        XCTAssertEqual(MteLicense.source(from: ["MteLicenseCompany": 42, "MteLicenseKey": "abc123"]),
                       .incomplete(missing: "MteLicenseCompany"))
    }

    func testFailureMessagesNameTheCauseAndTheFix() {
        let app = MteLicense.failureMessage(for: .appConfiguration(company: "Acme Corp", key: "k"))
        XCTAssertTrue(app.contains("\"Acme Corp\""))
        XCTAssertTrue(app.contains("Info.plist"))
        XCTAssertFalse(app.contains("k)"), "the key itself is never echoed")

        let builtIn = MteLicense.failureMessage(for: .builtIn)
        XCTAssertTrue(builtIn.contains("MteLicenseCompany"))
        XCTAssertTrue(builtIn.contains("MteBase.initLicense"))

        XCTAssertTrue(MteLicense.failureMessage(for: .incomplete(missing: "MteLicenseKey")).contains("not MteLicenseKey"))
    }

    func testThePublicBuildIsLicensedAndUsable() throws {
        // The test host has no MteLicense* keys, so this is the built-in licence on the public build.
        try MteLicense.require()
        XCTAssertTrue(MteLicense.isUsable())
    }
}
