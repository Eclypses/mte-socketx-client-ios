import XCTest
@testable import SocketXWire

/// `vectors/path.json`, all four sections.
///
/// The file says every `from_url` row "was run through Go's url.EscapedPath plus RawQuery
/// and the browser's URL.pathname plus URL.search before it was written down", so these
/// are three implementations agreeing rather than one asserting.
///
/// This is the file that caught a real defect on Android: the frame writer was emitting a
/// leading slash, which is 482 metadata_invalid on every single request.
final class PathVectorTests: XCTestCase {

    private func document() throws -> [String: Any] { try SpecVectors.object("path.json") }

    /// A row carries either a path or a pad, never both.
    private func path(of row: [String: Any]) -> String {
        if let pad = row["pad"] as? [String: Any],
           let char = pad["char"] as? String,
           let count = pad["count"] as? Int {
            return String(repeating: char, count: count)
        }
        return row["path"] as? String ?? ""
    }

    private func rows(_ section: String) throws -> [[String: Any]] {
        guard let rows = try document()[section] as? [[String: Any]], !rows.isEmpty else {
            throw SpecVectors.Failure("\(section) is missing or empty")
        }
        return rows
    }

    /// A writer turning a caller's URL into the member.
    func testFromUrl() throws {
        for row in try rows("from_url") {
            let name = row["name"] as? String ?? "?"
            XCTAssertEqual(
                row["path"] as? String,
                Path.fromUrl(row["url"] as? String ?? ""),
                name
            )
        }
    }

    /// What a writer may emit. A leading slash is refused here and nowhere else --
    /// emitting one is 482 on every request, which is a whole client that never works.
    func testWrite() throws {
        for row in try rows("write") {
            let name = row["name"] as? String ?? "?"
            let p = path(of: row)
            if let token = row["error"] as? String {
                assertWireError(token, name) { try Path.write(p) }
            } else {
                XCTAssertNoThrow(try Path.write(p), name)
            }
        }
    }

    /// What a reader accepts: deliberately wider than what a writer may emit.
    func testRead() throws {
        for row in try rows("read") {
            let name = row["name"] as? String ?? "?"
            let p = path(of: row)
            if let token = row["error"] as? String {
                assertWireError(token, name) { try Path.read(p) }
            } else {
                XCTAssertNoThrow(try Path.read(p), name)
            }
        }
    }

    /// A reader turning the member back into a target. This is where a traversal dies.
    func testToTarget() throws {
        for row in try rows("to_target") {
            let name = row["name"] as? String ?? "?"
            let p = path(of: row)
            if let token = row["error"] as? String {
                assertWireError(token, name) { _ = try Path.toTarget(p) }
            } else {
                XCTAssertEqual(row["target"] as? String, try Path.toTarget(p), name)
            }
        }
    }

    /// The four jobs are not the same job. A reader that used the writer's rule would
    /// refuse a leading slash a lenient peer legitimately sends; a writer that used the
    /// reader's rule would emit one and be refused on every request.
    func testTheWriterAndTheReaderDisagreeOnPurpose() throws {
        XCTAssertNoThrow(try Path.read("/api/users"))
        assertWireError("metadata", "writer refuses a leading slash") { try Path.write("/api/users") }

        // And a traversal reaches the reader intact, because toTarget is what refuses it.
        XCTAssertNoThrow(try Path.read("a/../b"))
        assertWireError("metadata", "toTarget refuses a traversal") { _ = try Path.toTarget("a/../b") }
    }

    func testTheBoundIsMeasuredInBytes() throws {
        XCTAssertEqual(try document()["max_bytes"] as? Int, Path.maxBytes)
    }
}
