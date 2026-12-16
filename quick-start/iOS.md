---
title: SocketX Client for iOS
sidebar_label: iOS
description: The SocketX v2 client for iOS, a Swift package that keeps the URLSessionWebSocketTask API, with installation, usage, errors, and client certificates.
sidebar_position: 2
---

# SocketX Client for iOS

The SocketX client for iOS is a Swift package that keeps the
`URLSessionWebSocketTask` API and speaks MTE Relay frame version 2. It handles
discovery, the Kyber pairing, encryption, fragmentation, keep-alive, and key
renewal for you.

<!-- not-in-skill -->
### With an AI coding assistant

The SocketX integration skill teaches an AI coding assistant to add this library to an existing app: it finds where the app opens its WebSockets, points them at your SocketX server, and leaves the rest of your code alone. Download [integrate-socketx-mobile.zip](https://socketx.eclypses.com/skills/integrate-socketx-mobile.zip) and unzip it into your assistant's skills folder. For Claude Code that is `~/.claude/skills/` for every project, or `.claude/skills/` inside one project. Then ask the assistant to send the app's WebSockets through your SocketX server.
<!-- /not-in-skill -->

## Requirements

- iOS 16.0 or later. The package declares `.iOS(.v16)`.
- Swift 5.7 or later, which is Xcode 14 or later.
- A SocketX Server v2 deployment. See [Server requirements](#server-requirements).

## Install

In Xcode, choose **File > Add Package Dependencies**, enter
`https://github.com/Eclypses/mte-socketx-client-ios.git`, choose
**Up to Next Minor Version** from `2.5.1`, and add the **SocketX** product to
your app target. The package pulls in the MTE core.

In a `Package.swift`:

<!-- check-doc-samples: skip: package manifest, not library usage -->
```swift
dependencies: [
    .package(url: "https://github.com/Eclypses/mte-socketx-client-ios.git", .upToNextMinor(from: "2.5.1")),
],
targets: [
    .target(name: "YourApp", dependencies: [
        .product(name: "SocketX", package: "mte-socketx-client-ios"),
    ]),
]
```

## Connect

Create the task through a `SocketXClient`, point it at your SocketX server, and
keep your `resume()`, `send`, `receive()`, and `cancel(with:reason:)` code:

```swift
import Foundation
import SocketX

final class Chat {
    // One SocketXClient per URLSession is enough. Creating it does no network
    // I/O and does not throw, so the main thread is fine.
    private let socketX = SocketXClient(session: URLSession(configuration: .default))
    private var task: SocketXWebSocketTask?   // was URLSessionWebSocketTask?

    func open(accessToken: String) {
        // was: wss://your-backend.example/chat?room=general
        var request = URLRequest(url: URL(string: "wss://socketx.example.com/chat?room=general")!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let task = socketX.webSocketTask(with: request)
        self.task = task
        task.resume()
        listen(on: task)
    }

    private func listen(on task: SocketXWebSocketTask) {
        task.receive { [weak self] result in
            switch result {
            case .success(.string(let text)):
                print("received: \(text)")
                self?.listen(on: task)
            case .success:
                self?.listen(on: task)
            case .failure(let error):
                print("ended: \(error), closeCode \(task.closeCode.rawValue)")
            }
        }
    }

    func say(_ text: String) {
        task?.send(.string(text)) { error in
            if let error { print("send failed: \(error)") }
        }
    }
}
```

`SocketXWebSocketTask` is its own type that mirrors `URLSessionWebSocketTask`,
so where you store a task or pass one to a helper, change the type. The async
forms of `send` and `receive()` work as well.

- `resume()` returns at once, and the handshake runs in the background.
- You can send before the connection opens. Those messages go out first.
- The headers on your request reach the upstream inside the ciphertext, so an
  authorization header never crosses the network in plaintext between the app
  and SocketX.
- `URLSessionWebSocketDelegate`'s open and close callbacks are not called for
  SocketX tasks. Use `receive()`, `closeCode`, and `task.response`.
- An idle connection is kept alive with pings. A network that drops silently
  surfaces from `receive()` as `URLError(.timedOut)` within twice the server's
  ping interval. The client does not reconnect on its own; reconnect as you do
  today with `URLSession`.

### What the URL means

Only the host changes, to your SocketX server's. The path and query still name
the upstream socket, and a URL with no path means `/`. The client fetches
`https://<host>/api/mte-relay?frameVersions=2`, opens the WebSocket at the path
the server advertises, and sends the path and query inside the encrypted
request, where the server appends them to the `upstream` of the `DOMAIN_MAP`
entry for the host. The [JavaScript page](https://socketx.eclypses.com/docs/client-libraries/web-javascript#what-the-url-means)
walks through an example.

## Adding it to an existing app

Create one `SocketXClient` from the `URLSession` your app already uses, and create the tasks
for your backend from it instead of from the session. SocketX makes its requests through that
session, so its configuration, proxy settings and certificate pinning still apply, to the
connection with your SocketX server. A socket to a third party keeps using
`session.webSocketTask(with:)`.

Your backend's answers on the upgrade, and its close codes, no longer reach your app. A 401 or
403 on the upgrade arrives as `.relayError` `502 upstream_connect_failed`, the same as a backend
that is down, and a close with any code other than 1000 or 1001 arrives as `.relayError`
`502 upstream_response_failed`. If your app refreshes a token on a 401 or acts on its backend's
close codes, check the token before connecting, and have your backend send a final message that
says why before it closes.

### The task type

Change the type wherever a task is stored or passed: properties, parameters and return types.

- `originalRequest` is a `URLRequest`, not optional: `task.originalRequest?.url` becomes
  `task.originalRequest.url`.
- There's no `taskIdentifier`, `maximumMessageSize`, `priority`, `taskDescription`,
  `currentRequest` or `suspend()`, among others. Code that keyed state on `taskIdentifier` can
  key it on the task object instead.

If your app passes tasks through many helpers, a small protocol that both types satisfy keeps
the change in one place:

```swift
protocol WebSocketTasking: AnyObject {
    func resume()
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}
extension URLSessionWebSocketTask: WebSocketTasking {}
extension SocketXWebSocketTask: WebSocketTasking {}
```

### Headers

Only the headers on the `URLRequest` itself reach your backend. Headers URLSession adds from
`URLSessionConfiguration.httpAdditionalHeaders` go to your SocketX server instead, and your
backend never sees them. Session cookies and auth tokens often live there:

```swift
// before: the cookie rode on every request through the session's configuration
// config.httpAdditionalHeaders = ["Cookie": sessionCookie]

// after: put it on the request for each backend socket
var request = URLRequest(url: url)
request.setValue(sessionCookie, forHTTPHeaderField: "Cookie")
let task = socketX.webSocketTask(with: request)
```

Cookies in `HTTPCookieStorage` aren't sent either: URLSession looks them up by the request's
host, which is now your SocketX server's. Add your backend's cookies to the request yourself:

```swift
let cookies = HTTPCookieStorage.shared.cookies(for: backendURL) ?? []
for (name, value) in HTTPCookie.requestHeaderFields(with: cookies) {
    request.setValue(value, forHTTPHeaderField: name)
}
```

A `Set-Cookie` from your backend on the upgrade is not stored for you either.

Leave the configuration header in place if your app's HTTP calls rely on it. For subprotocols,
use `webSocketTask(with:protocols:)`. To send headers and subprotocols together, set
`Sec-WebSocket-Protocol` on the request, such as `"chat, superchat"`. The protocol your backend
chose is in the `Sec-WebSocket-Protocol` header of `task.response`.

### Open and close callbacks

`URLSessionWebSocketDelegate`'s `didOpenWithProtocol` and `didCloseWith` callbacks are not
called for SocketX tasks. They do fire for SocketX's own connection to your SocketX server, with
the protocol `mte-relay.v2`, before your backend has accepted, so a delegate that sets a
"connected" flag must ignore tasks your app didn't create. Read your task's state from the task
instead:

- **Opened:** `task.response` is set once your backend has accepted. To wait for it, use
  `try await task.opened()`, which throws whatever ended the task first. Messages sent before the
  open are held and sent first, so you only need to wait for UI state.
- **Closed:** `receive()` throws, and `closeCode` and `closeReason` are set for a clean close.

Keep the delegate if it does other work, such as authentication challenges or metrics. It still
runs for the session's own requests.

## Errors

When a connection ends, `receive()` throws:

| Error | Meaning |
| :-- | :-- |
| `POSIXError(.ENOTCONN)` with `closeCode` set | A clean close: you closed, the upstream closed with `1000`, `1001`, or no code (`.normalClosure`, reason `target_closed`), or the server is shutting down (`.goingAway`). |
| `URLSession`'s own error, such as `URLError` | A network failure, unchanged. `cancel()` gives `URLError(.cancelled)`. |
| `SocketXError.relayError(code:token:message:)` | The server refused or ended the connection, for example `502 upstream_connect_failed` when it cannot open the upstream socket, or `502 upstream_response_failed` when the upstream closed with any other code or dropped. See [Error handling](https://socketx.eclypses.com/docs/error-handling). |
| `SocketXError.upstreamRefused(status:)` | The upstream answered the upgrade with something other than 101. SocketX Server currently reports this as `.relayError` `502 upstream_connect_failed` instead, so handle both. |
| `SocketXError.protocolError(_:)` | The server broke the protocol, or the URL is not a SocketX server. |
| `SocketXError.codecError(_:)` | An MTE operation failed. |
| `SocketXError.clientCertificateRefused(token:message:)` | The server refused this client's certificate, or required one. Do not reconnect on it. |

## TLS and client certificates

If your server requires a client certificate, or uses a certificate from your
own CA, build the client with `SocketXTLSOptions` and keep the rest of your
code:

```swift
import Foundation
import Security
import SocketX

func makeSocketX(p12: Data, password: String, caDER: Data) throws -> SocketXClient {
    let identity = try SocketXClientIdentity.pkcs12(p12, password: password)
    guard let ca = SecCertificateCreateWithData(nil, caDER as CFData) else {
        throw SocketXError.invalidConfiguration("the CA is not a DER certificate")
    }
    return SocketXClient(configuration: .default,
                         tls: SocketXTLSOptions(clientIdentity: identity, trustedCertificates: [ca]))
}
```

- The identity is presented whenever the server asks for a certificate.
  `trustedCertificates`, when set, is the only CA trusted for the server.
- A server certificate from a private CA also needs an App Transport Security
  exception, or the connect fails with "A TLS error caused the secure
  connection to fail". In your app target's `Info.plist`, under
  `NSAppTransportSecurity` › `NSExceptionDomains`, add a dictionary keyed by
  the host in your `wss://` URL, holding `NSExceptionAllowsInsecureHTTPLoads`
  set to `true`. The connection stays encrypted, and `trustedCertificates` is
  still the only CA trusted. ATS exempts `localhost`, so a server on your Mac
  reached from the Simulator works without it; a device needs it.
- `SocketXClientIdentity.keychain(label:)` reads an identity your app stored in
  its keychain, again for every connect, and `try socketX.setClientIdentity(_:)`
  changes the identity for the next connect.
- Export the PKCS#12 file with
  `openssl pkcs12 -export -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1`.
  iOS 16 and 17 may not read OpenSSL 3's default.
- A refusal throws `.clientCertificateRefused` with the token
  `client_cert_required`, `client_cert_forbidden`, `authz_revoked`, or
  `handshake_refused`. An identity that cannot be read throws
  `.clientIdentityUnavailable`, and a server certificate the client does not
  trust throws `.serverCertificateUntrusted`.

## Troubleshooting

- **"… is not an MTE relay: /api/mte-relay answered 404"**: the URL points at
  the upstream or another plain WebSocket server. Use the SocketX host.
- **`.relayError` `502 upstream_connect_failed`**: SocketX works but could not
  open the upstream socket at that path. Check the path, the `DOMAIN_MAP`
  entry, and that the upstream is up.
- **Confirming the traffic is encrypted:** the package logs
  `socketx.example.com: open, MTE-encrypted (frame v2, Kyber-1024 pair)` for
  each connection to the unified log, subsystem `SocketX`, at the Info level.
  Xcode's console shows it, and from a terminal:
  `log stream --info --predicate 'subsystem == "SocketX"'`.

The [README on GitHub](https://github.com/Eclypses/mte-socketx-client-ios#readme)
covers reconnecting, logging, limits, using your own MTE build, and the full API.

## Server requirements

A version 2 client of any platform connects to the same server setup as the
JavaScript client: the discovery endpoint, the WebSocket path, and a
`DOMAIN_MAP` entry for the host it connects to. See
[Configuration](https://socketx.eclypses.com/docs/socketx-server/configuration) and
[Endpoints and health](https://socketx.eclypses.com/docs/socketx-server/endpoints).

## Support

For assistance, contact **Eclypses Support**:

[customer_support@eclypses.com](mailto:customer_support@eclypses.com)
