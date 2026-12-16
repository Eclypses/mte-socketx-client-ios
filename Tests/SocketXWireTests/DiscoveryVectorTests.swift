import XCTest
@testable import SocketXWire

/// `vectors/discovery.json`: the document at `GET /api/mte-relay?frameVersions=2`.
///
/// The file calls this "the one protocol surface that had no vector, no shared type, and
/// an independent spelling in every implementation", which is why the member list is
/// normative and this parser is measured against it.
final class DiscoveryVectorTests: XCTestCase {

    private func document() throws -> [String: Any] { try SpecVectors.object("discovery.json") }

    private func documents() throws -> [(name: String, json: String)] {
        guard let docs = try document()["documents"] as? [[String: Any]], !docs.isEmpty else {
            throw SpecVectors.Failure("discovery.json has no documents")
        }
        return try docs.map { row in
            guard let body = row["document"] else {
                throw SpecVectors.Failure("a document row has no document")
            }
            let data = try JSONSerialization.data(withJSONObject: body, options: [])
            return (row["name"] as? String ?? "?", String(decoding: data, as: UTF8.self))
        }
    }

    /// Every registered document parses, which is the forward-compatibility rule: a
    /// document from a later relay must still be readable or every future addition breaks
    /// every shipped client.
    func testEveryDocumentParses() throws {
        for doc in try documents() {
            let parsed = try Discovery.parse(doc.json)
            XCTAssertEqual(Discovery.schema, parsed.discoverySchema, doc.name)
            XCTAssertFalse(parsed.frameVersions.isEmpty, doc.name)
            XCTAssertFalse(parsed.maxMetadataBytes.isEmpty, doc.name)
        }
    }

    /// Unknown members are ignored rather than refused.
    func testUnknownMembersAreIgnored() throws {
        let docs = try documents()
        guard let unknown = docs.first(where: { $0.name.contains("unknown") }) else {
            return XCTFail("no unknown_members document in the vector")
        }
        XCTAssertNoThrow(try Discovery.parse(unknown.json))
    }

    /// The two pairing inputs, and the one place the rules differ. Both ends construct a
    /// decoder from these, so a disagreement is no pair at all rather than a degraded one.
    func testTheZeroWindowsDisagreeOnPurpose() throws {
        let docs = try documents()
        guard let zeros = docs.first(where: { $0.name.contains("zero") }) else {
            return XCTFail("no zero_windows document in the vector")
        }
        let parsed = try Discovery.parse(zeros.json)
        // A zero sequenceWindow is adopted: every client already adopts any integer there.
        XCTAssertEqual(0, parsed.sequenceWindow)
        // A zero timeWindow is not: zero is both a legal window and the Go zero value a
        // server sends when the block that fills it did not run, and the wire cannot tell
        // those apart. Falling back to 1000 pairs with a server that meant 1000.
        XCTAssertEqual(Discovery.timeWindowDefault, parsed.timeWindow)
    }

    /// Absent is a third case the vector documents do not cover -- every one of them
    /// carries both members, "minimal" included -- so it is pinned separately. Minus 63
    /// is what the relay ships and what the browser client falls back to.
    func testAbsentWindowsFallBackToWhatThePeersMean() throws {
        let minimal = """
        {"discoverySchema":1,"buildVersion":"5.0.0","frameVersions":[2],"features":[],
         "mteProfile":"mte/4.2.1","kyberStrength":1024,
         "maxFrameBytes":65536,"maxMessageBytes":1048576,
         "maxMetadataBytes":{"MKE":61439,"MTE":61439},"transports":["http"]}
        """
        let parsed = try Discovery.parse(minimal)
        XCTAssertEqual(-63, parsed.sequenceWindow)
        XCTAssertEqual(-63, Discovery.sequenceWindowDefault)
        XCTAssertEqual(1000, parsed.timeWindow)
    }

    func testASequenceWindowOutsideTheLibraryRangeIsRefused() throws {
        func doc(_ window: Int) -> String {
            """
            {"discoverySchema":1,"buildVersion":"5.0.0","frameVersions":[2],"features":[],
             "mteProfile":"m","kyberStrength":1024,"sequenceWindow":\(window),
             "maxFrameBytes":65536,"maxMessageBytes":1048576,
             "maxMetadataBytes":{"MKE":61439},"transports":["http"]}
            """
        }
        assertWireError("discovery", "under the floor") { _ = try Discovery.parse(doc(-64)) }
        assertWireError("discovery", "over the ceiling") { _ = try Discovery.parse(doc(65536)) }
        XCTAssertEqual(-63, try Discovery.parse(doc(-63)).sequenceWindow)
        XCTAssertEqual(65535, try Discovery.parse(doc(65535)).sequenceWindow)
    }

    /// A schema this build does not know is refused rather than guessed at.
    func testAnUnknownSchemaIsRefused() {
        let future = """
        {"discoverySchema":99,"buildVersion":"9","frameVersions":[2],"features":[],
         "mteProfile":"m","kyberStrength":1024,"maxFrameBytes":65536,
         "maxMessageBytes":1048576,"maxMetadataBytes":{"MKE":1},"transports":["http"]}
        """
        assertWireError("discovery", "schema 99") { _ = try Discovery.parse(future) }
    }

    /// The client picks the highest version both speak and writes it for the session's
    /// life. `deprecatedFrameVersions` opens a migration window; it does not close one.
    func testFrameVersionSelection() throws {
        func doc(_ versions: String, deprecated: String = "[]") -> String {
            """
            {"discoverySchema":1,"buildVersion":"5.0.0","frameVersions":\(versions),
             "deprecatedFrameVersions":\(deprecated),"features":[],"mteProfile":"m",
             "kyberStrength":1024,"maxFrameBytes":65536,"maxMessageBytes":1048576,
             "maxMetadataBytes":{"MKE":1},"transports":["http"]}
            """
        }
        XCTAssertEqual(2, try Discovery.parse(doc("[2]")).selectFrameVersion())
        XCTAssertNil(try Discovery.parse(doc("[1]")).selectFrameVersion(), "no overlap")
        XCTAssertEqual(
            2,
            try Discovery.parse(doc("[2]", deprecated: "[2]")).selectFrameVersion(),
            "a deprecated version is still selectable"
        )
    }

    /// Mandatory, camelCase, plural, and a query parameter rather than a header, so a
    /// cross-origin fetch adds no preflight.
    func testAuthUrl() {
        XCTAssertEqual(
            "https://relay.example/api/mte-relay?frameVersions=2",
            Discovery.authUrl(base: "https://relay.example")
        )
        XCTAssertEqual(
            "https://relay.example/api/mte-relay?frameVersions=2",
            Discovery.authUrl(base: "https://relay.example/"),
            "a trailing slash must not double up"
        )
    }

    /// The endpoints and the route header, which the registry also names.
    func testEndpoints() {
        XCTAssertEqual("/api/mte-relay", Discovery.endpoint)
        XCTAssertEqual("/api/mte-pair", Discovery.pairEndpoint)
        XCTAssertEqual("/api/mte-keepalive", Discovery.keepaliveEndpoint)
        XCTAssertEqual("X-MTE-Relay-Route", Discovery.routeHeader)
    }
}
