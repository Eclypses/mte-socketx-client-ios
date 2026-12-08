// swift-tools-version: 5.7

import PackageDescription
import Foundation

// Version: 2.5.1
// Mte Version: 4.2.1

// mte-client-ios dependency resolution:
//   - By default, resolve the published package from GitHub by version (SPM resolves
//     by tag, so `from:` matches `v4.2.1`). This is REQUIRED: SPM forbids a package
//     that is itself consumed by version (as this lib is, via the plugins' `from:`)
//     from depending on a *path* (unstable) package. So there is deliberately NO
//     filesystem sibling auto-detection here — that produced an illegal path dep and
//     broke transitive resolution for every version-pinned consumer (CI, TestFlight).
//   - Set MTE_CLIENT_IOS_PATH only when developing mte-client-ios itself locally
//     (i.e. when THIS package is the root, e.g. `swift build`), not for consumers.
let mteClientRemoteURL = "https://github.com/Eclypses/mte-client-ios.git"
let mteClientVersion = "4.2.1"

func mteClientLocalPath() -> String? {
    if let override = ProcessInfo.processInfo.environment["MTE_CLIENT_IOS_PATH"],
       !override.isEmpty {
        return override
    }
    return nil
}

let mteClientDependency: Package.Dependency = {
    if let path = mteClientLocalPath() {
        return .package(path: path)
    }
    return .package(url: mteClientRemoteURL, from: Version(stringLiteral: mteClientVersion))
}()

let package = Package(
    name: "SocketX",
    platforms: [
        .iOS(.v16),
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "SocketX",
            targets: ["SocketX"]),
    ],
    dependencies: [
        mteClientDependency
    ],
    targets: [
        // The frame version 2 codec, copied from Relay's RelayWire target by
        // scripts/sync_wire.py (see WIRE_PROVENANCE). Internal: not a product. Named
        // SocketXWire because an app linking both libraries cannot hold two modules
        // called RelayWire.
        .target(
            name: "SocketXWire",
            path: "SocketXWire"
        ),
        .target(
            name: "SocketX",
            dependencies: [
                "SocketXWire",
                .product(name: "Mte", package: "mte-client-ios")
            ],
            path: "SocketX"
        ),
        .testTarget(
            name: "SocketXWireTests",
            dependencies: ["SocketXWire"],
            path: "Tests/SocketXWireTests",
            resources: [.copy("spec-vectors")]
        ),
        .testTarget(
            name: "SocketXTests",
            dependencies: [
                .target(name: "SocketX")
            ],
            path: "Tests/SocketXTests",
            // The test PKI from scripts/make_mtls_fixtures.sh.
            resources: [.copy("Fixtures/mtls")]
        ),
    ]
)
