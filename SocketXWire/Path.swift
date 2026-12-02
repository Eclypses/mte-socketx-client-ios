import Foundation

/// The `path` member of section 8.1: path plus query, **no leading slash**, percent
/// encoded as sent, at most 16384 bytes, absent or empty meaning the root.
///
/// `vectors/path.json` splits this into four jobs, "because the grammar has four jobs and
/// conflating them is what produced the drift":
///
///  - ``fromUrl(_:)`` -- a writer turning a caller's URL into the member.
///  - ``write(_:)`` -- what a writer may emit. A leading slash is refused here.
///  - ``read(_:)`` -- what a reader accepts, deliberately wider: a leading slash is
///    tolerated and never normalised away.
///  - ``toTarget(_:)`` -- a reader turning the member back into an absolute path
///    reference. This is where a traversal is refused, which is why ``read(_:)`` can let
///    one through.
///
/// The split matters. A writer that emits a leading slash gets 482 on every request; a
/// reader that refuses one rejects traffic a lenient peer legitimately sends.
public enum Path {

    public static let maxBytes = 16384

    /// Turns a caller's URL into the member: path and query, no leading slash, no
    /// fragment.
    ///
    /// The encoding is carried through byte for byte. `%7E` is not unescaped to `~`, a
    /// lowercase escape keeps its case, `%2F` never becomes a separator, and a literal
    /// space becomes `%20`. Normalising any of that would change bytes the origin may be
    /// signing or matching on.
    public static func fromUrl(_ url: String) -> String {
        // The fragment never leaves the client.
        let noFragment = url.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]

        // Find the start of the path: after the scheme and authority when present.
        let afterAuthority: Substring
        if let schemeRange = noFragment.range(of: "://") {
            guard let slash = noFragment[schemeRange.upperBound...].firstIndex(of: "/") else {
                // No path at all is the root, the same as a bare "/".
                return ""
            }
            afterAuthority = noFragment[slash...]
        } else {
            afterAuthority = noFragment
        }

        let rawPath: Substring
        let query: Substring
        if let q = afterAuthority.firstIndex(of: "?") {
            rawPath = afterAuthority[..<q]
            let rest = afterAuthority[q...]
            // A bare question mark with no query is dropped; an empty value after one is not.
            query = rest.count == 1 ? "" : rest
        } else {
            rawPath = afterAuthority
            query = ""
        }

        var relative = rawPath
        if relative.hasPrefix("/") { relative = relative.dropFirst() }
        return encodePath(String(relative)) + query
    }

    /// Percent-encodes only what a URL parser would, and only what is not already encoded.
    ///
    /// A literal space becomes `%20`; an existing `%20` is left alone rather than becoming
    /// `%2520`. The unreserved set, the sub-delimiters, `:` `@` and `/` are all literals
    /// in a path and stay as they are.
    private static func encodePath(_ s: String) -> String {
        let chars = Array(s)
        var out = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            // An existing escape passes through with its case intact.
            if c == "%", i + 2 < chars.count, isHex(chars[i + 1]), isHex(chars[i + 2]) {
                out.append(contentsOf: chars[i...(i + 2)])
                i += 3
                continue
            }
            if pathLiterals.contains(c) {
                out.append(c)
            } else {
                for byte in String(c).utf8 {
                    out.append("%" + String(format: "%02X", byte))
                }
            }
            i += 1
        }
        return out
    }

    private static func isHex(_ c: Character) -> Bool {
        c.isHexDigit && c.isASCII
    }

    /// Unreserved, sub-delimiters, and the path characters `:` `@` `/`.
    private static let pathLiterals: Set<Character> =
        Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~!$&'()*+,;=:@/")

    /// NUL, CR and LF. A tab is not one of the three the text rule bars.
    private static func requireNoBarredCharacters(_ path: String) throws {
        for scalar in path.unicodeScalars
        where scalar.value == 0 || scalar == "\r" || scalar == "\n" {
            throw WireError(.metadata, "\"path\" contains NUL, CR or LF")
        }
    }

    private static func requireWithinBound(_ path: String) throws {
        // The bound is in UTF-8 bytes, never UTF-16 code units: the vectors carry 8193
        // two-byte characters -- 8193 code units, 16386 bytes -- precisely to catch a
        // length check that counts the wrong unit.
        let bytes = path.utf8.count
        guard bytes <= maxBytes else {
            throw WireError(.metadata, "\"path\" is \(bytes) bytes, over \(maxBytes)")
        }
    }

    /// Validates a path a writer is about to emit.
    public static func write(_ path: String) throws {
        try requireWithinBound(path)
        // A leading slash is a writer's mistake: the member is relative by definition, and
        // a doubled one would name an authority rather than a path.
        guard !path.hasPrefix("/") else {
            throw WireError(.metadata, "\"path\" must not begin with a slash")
        }
        try requireNoBarredCharacters(path)
    }

    /// Validates a path a reader received.
    ///
    /// Deliberately wider than ``write(_:)``: a leading slash is accepted and never
    /// normalised away, and a traversal passes through, because ``toTarget(_:)`` is what
    /// refuses it. A reader that refused these would reject traffic a lenient peer
    /// legitimately sends.
    public static func read(_ path: String) throws {
        try requireWithinBound(path)
        try requireNoBarredCharacters(path)
    }

    /// Turns the member back into an absolute path reference a URL builder accepts.
    ///
    /// This is where a traversal is refused. The checks are on **literal** dot segments
    /// only: `a/..%2Fb` is one encoded segment and not a traversal, `...` is an ordinary
    /// segment, and `x?a=../b` has its dots inside the query where they are not a path
    /// segment at all. Decoding before checking is how a path filter gets bypassed.
    public static func toTarget(_ path: String) throws -> String {
        try read(path)
        // Two leading slashes name an authority, not a path: "//evil.example/x" as a URL
        // reference is a host, so a peer resolving it would reach another origin.
        guard !path.hasPrefix("//") else {
            throw WireError(.metadata, "\"path\" begins with an authority")
        }

        let target = path.hasPrefix("/") ? path : "/" + path
        let pathOnly = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]
        for segment in pathOnly.split(separator: "/", omittingEmptySubsequences: false)
        where segment == ".." {
            throw WireError(.metadata, "\"path\" contains a traversal segment")
        }
        return target
    }
}
