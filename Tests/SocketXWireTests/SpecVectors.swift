import Foundation
import XCTest
@testable import SocketXWire

/// Reads the vendored conformance vectors.
///
/// `spec/frame-v2.md` opens by saying the fixtures under `vectors/` are part of the
/// specification and "an implementation that disagrees with a vector is wrong". So these
/// tests assert against the files rather than against expectations restated here: a
/// restatement is a second source of truth and the place a protocol drifts.
///
/// The files arrive through SPM's resource bundle, vendored by
/// `scripts/sync_spec_vectors.py`, which also has a `--check` mode that fails on drift
/// from the server repo.
enum SpecVectors {

    static func array(_ name: String) throws -> [[String: Any]] {
        let value = try json(name)
        guard let rows = value as? [[String: Any]] else {
            throw Failure("\(name) is not an array of objects")
        }
        return rows
    }

    static func object(_ name: String) throws -> [String: Any] {
        let value = try json(name)
        guard let obj = value as? [String: Any] else {
            throw Failure("\(name) is not an object")
        }
        return obj
    }

    private static func json(_ name: String) throws -> Any {
        guard let url = Bundle.module.url(
            forResource: name.replacingOccurrences(of: ".json", with: ""),
            withExtension: "json",
            subdirectory: "spec-vectors"
        ) else {
            throw Failure("""
                missing vector \(name). The vectors are vendored under \
                Tests/SocketXWireTests/spec-vectors; run scripts/sync_spec_vectors.py.
                """)
        }
        return try JSONSerialization.jsonObject(with: Data(contentsOf: url), options: [])
    }

    /// Hex as the vectors write it: lowercase, no separators, possibly empty.
    static func hex(_ s: String) throws -> [UInt8] {
        let chars = Array(s)
        guard chars.count % 2 == 0 else { throw Failure("odd-length hex: \(s)") }
        var out = [UInt8]()
        out.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = chars[i].hexDigitValue, let lo = chars[i + 1].hexDigitValue else {
                throw Failure("not hex: \(s)")
            }
            out.append(UInt8(hi << 4 | lo))
            i += 2
        }
        return out
    }

    static func toHex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    struct Failure: Error, CustomStringConvertible {
        let message: String
        init(_ message: String) { self.message = message }
        var description: String { message }
    }
}

extension XCTestCase {

    /// Asserts the block throws a ``WireError`` whose vector token is `token`.
    ///
    /// The token matters as much as the throw: several checks in this codec run in an
    /// order the vectors pin, so a case that names `prefix` and gets `randomness` means
    /// the checks are in the wrong order even though both reject the value.
    func assertWireError(
        _ token: String,
        _ name: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () throws -> Void
    ) {
        do {
            try body()
            XCTFail("\(name): expected a \(token) failure, got none", file: file, line: line)
        } catch let e as WireError {
            XCTAssertEqual(e.token, token, "\(name): wrong failure token", file: file, line: line)
        } catch {
            XCTFail("\(name): expected WireError, got \(error)", file: file, line: line)
        }
    }
}
