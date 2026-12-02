//// The MIT License (MIT)
//
// Copyright (c) Eclypses, Inc.
//
// All rights reserved.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import Foundation

/// A factory for WebSockets through an MTE Relay (frame version 2).
///
/// It keeps `URLSession`'s shape: where you called `session.webSocketTask(with:)`, call
/// `SocketXClient(session: session).webSocketTask(with:)` with the relay's host in place of your
/// backend's. The result is used as a `URLSessionWebSocketTask` is: `resume()`, `send(_:)`, a
/// `receive()` loop, and `cancel(with:reason:)`. The URL's path and query name your backend
/// socket; the relay opens it for you. The request's headers reach your backend encrypted.
///
/// Built with `init(session:)`, your `URLSession` is used for every request the library makes, so
/// its configuration, delegate and certificate pinning apply. Built with `init(configuration:tls:)`,
/// the library presents a client certificate and can trust only your own certificate authority; it
/// then makes one session from `configuration` for each connect.
public final class SocketXClient: @unchecked Sendable {

    private let source: SocketXWebSocketTask.SessionSource

    public init(session: URLSession = .shared) {
        self.source = .app(session)
        SocketXLog.write(.debug, category: "SocketXClient", message: "SocketX \(Settings.socketXClientVersion)")
    }

    /// A client that presents `tls.clientIdentity` whenever the relay asks for a client certificate,
    /// and trusts only `tls.trustedCertificates` for the relay when they are set.
    ///
    /// Each connect gets its own `URLSession` from `configuration`, answered by the library's own
    /// delegate. The identity is read before the connect sends anything; one that cannot be read
    /// fails it with `SocketXError.clientIdentityUnavailable`.
    public init(configuration: URLSessionConfiguration = .default, tls: SocketXTLSOptions) {
        self.source = .tls(SocketXTLSState(configuration: configuration, options: tls))
        SocketXLog.write(.debug, category: "SocketXClient", message: "SocketX \(Settings.socketXClientVersion), TLS options set")
    }

    /// Changes the client identity for new connects; nil presents none. Open sockets keep the
    /// identity they connected with.
    ///
    /// Every connect builds a new `URLSession`, so it makes a full TLS handshake with the new
    /// identity unless iOS resumes an earlier TLS session for the same host and port; then the new
    /// identity is presented at the next full handshake. Throws `SocketXError.invalidConfiguration`
    /// on a client built with `init(session:)`, whose TLS is your session's.
    public func setClientIdentity(_ identity: SocketXClientIdentity?) throws {
        guard case .tls(let state) = source else {
            throw SocketXError.invalidConfiguration(
                "This SocketXClient was built with init(session:), which leaves TLS to your URLSession. "
                    + "Build it with init(configuration:tls:) to set a client identity.")
        }
        state.setIdentity(identity)
    }

    /// A task for the relay socket at `url`. Call `resume()` to connect.
    public func webSocketTask(with url: URL) -> SocketXWebSocketTask {
        SocketXWebSocketTask(source: source, request: URLRequest(url: url), protocols: [])
    }

    /// A task that asks your backend for one of `protocols` (`Sec-WebSocket-Protocol`). The
    /// backend's choice is in the task's `response` once it opens.
    public func webSocketTask(with url: URL, protocols: [String]) -> SocketXWebSocketTask {
        SocketXWebSocketTask(source: source, request: URLRequest(url: url), protocols: protocols)
    }

    /// A task for `request`. Its headers are delivered to your backend, encrypted.
    public func webSocketTask(with request: URLRequest) -> SocketXWebSocketTask {
        SocketXWebSocketTask(source: source, request: request, protocols: [])
    }

    // MARK: - Field diagnostics

    /// Enables or disables appending emitted log lines to an on-device file.
    /// Off by default; turn it on, reproduce the issue, read it back, turn it off.
    public static func enableFileLogging(_ enabled: Bool) {
        SocketXLog.loggingEnabled = enabled
    }

    /// Returns the captured log file's contents, or nil if there is no log file.
    public static func readLogFile() throws -> String? {
        guard let url = SocketXLog.logFileURL,
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Deletes the captured log file, if present.
    public static func clearLogFile() {
        guard let url = SocketXLog.logFileURL,
              FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

/// A failure SocketX adds to the ones URLSession already reports.
///
/// These are what `receive()` and `send(_:)` throw. A network failure is not one of them: it
/// is thrown as URLSession raised it, so existing handling keeps working. The exceptions are the
/// TLS kinds below on a client built with `init(configuration:tls:)`, whose message carries the
/// URLSession error they came from.
public enum SocketXError: Error, LocalizedError, Equatable {
    /// The relay refused, with an ERROR frame or a 4000–4999 close. `code` and `token` are the
    /// registry pair, for example `502 upstream_connect_failed`. A refused client certificate
    /// arrives as `.clientCertificateRefused` instead.
    case relayError(code: Int, token: String, message: String)
    /// Your backend answered the WebSocket upgrade with `status` instead of 101.
    case upstreamRefused(status: Int)
    /// The relay sent something the frame protocol does not allow, or the URL is not a relay.
    case protocolError(String)
    /// An MTE pairing, encode or decode failed, or the MTE licence check did.
    case codecError(String)
    /// The message is over the relay's `maxMessageBytes`, or needs more than 1024 fragments.
    case messageTooLarge(String)
    /// The relay refused this client's certificate. Do not reconnect on it: someone has to fix the
    /// identity or the relay's allowed list. `token` is `client_cert_required` (the host needs a
    /// certificate and none was sent), `client_cert_forbidden` (this certificate is not allowed on
    /// the host) or `authz_revoked` (revoked, expired or no longer allowed while connected, close
    /// 4084), all from the relay; or `handshake_refused`: the connection failed with no HTTP answer
    /// within 10 seconds of the relay asking for a certificate. A network drop at that moment reads
    /// the same.
    case clientCertificateRefused(token: String, message: String)
    /// The client identity could not be read for a new connect, so nothing was sent: no keychain
    /// item has the label, or the device is locked. The next connect reads it again.
    case clientIdentityUnavailable(String)
    /// The relay's certificate did not pass this client's trust: not from `trustedCertificates`
    /// (or the system's anchors when none are set), expired, or for another host name.
    case serverCertificateUntrusted(String)
    /// A TLS setting is unusable: PKCS#12 data that cannot be read, or `setClientIdentity` on a
    /// client built with `init(session:)`.
    case invalidConfiguration(String)

    public var errorDescription: String? {
        switch self {
        case .relayError(let code, let token, let message):
            return "relay error \(code) \(token)" + (message.isEmpty ? "" : ": \(message)")
        case .upstreamRefused(let status): return "the upstream answered \(status) to the WebSocket upgrade, not 101"
        case .clientCertificateRefused(let token, let message):
            return "client certificate refused, \(token)" + (message.isEmpty ? "" : ": \(message)")
        case .protocolError(let m), .codecError(let m), .messageTooLarge(let m), .clientIdentityUnavailable(let m),
             .serverCertificateUntrusted(let m), .invalidConfiguration(let m):
            return m
        }
    }
}
