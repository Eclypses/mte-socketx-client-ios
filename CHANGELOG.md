# Changelog

All notable changes to this project will be documented in this file.

## [2.5.1] - 2026-12-08

### Fixed
- **A refused client certificate reported as an untrusted server.** A relay that refuses the
  client's certificate after it was accepted earlier, for example because it was revoked,
  ends the handshake with TLS alert 42. URLSession reports that with the server trust code
  (`-1202`), and the connect failed with `serverCertificateUntrusted`, which blamed the relay's
  certificate. It now fails with `clientCertificateRefused` `handshake_refused`, as an expired
  certificate already did. The client now checks the relay's certificate under system trust
  too, only to learn that it passed; the decision and the error for a certificate that fails
  are unchanged. Found by lab row R4; row R4s covers system trust.

### Docs
- The README said there was no open event; `opened()` returns once your backend has accepted.
  It also said a send after the connection failed throws `ENOTCONN`; it throws the error the
  connection ended with, as `receive()` does.

## [2.5.0] - 2026-12-02

Frame version 2 over WebSocket, released as 2.5.0. **Requires a version 2 SocketX relay.**
An app on a SocketX Server 1.x relay pins 2.3.0 exactly. An "Up to Next Major" rule from
2.3.0 picks up 2.5.0 on the next package update, and the app stops connecting. The README
now recommends "Up to Next Minor" from 2.5.0.
(2.3.0 was published without a changelog entry; its changes are in the git history.)

### Added
- **A `URLSessionWebSocketTask`-shaped API.** `SocketXClient(session:).webSocketTask(with:)`
  returns a `SocketXWebSocketTask` with `resume()`, `send(_:)`, `receive()` (async and
  completion-handler forms), `cancel(with:reason:)`, `cancel()`, `sendPing`, `closeCode`,
  `closeReason`, `response` and `state`. A caller keeps its existing receive loop.
- **Frame version 2.** Discovery (`GET /api/mte-relay`), a Kyber-1024 pairing carried in
  OPEN/OPEN_ACK, and the backend socket opened by an encrypted REQUEST. The request's path,
  query and headers travel encrypted, and `response` carries the backend's 101 headers.
- **In-band rekey** at 80 % of the relay's `maxPairBytes` or `maxPairSeconds`, without
  interrupting the connection. **Fragmentation** over the relay's frame size.
  **Keep-alive**: the relay's PINGs are answered, and the client PINGs on the relay's
  `pingIntervalSeconds` with jitter (section 7). **Dead-connection detection:** a connection
  that reads nothing for twice that interval throws `URLError(.timedOut)` from `receive()`.
- Each connection's open, clean close, key renewal and relay shutdown are logged at INFO
  (subsystem `SocketX`), naming the relay host only.
- **The relay's MTE profile is checked** against this library's before pairing (spec section
  12). A build that cannot interoperate fails at connect with `.protocolError` naming the
  setting, instead of an ERROR 490 after a Kyber pairing.
- **Use your own MTE build.** An app linked against its own MTE build can give SocketX that
  build's licence in `Info.plist` (`MteLicenseCompany`, `MteLicenseKey`). Relay reads the same
  keys. See "Using your own MTE build" in the README, which also covers swapping the
  `mte-client-ios` package.
- **`SocketXWebSocketTask.maxMessageBytes`**, the largest message `send` accepts once open:
  the relay's `maxMessageBytes`, or less if the message would need more than 1024 fragments.
- **Client certificates and private CAs.** `SocketXClient(configuration:tls:)` takes
  `SocketXTLSOptions`: a `SocketXClientIdentity` (PKCS#12, a keychain label or a
  `SecIdentity`) presented whenever the relay asks for a certificate, and optional
  `trustedCertificates` that replace the system's trust for the relay. Each connect makes its
  own `URLSession` from the configuration. `setClientIdentity(_:)` changes the identity for the
  next connect. `init(session:)` is unchanged.
- `SocketXError.clientCertificateRefused(token:message:)` for a refused certificate (tokens
  `client_cert_required`, `client_cert_forbidden`, `authz_revoked` from the relay, and
  `handshake_refused` when the connection fails within 10 seconds of the relay asking for a
  certificate with no HTTP answer), `.clientIdentityUnavailable`,
  `.serverCertificateUntrusted` and `.invalidConfiguration`.
- A relay error answer to discovery carries the relay's message into the error.

### Changed
- **`SocketXError`** is now `.relayError(code:token:message:)`, `.upstreamRefused(status:)`,
  `.protocolError`, `.codecError` and `.messageTooLarge`. Network failures are thrown as
  URLSession's own errors.
- SocketX no longer licenses MTE if MTE already works, so a licence set by the app or by Relay is
  left alone. Before, SocketX always applied its built-in licence. On an MTE build that refuses
  it, that call also un-licensed MTE for the rest of the app. A refused licence's `.codecError`
  says which licence it was and where it came from (company only, never the key).
- **Source breaking:** a 484 `client_cert_required`, `client_cert_forbidden` or
  `authz_revoked` (also close 4084) throws `.clientCertificateRefused` instead of
  `.relayError(code: 484, ...)`, and an exhaustive `switch` over `SocketXError` needs the four
  new cases.
- The wire copy is synced from Relay iOS: the registry's 484 `client_cert_required` and
  `client_cert_forbidden` (both stop) and the newer discovery vectors.

