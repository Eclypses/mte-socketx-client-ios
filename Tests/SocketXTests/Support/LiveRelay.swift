import Foundation

/// The relay the live tests use: `SOCKETX_RELAY`, or the dev demo relay, which needs the company
/// VPN. The variable takes any scheme (`https`, `wss`, `http`, `ws`) or none, the same as the
/// Android library's `relay` argument; the tests keep its host and port and pick the scheme they
/// need. `http` and `ws` mean an unencrypted relay.
enum LiveRelay {
    static let defaultRelay = "dev-socketx-v2-demo.eclypses.com"

    /// The relay's https (or http) origin, for the frame connection.
    static var origin: URL { url(secure: "https", plain: "http") }

    /// The relay's wss (or ws) origin, with no path, for the public API.
    static var webSocket: String { url(secure: "wss", plain: "ws").absoluteString }

    private static func url(secure: String, plain: String) -> URL {
        let raw = ProcessInfo.processInfo.environment["SOCKETX_RELAY"] ?? defaultRelay
        guard let parsed = URLComponents(string: raw.contains("://") ? raw : "https://" + raw),
              let host = parsed.host, !host.isEmpty else {
            preconditionFailure("SOCKETX_RELAY is not a URL or host name: \(raw)")
        }
        var out = URLComponents()
        out.scheme = (parsed.scheme == "http" || parsed.scheme == "ws") ? plain : secure
        out.host = host
        out.port = parsed.port
        return out.url!
    }
}
