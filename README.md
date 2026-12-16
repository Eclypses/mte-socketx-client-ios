<center>
<img src="Eclypses.png" style="width:50%;"/>
</center>

<div align="center" style="font-size:40pt; font-weight:900; font-family:arial; margin-top:50px;" >
SocketX Mobile Client  
iOS Library</div>

## Introduction

This Swift package is the Eclypses SocketX client for iOS. It carries your app's WebSocket
traffic to your backend through an MTE Relay, encrypting every message with MTE after a
post-quantum (Kyber-1024) key exchange. You need the URL of a SocketX relay. The package needs
**no key or credentials of its own**: nothing to configure, no file to add.

### If you already use URLSessionWebSocketTask, this is a small change

SocketX keeps `URLSessionWebSocketTask`'s API. Where you create the task, create it through
SocketX and point it at the relay; your `resume()`, `send`, `receive()` loop and
`cancel(with:reason:)` stay exactly as they are:

```swift
import Foundation
import SocketX

final class Connection {
    private let session = URLSession(configuration: .default)
    private lazy var socketX = SocketXClient(session: session)      // added
    private var task: SocketXWebSocketTask?                         // was URLSessionWebSocketTask?

    func run() async throws {
        // was: session.webSocketTask(with: URL(string: "wss://your-backend.example/chat")!)
        let task = socketX.webSocketTask(with: URL(string: "wss://your-relay.example/chat")!)
        self.task = task
        task.resume()
        try await task.send(.string("hello"))
        let reply = try await task.receive()
        print(reply)
        task.cancel(with: .normalClosure, reason: nil)
    }
}
```

`SocketXWebSocketTask` is its own type that mirrors `URLSessionWebSocketTask`'s methods; it is
not a subclass. Where you store a task, change the property's type as above. Where a helper
takes a `URLSessionWebSocketTask` parameter, change the parameter's type, or give the helper a
small protocol that both types satisfy:

```swift
import Foundation
import SocketX

protocol WebSocketTasking: AnyObject {
    func resume()
    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void)
    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}
extension URLSessionWebSocketTask: WebSocketTasking {}
extension SocketXWebSocketTask: WebSocketTasking {}
```

What stays as it is:

- **Your receive loop and your send calls.** Messages arrive already decrypted, as
  `URLSessionWebSocketTask.Message`, and `send(_:)` encrypts on the way out.
- **Your `URLSession`,** with its configuration, delegate and certificate pinning. SocketX
  makes every request through the session you pass in.