### Fixed
- A relay that advertises `maxPairBytes` 0, the current server default, which means no byte
  trigger, no longer makes every frame start a rekey. A zero `maxPairSeconds` is ignored the
  same way.

### Removed
- `SocketXClient(task:)` and its `onConnected` / `onMessageReceived` / `onBinaryReceived` /
  `onError` callbacks, with the version 1 protocol behind them.
- The public `extension String: LocalizedError`, which made every `String` in a
  customer's app a `LocalizedError`.
- The static `currentClient` that sent every client's errors to the last one created.

## [2.2.0] - 2026-07-28

### Added
- `Package.swift` now resolves `mte-client-ios` via a dual pattern: the checked-out sibling package during local development, otherwise the published package from `https://github.com/Eclypses/mte-client-ios.git` (`from: "4.2.1"`). The package is publicly resolvable via SPM.
- Added an MIT `LICENSE`.

### Changed
- Extracted embedded MTE (Core, MKE, Kyber, Mte xcframework) into a standalone `mte-client-ios` package dependency; SocketXClient now depends on the `MteClient` SPM product instead of bundling MTE directly.


## [2.1.5] - 2026-02-18

### Added
-

### Changed
- Minor update to test for divergent branches.

### Fixed
-


## [2.1.4] - 2026-02-17

### Added
-

### Changed
- 

### Fixed
- Edited release script to run if local is ahead but still block if local is behind remote.


## [2.1.3] - 2026-02-17

### Added
- Added `release.sh` git preflight safeguards to require a clean, synced `develop` before releasing.

### Changed
- Updated `release.sh` post-release push guidance to `git push origin develop $TAG_VERSION`.

### Fixed
- Hardened Azure coverage parsing in `azure-pipelines.yml` to handle differing `xccov` output formats and avoid false CI failures on `master` merges.
- Prevented release-time branch divergence by blocking release runs when local `develop` is ahead/behind/diverged from `origin/develop`.
- Added `release.sh` checks to fail on existing local/remote release tags before tagging.


## [2.1.2] - 2026-02-17

### Added
- Added pipeline YAML lint step to fail fast on formatting/indentation errors in `azure-pipelines.yml`.

### Changed
- Reworked CI test flow for iOS-only validation: simulator tests on `develop`/PRs and coverage-gated simulator tests on `master`.

### Fixed
- Removed `@retroactive` from `String` LocalizedError conformance for Azure Swift toolchain compatibility.
- Corrected `azure-pipelines.yml` indentation/formatting issues that caused Azure YAML parse failures.


## [2.1.1] - 2026-02-17

### Added
-

### Changed
-

### Fixed
- Corrected formatting in azure-pipelines.yml


## [2.1.0] - 2026-02-17

### Added
- Added testing suite with required coverage on merge to master

### Changed
- 

### Fixed
-


## [2.0.2] - 2026-01-20

### Added
- 

### Changed
- Edited README.md to provide very detailed implementation guidelines
- Edited release.sh to properly update the [Unreleased] section
    
### Removed
- 


## [2.0.1] - 2025-1-8

### Added
- Added dev_docs directory with library context and release steps

### Changed
- Edited release.sh to better handle version bumping and tagging
- Updated azure-pipelines.yml to remove dev_docs directory and release.sh upon push to public GitHub.
    
### Removed
    - Removed local-only notes file. Replacement is dev_docs/UPCOMING_UPDATED.md   

## [2.0.0] - 2025-12-23

### Added
- Support for Dependency Injection via `init(task: URLSessionWebSocketTask)`.
- Added `release.sh` script to automate versioning, tagging, and changelog updates.

### Changed
- Refactored `SocketXClient` to accept an existing `URLSessionWebSocketTask`, allowing for custom `URLSession` configurations (headers, pinning, etc).
- Updated `Manager` room path extraction logic to use `URLComponents` for better robustness.
- Updated `README.md` to reflect new initialization pattern.

### Removed
- `init(url: String)` initializer (Breaking Change).



## [1.0.1] - 2025-11-12

### Added
- README.md and CHANGELOG.md

### Changed
- Cleaned up comments
- Bumped Version to 1.0.1
    
### Fixed
- Updated pipeline.yaml to reference correct repo 



## [1.0.0] - 2025-9-24

### Added
- Initial commit

### Changed
    
### Fixed



[2.0.0]: https://github.com/Eclypses/mte-socketx-client-ios/releases/tag/v2.0.0

[2.0.1]: https://github.com/Eclypses/mte-socketx-client-ios/releases/tag/v2.0.1

[2.0.2]: https://github.com/Eclypses/mte-socketx-client-ios/releases/tag/v2.0.2

[2.1.0]: https://github.com/Eclypses/mte-socketx-client-ios/releases/tag/v2.1.0

[2.1.1]: https://github.com/Eclypses/mte-socketx-client-ios/releases/tag/v2.1.1

[2.1.2]: https://github.com/Eclypses/mte-socketx-client-ios/releases/tag/v2.1.2

[2.1.3]: https://github.com/Eclypses/mte-socketx-client-ios/releases/tag/v2.1.3

[2.1.4]: https://github.com/Eclypses/mte-socketx-client-ios/releases/tag/v2.1.4

[2.1.5]: https://github.com/Eclypses/mte-socketx-client-ios/releases/tag/v2.1.5

[2.2.0]: https://github.com/Eclypses/mte-socketx-client-ios/releases/tag/v2.2.0

[2.5.0]: https://github.com/Eclypses/mte-socketx-client-ios/releases/tag/v2.5.0
