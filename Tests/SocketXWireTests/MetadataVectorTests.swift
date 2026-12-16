import XCTest
@testable import SocketXWire

/// `vectors/metadata.json`: the member rules of section 8.1 and the canonical form of 8.3.
final class MetadataVectorTests: XCTestCase {

    func testEveryCase() throws {
        let cases = try SpecVectors.array("metadata.json")
        var accepted = 0, rejected = 0

        for c in cases {
            let name = c["name"] as? String ?? "?"
            let input = c["input"] as? String ?? ""

            if let token = c["error"] as? String {
                rejected += 1
                assertWireError(token, name) { _ = try Metadata.canonicalize(input) }
                continue
            }

            accepted += 1
            guard let canonical = c["canonical"] as? String else {
                XCTFail("\(name): no canonical form"); continue
            }
            XCTAssertEqual(canonical, try Metadata.canonicalize(input), name)
        }

        // The file is the specification; an empty read would pass every assertion above.
        XCTAssertGreaterThanOrEqual(accepted, 15, "too few accepted metadata cases ran")
        XCTAssertGreaterThanOrEqual(rejected, 10, "too few rejected metadata cases ran")
    }

    /// Duplicate keys are rejected at any level. Every mainstream parser keeps one, which
    /// lets an on-path party append a second copy of a member and change what the peer
    /// reads -- so this codec does its own parsing.
    func testDuplicateKeysAreRefusedAtEveryLevel() {
        assertWireError("metadata", "top level") {
            _ = try Metadata.canonicalize(#"{"v":2,"v":2}"#)
        }
        assertWireError("metadata", "nested in headers") {
            _ = try Metadata.canonicalize(#"{"v":2,"headers":{"a":"1","a":"2"}}"#)
        }
    }

    /// A number is kept as the text it was written with, so nothing is rounded or
    /// truncated on the way through. 2^64-1 does not fit a signed integer.
    func testLargeIntegersSurviveExactly() throws {
        let out = try Metadata.canonicalize(#"{"id":18446744073709551615,"v":2}"#)
        XCTAssertTrue(out.contains("18446744073709551615"), out)
    }

    /// Keys sort by UTF-8 bytes at every level, and the writer emits no insignificant
    /// whitespace.
    func testCanonicalOutputIsSortedAndTight() throws {
        let out = try Metadata.canonicalize(#"{ "v" : 2 , "method" : "GET" , "path" : "a" }"#)
        XCTAssertEqual(#"{"method":"GET","path":"a","v":2}"#, out)
    }

    /// Hop-by-hop names describe the frame POST, never the request inside it.
    func testStrippedHeadersDoNotTravel() throws {
        let out = try Metadata.canonicalize(
            #"{"v":2,"headers":{"content-length":"9","connection":"keep-alive","x-keep":"y"}}"#
        )
        XCTAssertEqual(#"{"headers":{"x-keep":"y"},"v":2}"#, out)
    }

    /// An empty `headers` object is not written at all, and neither is a null one.
    func testAnEmptyHeadersMemberIsOmitted() throws {
        XCTAssertEqual(#"{"v":2}"#, try Metadata.canonicalize(#"{"v":2,"headers":{}}"#))
        XCTAssertEqual(#"{"v":2}"#, try Metadata.canonicalize(#"{"v":2,"headers":null}"#))
        XCTAssertEqual(
            #"{"v":2}"#,
            try Metadata.canonicalize(#"{"v":2,"headers":{"content-length":"9"}}"#),
            "a headers object that is empty only after stripping is still omitted"
        )
    }

    /// Unknown members are dropped and experimental ones ignored; `x-` vendor members
    /// travel through. A forwarded unknown member is a channel the protocol does not
    /// describe and neither end validates.
    func testUnknownMembersAreDroppedAndVendorMembersKept() throws {
        let out = try Metadata.canonicalize(#"{"v":2,"nope":1,"_try":2,"x-vendor":"keep"}"#)
        XCTAssertEqual(#"{"v":2,"x-vendor":"keep"}"#, out)
    }
}
