import XCTest
@testable import SocketXWire

/// `vectors/personalization.json`: the grammar of section 11 and the two defects it
/// exists to close.
final class PersonalizationVectorTests: XCTestCase {

    private func transport(_ name: String) throws -> Personalization.Transport {
        guard let t = Personalization.Transport(rawValue: name) else {
            throw SpecVectors.Failure("unknown transport \(name)")
        }
        return t
    }

    func testEveryCase() throws {
        let doc = try SpecVectors.object("personalization.json")
        guard let cases = doc["cases"] as? [[String: Any]], !cases.isEmpty else {
            return XCTFail("personalization.json has no cases")
        }

        var accepted = 0, rejected = 0
        for c in cases {
            let name = c["name"] as? String ?? "?"
            let t = try transport(c["transport"] as? String ?? "")
            // A pad APPENDS to value, unlike path.json where it replaces the whole
            // field -- "so a 1024 byte fixture is one readable line". Ignoring it turns
            // the two UTF-16 trap cases into empty strings that fail on the prefix, which
            // is how this test first passed the wrong thing.
            var value = c["value"] as? String ?? ""
            if let pad = c["pad"] as? [String: Any],
               let char = pad["char"] as? String, let count = pad["count"] as? Int {
                value += String(repeating: char, count: count)
            }

            if let token = c["error"] as? String {
                rejected += 1
                // The token matters as much as the throw: the checks run in an order the
                // vectors pin, so a case that names `prefix` and gets `randomness` means
                // the order is wrong even though both reject the value.
                assertWireError(token, name) { try Personalization.validate(value, transport: t) }
                continue
            }

            accepted += 1
            XCTAssertNoThrow(try Personalization.validate(value, transport: t), name)
        }

        XCTAssertGreaterThanOrEqual(accepted, 10, "too few accepted personalization cases ran")
        XCTAssertGreaterThanOrEqual(rejected, 15, "too few rejected personalization cases ran")
    }

    /// The prefixes carry their trailing slash, which is what keeps `mte-relay/2/wss/`
    /// from matching `ws`.
    func testPrefixesMatchTheVector() throws {
        let doc = try SpecVectors.object("personalization.json")
        guard let rows = doc["prefixes"] as? [[String: Any]], !rows.isEmpty else {
            return XCTFail("personalization.json has no prefixes")
        }
        for row in rows {
            let t = try transport(row["transport"] as? String ?? "")
            XCTAssertEqual(row["prefix"] as? String, t.prefix, row["transport"] as? String ?? "?")
        }
        XCTAssertEqual(rows.count, Personalization.Transport.allCases.count,
                       "every transport in the vector must have a prefix here")
    }

    /// A minted string must satisfy its own transport and fail the other two. That round
    /// trip is the property the prefix exists for, and the one a generator can get wrong
    /// without any single vector catching it.
    func testAMintedStringRoundTrips() throws {
        for t in Personalization.Transport.allCases {
            let value = try Personalization.mint(transport: t, host: "relay.example.com")
            XCTAssertNoThrow(try Personalization.validate(value, transport: t), t.rawValue)

            for other in Personalization.Transport.allCases where other != t {
                assertWireError("prefix", "\(t.rawValue) offered on \(other.rawValue)") {
                    try Personalization.validate(value, transport: other)
                }
            }
        }
    }

    /// Two mints must differ: this seeds the peer's DRBG, so a generator that repeats
    /// itself is a cryptographic failure rather than a cosmetic one.
    func testMintedStringsAreNotRepeated() throws {
        var seen = Set<String>()
        for _ in 0..<64 {
            seen.insert(try Personalization.mint(transport: .http))
        }
        XCTAssertEqual(64, seen.count, "minted strings repeated")
    }

    /// The randomness floor is measured on the randomness **segment alone**, not on the
    /// whole string. Measuring the whole string is the defect both earlier
    /// implementations shipped: it lets one random character pass behind a long host.
    func testTheFloorIsMeasuredOnTheSegmentNotTheWholeString() {
        let oneCharThenALongHost = "mte-relay/2/http/A/" + String(repeating: "h", count: 200)
        assertWireError("randomness", "one character behind a long host") {
            try Personalization.validate(oneCharThenALongHost, transport: .http)
        }
    }

    /// The cap is in UTF-8 bytes, never UTF-16 code units.
    func testTheCapIsMeasuredInBytes() {
        // 22 ASCII of randomness, then a host of two-byte characters that pushes the
        // string past 1024 bytes while staying well under 1024 code units.
        let host = String(repeating: "é", count: 520)
        let value = "mte-relay/2/http/AAAAAAAAAAAAAAAAAAAAAA/" + host
        XCTAssertLessThan(value.count, Personalization.maxBytes, "the trap needs fewer code units than bytes")
        XCTAssertGreaterThan(value.utf8.count, Personalization.maxBytes)
        assertWireError("too_large", "utf16 trap") {
            try Personalization.validate(value, transport: .http)
        }
    }
}