- **Your `URLRequest`'s headers.** They are delivered to your backend encrypted.
- **Your URL's path and query.** Only the host changes, to the relay's. See [The URL](#the-url).

## Quick Links

🚀 **[Quick-start on the Eclypses doc site](https://socketx.eclypses.com/docs/client-libraries/iOS)** - install and integrate in a few minutes. This README is the complete reference.

## Prerequisites

- **iOS 16.0 or later.** The package declares `.iOS(.v16)`; Swift Package Manager refuses to
  resolve it for a lower deployment target.
- **Swift 5.7 or later** (Xcode 14 or later).
- **A SocketX relay, version 2.** This package speaks frame version 2. You need only the
  relay's host: the package finds the relay's own endpoints itself, and your URL never
  includes them.

## How SocketX Works

```
Without SocketX:
[Your app] ←—— WebSocket (TLS) ——→ [Your backend]

With SocketX:
[Your app] ←—— WebSocket (TLS), every message MTE-encrypted ——→ [SocketX relay] ←——→ [Your backend]
     ↑ encrypts and decrypts here                          decrypts and forwards ↑
```

When you call `resume()`, the package:

1. **Asks the relay for its settings** (`GET /api/mte-relay`): its limits, its WebSocket path,
   and a client token.
2. **Opens the WebSocket** to the relay and **pairs** with it: a Kyber-1024 key exchange that
   sets up one MTE encoder and decoder for this connection.
3. **Asks the relay to open your backend socket** at your URL's path, with your request's
   headers, all of it encrypted. Your backend's answer comes back the same way.
4. **Encrypts every message you send and decrypts every message you receive.** Text stays
   text and binary stays binary.

While the connection is open it also, without you doing anything:

- **Keeps an idle connection open** with the relay's keep-alive pings, in both directions.
- **Notices a dead connection.** If the network drops without closing the socket, nothing
  arrives from the relay. After twice the relay's ping interval (about 50 s on the Eclypses
  relays) `receive()` throws `URLError(.timedOut)`. An app that only
  receives learns of it this way, too.
- **Renews its keys** before the pair reaches the relay's limits on bytes or age, without
  interrupting the connection.
- **Splits large messages into fragments** under the relay's frame size and reassembles
  incoming ones. `receive()` always returns whole messages.

It does **not** reconnect on its own. See [Reconnecting](#reconnecting).

## Installation

1. In Xcode, choose **File > Add Package Dependencies...**
2. Enter `https://github.com/Eclypses/mte-socketx-client-ios.git`
3. Choose **Up to Next Minor Version** from `2.5.1`
4. Add the **SocketX** product to your app target.

Or in a `Package.swift`:

<!-- check-doc-samples: skip: a package manifest, not app code -->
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

The package is `mte-socketx-client-ios` and the product is `SocketX`. A copy of the package on
disk is declared with `.package(path: "path/to/mte-socketx-client-ios")` and the same product.

The package pulls in the MTE core (`mte-client-ios`) for you.

## Usage

### Connecting

Create one `SocketXClient` from your `URLSession`, then create tasks from it as you would from
the session. `resume()` returns at once, as `URLSessionTask.resume()` does; the handshake runs
in the background.

```swift
import Foundation
import SocketX

final class Chat {
    private let socketX = SocketXClient(session: URLSession(configuration: .default))
    private var task: SocketXWebSocketTask?

    func open() {
        var request = URLRequest(url: URL(string: "wss://your-relay.example/chat?room=general")!)
        request.setValue("Bearer your-token", forHTTPHeaderField: "Authorization")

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
            case .success(.data(let data)):
                print("received \(data.count) bytes")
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

    func close() {
        task?.cancel(with: .normalClosure, reason: nil)
    }
}
```

The `async` forms, `try await task.send(_:)` and `try await task.receive()`, work as they do
on `URLSessionWebSocketTask`.

You don't need to wait for the connection to open: messages sent before it opens are held and
delivered first, and `receive()` simply waits. Once your backend has accepted, `task.response`
is set. To know when that happens, `try await task.opened()` returns your backend's response,
or throws what ended the task first.

`SocketXClient`'s initializer does not throw and does no network I/O, so creating it on the
main thread is fine.

### The URL

Point the request at the **relay's host**. Keep the **path and query** you used for your
backend: the relay appends them to the backend address it is configured with.

| You request | The relay opens on your backend |
|---|---|
| `wss://your-relay.example/chat?room=general` | `/chat?room=general` |
| `wss://your-relay.example/` | `/` |
| `wss://your-relay.example` (no path) | `/` |

`wss://`, `ws://`, `https://` and `http://` all work. The path and query travel encrypted, and
so do the request's headers. Connection-level headers such as `Host`, `Connection` and
`Upgrade` are dropped, because the relay makes its own connection to your backend. Which
backend a relay fronts is set in the relay's own configuration by whoever runs it.

`task.response` is your **backend's** response to the upgrade, with its headers, once it has
accepted. To ask your backend for a subprotocol, use `webSocketTask(with:protocols:)`; its
choice is in `(task.response as? HTTPURLResponse)?.value(forHTTPHeaderField:
"Sec-WebSocket-Protocol")`.

### Sending

```swift
import Foundation
import SocketX

func sendBoth(on task: SocketXWebSocketTask) async throws {
    try await task.send(.string("a text message"))
    try await task.send(.data(Data([1, 2, 3])))
}
```

You may send before the connection opens, even before `resume()`, as with
`URLSessionWebSocketTask`. Those messages are held and go out first, in order.

A send fails with:

- `POSIXError(.ENOTCONN)` while the connection is closing;
- once the connection has ended, the error it ended with, the same one `receive()` throws (see
  the table below): `POSIXError(.ENOTCONN)` after a clean close, or the failure;
- `SocketXError.messageTooLarge` for a message larger than the relay allows (the server's
  `WS_MAX_MESSAGE_BYTES`, 16 MiB by default). Once the task has opened, `task.maxMessageBytes` gives the limit.

A message larger than the relay's frame size is split into fragments and reassembled at the
other end. You don't need to do anything for this.

### Receiving and the end of a connection

`receive()` returns messages in order. When the connection ends, every message that arrived
before the end is still returned, and then `receive()` throws:

| How it ended | `receive()` throws | `closeCode` |
|---|---|---|
| You called `cancel(with:reason:)` | `POSIXError(.ENOTCONN)` | the code you sent |
| Your backend closed its socket with `1000`, `1001` or no code | `POSIXError(.ENOTCONN)` | `.normalClosure`, reason `target_closed` |
| Your backend closed with any other code, or dropped without closing | `SocketXError.relayError`, `502 upstream_response_failed` | `.invalid` |
| The relay is shutting down | `POSIXError(.ENOTCONN)` | `.goingAway` |
| You called `cancel()` | `URLError(.cancelled)` | `.invalid` |
| The network failed | URLSession's own error (`URLError`, …); `URLError(.timedOut)` if the relay went silent past twice its ping interval | `.invalid` |
| The relay refused | `SocketXError.relayError` | `.invalid` |

**One difference from a direct connection:** the relay does not pass on the close code your
backend chose. A backend that closes with `1000`, `1001` or no code reaches you as
`.normalClosure` with reason `target_closed`. Any other code, `4000` included, reaches you as
a failure, `SocketXError.relayError` `502 upstream_response_failed`, the same as a backend
that drops without closing. If your app acts on a backend's close codes, have the backend
send a final message before it closes.

`URLSessionWebSocketDelegate`'s `didOpenWithProtocol` and `didCloseWith` are **not** called
for SocketX tasks. The open is visible in `task.response`, and the end is visible in
`receive()` and `closeCode`, as above.

### Errors

`SocketXError` is what SocketX adds to URLSession's errors:

| Case | When |
|---|---|
| `.relayError(code:token:message:)` | The relay refused or ended the connection. `code` and `token` name why, for example `502 upstream_connect_failed`. |
| `.upstreamRefused(status:)` | Your backend answered the WebSocket upgrade with `status` instead of 101. The Eclypses relays currently report a backend that refuses as `.relayError` `502 upstream_connect_failed` instead, so handle both. |
| `.protocolError(_:)` | The relay sent something the protocol does not allow, the URL is not a relay at all, or the relay's MTE library build cannot interoperate with this one (the message names the setting). |
| `.codecError(_:)` | An MTE operation failed; the message says what failed. The connection cannot continue. |
| `.messageTooLarge(_:)` | A send over the relay's `maxMessageBytes`. |
| `.clientCertificateRefused(token:message:)` | The relay refused this client's certificate. See [Client certificates and private CAs](#client-certificates-and-private-cas). |
| `.clientIdentityUnavailable(_:)`, `.serverCertificateUntrusted(_:)` | On a client built with `SocketXTLSOptions`: the identity could not be read, or the relay's certificate did not pass this client's trust. |
| `.invalidConfiguration(_:)` | PKCS#12 data that cannot be read, or `setClientIdentity` on a client built with `init(session:)`. |

```swift
import Foundation
import SocketX

func describe(_ error: Error) -> String {
    switch error {
    case SocketXError.relayError(let code, let token, _): return "relay \(code) \(token)"
    case SocketXError.clientCertificateRefused(let token, _): return "certificate refused: \(token)"
    case SocketXError.upstreamRefused(let status): return "backend answered \(status)"
    case let e as SocketXError: return e.localizedDescription
    case let e as URLError: return "network: \(e.code)"
    default: return "\(error)"
    }
}
```

The relay error codes you are most likely to see:

| Code | Token | Meaning |
|---|---|---|
| 502 | `upstream_connect_failed` | The relay could not open your backend socket: wrong path, backend down, or the backend refused it. |
| 487 | `rekey_overdue` | The connection's keys were not renewed in time. The package renews them automatically, so this means it was unable to, for example because the app was suspended. |
| 477 | `invalid_frame` | Something sent data the relay could not accept. |

### Reconnecting

The package never reconnects on its own, just as `URLSessionWebSocketTask` doesn't. A reconnect
it made silently could lose messages that were in flight, and your app is the only thing that
knows whether that matters. If you reconnect today, keep doing it the same way: when
`receive()` throws, create a new task and `resume()` it, backing off between attempts. A relay
shutdown (`closeCode == .goingAway`) and most failures are worth retrying. A refused client
certificate (`.clientCertificateRefused`) and an untrusted relay certificate
(`.serverCertificateUntrusted`) are not: they fail the same way until the identity or the trust
is fixed.

### Logging

The package logs to the unified log under the subsystem `SocketX`, at the Info level. It
records each connection's open, clean close, key renewal and relay shutdown, and every
failure, naming the relay's host. A successful connection logs a line like:

```
your-relay.example: open, MTE-encrypted (frame v2, Kyber-1024 pair)
```

which is also how to confirm your traffic is going through the relay. Xcode's console shows
it. In Console.app, filter on the subsystem `SocketX` and turn on **Include Info Messages**.
From a terminal, for a simulator:

```
xcrun simctl spawn booted log stream --info --predicate 'subsystem == "SocketX"'
```
It never logs message contents, keys, tokens, or your URL's path and query.

To capture the log to a file, for example to attach to a support request:

```swift
import SocketX

func captureLog() throws -> String? {
    SocketXClient.enableFileLogging(true)
    // ... reproduce the problem, then:
    let log = try SocketXClient.readLogFile()
    SocketXClient.clearLogFile()
    return log
}
```

Leave file logging off in normal release builds.

## Client certificates and private CAs

A relay that terminates TLS can require a client certificate (mutual TLS) on every route, or
only on some host names, and can allow only certain certificates. To present one, or to trust
only your own certificate authority for the relay, build the client with `SocketXTLSOptions`:

```swift
import Foundation
import Security
import SocketX

func makeSocketX(p12: Data, password: String, caDER: Data) throws -> SocketXClient {
    let identity = try SocketXClientIdentity.pkcs12(p12, password: password)
    guard let ca = SecCertificateCreateWithData(nil, caDER as CFData) else {
        throw SocketXError.invalidConfiguration("the CA is not a DER certificate")
    }
    let tls = SocketXTLSOptions(clientIdentity: identity, trustedCertificates: [ca])
    return SocketXClient(configuration: .default, tls: tls)
}
```

Then create tasks from it exactly as before. The identity goes on every connection a connect
makes (discovery and the WebSocket upgrade), and only when the relay asks for a certificate,
so the same client still works against a relay that does not.

**The identity.** Three sources:

| Source | Use |
|---|---|
| `SocketXClientIdentity.pkcs12(_:password:)` | PKCS#12 bytes, read at once. Intermediates in the file are sent after the leaf; the self signed root is not. |
| `SocketXClientIdentity.keychain(label:accessGroup:)` | A `kSecClassIdentity` item by its `kSecAttrLabel`, in your app's keychain access groups. It is read again for every connect, so a renewed certificate stored under the same label needs no call. Identities installed by a configuration profile are in Apple's access group and cannot be read here: ship the identity as PKCS#12, or store it with `SecItemAdd` from your app. |
| `SocketXClientIdentity.identity(_:certificates:)` | A `SecIdentity` you already hold, with its intermediates (leaf excluded). |

iOS 16 and 17 may not read the PKCS#12 that OpenSSL 3 writes by default (PBES2, AES-256-CBC
and a SHA256 MAC); iOS 18 reads it, and the older versions are untested. Export it in the form
every version reads:

```
openssl pkcs12 -export -in client.crt -inkey client.key -certfile ca.crt -name client \
  -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1 -out client.p12
```

A file that cannot be read throws `.invalidConfiguration` with that command in its message.

**Trust.** With `trustedCertificates` set, only those anchors are trusted for the relay's
certificate, and its host name is checked against the URL; nil or an empty list uses the
system's trust. Trust is fixed for the client's life.

**App Transport Security.** A relay whose certificate comes from a private CA also needs an App
Transport Security exception for its host in the app target's `Info.plist`; ATS covers `wss://`
too. ATS checks the certificate against the system's trust before the client's own check runs, so
without the exception the connect fails with `URLError` -1200, "A TLS error caused the secure
connection to fail", not `.serverCertificateUntrusted`. ATS exempts `localhost`, so a relay on your
Mac reached from the Simulator works without the exception; a device, or any other host name, needs
it. A test run by `swift test` has no ATS either.

```xml
<key>NSAppTransportSecurity</key>
<dict>
  <key>NSExceptionDomains</key>
  <dict>
    <key>your-relay.example</key>
    <dict>
      <key>NSExceptionAllowsInsecureHTTPLoads</key>
      <true/>
    </dict>
  </dict>
</dict>
```

The key is the host alone, without scheme, port or path. If `NSAppTransportSecurity` is already
there, add the host under its `NSExceptionDomains`. The exception lifts ATS's checks for that host
only, which also lets the app use plain `http` there; the connection to the relay stays HTTPS, and
the client still trusts only `trustedCertificates` for it.

**Your session.** A client built with `init(configuration:tls:)` makes its own `URLSession`
from `configuration` for each connect and answers the TLS challenges itself, so a session
delegate of yours is not involved. A client built with `init(session:)` is unchanged: your
session's delegate answers every challenge, as before.

**Changing the identity.** `setClientIdentity(_:)` changes it for the next connect; sockets
already open keep theirs. Every connect uses a new `URLSession`, so it makes a full TLS
handshake with the new identity unless iOS resumes an earlier TLS session for the same host
and port; the new identity is then presented at the next full handshake. Passing nil presents
none.

```swift
import Foundation
import SocketX

func rotate(_ socketX: SocketXClient, to renewed: Data, password: String) throws {
    try socketX.setClientIdentity(SocketXClientIdentity.pkcs12(renewed, password: password))
}
```

**When the relay refuses.** These arrive from `receive()`, `send(_:)` and `opened()`:

| Error | Meaning |
|---|---|
| `.clientCertificateRefused(token: "client_cert_required", message:)` | The host requires a certificate and none was presented (HTTP 484 from the relay). |
| `.clientCertificateRefused(token: "client_cert_forbidden", message:)` | The certificate is not in the host's allowed list (484). |
| `.clientCertificateRefused(token: "authz_revoked", message:)` | It was revoked, expired, or left the allowed list while the socket was open (close 4084). |
| `.clientCertificateRefused(token: "handshake_refused", message:)` | The relay asked for a certificate and the connection failed within 10 seconds with no HTTP answer: no certificate under a relay that requires one, or one that is expired, revoked or from another CA. A network drop at that moment reads the same. |
| `.clientIdentityUnavailable(_:)` | The identity could not be read (no keychain item with that label, or the device is locked and the item is readable only while unlocked). Nothing was sent; the next connect reads it again. |
| `.serverCertificateUntrusted(_:)` | The relay's certificate did not pass this client's trust: not from `trustedCertificates` (or the system's anchors), expired, or for another host name. |

Do not reconnect on `.clientCertificateRefused` or `.serverCertificateUntrusted`: someone has
to fix the identity, the relay's allowed list or the trust first. `487 rekey_overdue` after a
certificate expires keeps its usual meaning.

## Using your own MTE build

SocketX depends on the public MTE build (`mte-client-ios`) and carries that build's licence. If
your organization licenses its own MTE build from Eclypses, SocketX runs on it without code
changes. Make two changes to the app: swap the package, and give SocketX your build's licence.

### 1. Swap the package

Your MTE build must be a Swift package laid out like the public one: the package's **folder is
named `mte-client-ios`**, and its product and module are both `Mte`. Add it to the app as a local
package and link its `Mte` product to the app target. In Xcode, use **File > Add Package
Dependencies... > Add Local...**. In XcodeGen:

```yaml
packages:
  SocketX:
    url: https://github.com/Eclypses/mte-socketx-client-ios.git
    from: 2.5.1
  Mte:
    path: ../vendor/mte-client-ios      # your build
targets:
  App:
    dependencies:
      - package: SocketX
        product: SocketX
      - package: Mte
        product: Mte
```

Swift Package Manager then uses your package wherever SocketX asks for `mte-client-ios`. That
includes Relay, if the app uses it. Check the build log: under "Resolved source packages",
`Mte:` shows your local path, and no `mte-client-ios` URL is listed. Under any other folder name
the build fails with `unable to override package 'Mte' because its identity 'mte-client-ios'
doesn't match override's identity (directory name)`.

### 2. Give SocketX the licence

Add your build's licence to the app's `Info.plist`:

```xml
<key>MteLicenseCompany</key>
<string>Your Company, Inc.</string>
<key>MteLicenseKey</key>
<string>(the key that came with your MTE build)</string>
```

At its first connection, SocketX settles the licence once for the whole app:

1. If MTE already works, because the app or Relay licensed it, SocketX leaves it alone.
2. Otherwise it uses the licence in `Info.plist`.
3. Otherwise it uses the public licence built into SocketX.

Set both keys or neither. With only one, connections fail instead of falling back. Relay reads the
same two keys, so one entry covers both libraries. On success SocketX logs `MTE 4.2.1 licensed to
"Your Company, Inc." from Info.plist`. It never logs the key.

**Licensing in code instead.** If the app calls `MteBase.initLicense(company, key)` itself, it must
do so **before the first `resume()`**. MTE's licence is shared by the whole app, and an MTE build
refuses any licence but its own. Without an `Info.plist` licence, a connection that starts first
tries the public licence. Your build refuses it, and SocketX fails for the rest of the run. A
refused licence also leaves MTE unlicensed until someone calls `initLicense` again with the right
one. The `Info.plist` keys avoid this ordering rule.

**If the licence is refused**, the task ends with `SocketXError.codecError`. Its message names the
company and where the licence came from, never the key: `MTE license check failed: this MTE build
refused the license for "Your Company, Inc." from Info.plist (MteLicenseCompany, MteLicenseKey).
Check both values against the license that came with your MTE build.` If the message names the
public licence instead, the app is linked against your build but gives SocketX no licence for it:
add the `Info.plist` keys.

The licence is fixed when the app is built, so a wrong one fails on every launch, starting with
the first run in development. If your build pipeline sets the keys per configuration, run the
Release build once before you ship it.

The relay must use the same MTE settings as your build; a mismatch fails the connection with a
`.protocolError` that names the setting. Your Eclypses contact configures the relay to match.

## Troubleshooting

**`SocketXError.protocolError`: "your-host is not an MTE relay: /api/mte-relay answered 404"**

The URL points at something that is not a SocketX relay, most often your backend itself. Use
the relay's host. SocketX cannot talk to a plain WebSocket server.

**`SocketXError.relayError` `502 upstream_connect_failed`**

The relay is working, but it could not open your backend socket at your URL's path. Check the
path and query, and check that the backend is up and accepts that path when you connect to
it directly.

**`URLError`s such as `.cannotFindHost`**

These are network failures, thrown exactly as URLSession throws them. Check the host name,
the device's connection, and any VPN. A VPN with its own DNS may not resolve a public relay's
name.

**The connection drops when the app goes to the background**

iOS suspends background network activity. When the app returns, reconnect: see
[Reconnecting](#reconnecting). An app suspended long enough can also see `487
rekey_overdue`, for the same reason.

## API Reference

### `SocketXClient`

| Member | Description |
|---|---|
| `init(session: URLSession = .shared)` | The factory. Every request is made through `session`. |
| `init(configuration: URLSessionConfiguration = .default, tls: SocketXTLSOptions)` | A factory that presents a client certificate and can trust only your CA. Each connect gets its own session from `configuration`. |
| `setClientIdentity(_: SocketXClientIdentity?) throws` | Changes the identity for the next connect. Throws `.invalidConfiguration` on a client built with `init(session:)`. |
| `webSocketTask(with: URL) -> SocketXWebSocketTask` | A task for your backend socket, reached through the relay named by the URL's host. |
| `webSocketTask(with: URL, protocols: [String])` | The same, asking your backend for one of `protocols`. |
| `webSocketTask(with: URLRequest)` | A task for the request; its headers reach your backend encrypted. |
| `static enableFileLogging(_ enabled: Bool)` | Captures the log to a file in the app's caches directory. |
| `static readLogFile() throws -> String?` | The captured log, or nil. |
| `static clearLogFile()` | Deletes the captured log. |

### `SocketXWebSocketTask`

It mirrors `URLSessionWebSocketTask`:

| Member | Behaviour |
|---|---|
| `resume()` | Starts the connection and returns at once. |
| `send(_:completionHandler:)`, `send(_:) async throws` | Encrypts and sends a `URLSessionWebSocketTask.Message`. |
| `receive(completionHandler:)`, `receive() async throws` | The next message, decrypted. See [Receiving](#receiving-and-the-end-of-a-connection). |
| `cancel(with:reason:)` | A clean close with that code. |
| `cancel()` | Drops the connection at once. |
| `opened() async throws -> URLResponse` | Returns once your backend has accepted, or throws what ended the task first. Rarely needed: sends before the open are held. |
| `sendPing(pongReceiveHandler:)` | A WebSocket ping to the relay. |
| `closeCode`, `closeReason` | Set when the connection closes cleanly. |
| `response` | Your backend's response to the upgrade, once it has accepted. |
| `maxMessageBytes` | SocketX's addition: the largest message `send` accepts, once open; nil before. |
| `state` | A `URLSessionTask.State`. |
| `originalRequest` | The request the task was created with. A `URLRequest`, not optional as on `URLSessionTask`: write `task.originalRequest.url`, not `task.originalRequest?.url`. |

### `SocketXTLSOptions` and `SocketXClientIdentity`

| Member | Description |
|---|---|
| `SocketXTLSOptions(clientIdentity:trustedCertificates:)` | Both optional. Trusted certificates compare as a set, and an empty list is the same as nil. |
| `SocketXClientIdentity.pkcs12(_ data: Data, password: String) throws` | Reads PKCS#12 now; throws `.invalidConfiguration` with the reason. |
| `SocketXClientIdentity.keychain(label: String, accessGroup: String? = nil)` | A keychain identity, read for every connect. |
| `SocketXClientIdentity.identity(_ identity: SecIdentity, certificates: [SecCertificate] = [])` | An identity you hold, with its intermediates. |

## Upgrading to the client certificate release

- **`SocketXError` has four new cases**, so an exhaustive `switch` over it needs them or a
  `default`.
- **A refused client certificate is `.clientCertificateRefused`.** Code that matched
  `.relayError(code: 484, ...)` for `client_cert_required`, `client_cert_forbidden` or
  `authz_revoked` gets `.clientCertificateRefused(token:message:)` instead. Other 484 reasons
  are still `.relayError`.

## Upgrading from 2.3.x

2.5.0 speaks frame version 2, needs a version 2 relay, and replaces the API:

- **`SocketXClient(task:)` and its callback properties are gone.** Create tasks with
  `SocketXClient(session:).webSocketTask(with:)` and keep the `URLSessionWebSocketTask` code
  you had before SocketX: `resume()`, `send`, the `receive()` loop and `cancel(with:reason:)`.
- **`SocketXError`'s cases are different.** Network failures are now URLSession's own
  errors, and relay refusals are `.relayError` with a code and token.
- **Point at a version 2 relay.** Frame version 2 relays answer `GET /api/mte-relay`.

## Contact Eclypses

**Email:** [customer_support@eclypses.com](mailto:customer_support@eclypses.com)  
**Web:** [www.eclypses.com](https://www.eclypses.com)  
**Developer Portal:** [developers.eclypses.com/dashboard](https://developers.eclypses.com/dashboard)

All trademarks of Eclypses Inc. may not be used without Eclypses Inc.'s prior written consent.
