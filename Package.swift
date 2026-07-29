// swift-tools-version: 5.7

import PackageDescription
import Foundation

// Version: 2.2.0
// Mte Version: 4.2.1

// mte-client-ios dependency resolution:
//   - If the sibling package is checked out next to this repo (local development),
//     resolve it by path so local edits are picked up with no publish step.
//   - Otherwise (CI agents, external consumers), resolve the published package
//     from GitHub by version. SPM resolves by tag, so `from:` matches `v4.2.1`.
// An explicit MTE_CLIENT_IOS_PATH env var overrides the auto-detection.
let mteClientRemoteURL = "https://github.com/Eclypses/mte-client-ios.git"
let mteClientVersion = "4.2.1"

func mteClientLocalPath() -> String? {
    if let override = ProcessInfo.processInfo.environment["MTE_CLIENT_IOS_PATH"],
       !override.isEmpty {
        return override
    }
    let sibling = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // .../mte-socketx-client-ios
        .deletingLastPathComponent()   // .../Packages
        .appendingPathComponent("mte-client-ios")
    return FileManager.default.fileExists(atPath: sibling.path) ? sibling.path : nil
}

let mteClientDependency: Package.Dependency = {
    if let path = mteClientLocalPath() {
        return .package(path: path)
    }
    return .package(url: mteClientRemoteURL, from: Version(stringLiteral: mteClientVersion))
}()

let package = Package(
    name: "MteSocketXClient",
    platforms: [
        .iOS(.v16),
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "SocketXClient",
            targets: ["SocketXClient"]),
    ],
    dependencies: [
        mteClientDependency
    ],
    targets: [
        .target(
            name: "SocketXClient",
            dependencies: [
                .product(name: "MteClient", package: "mte-client-ios")
            ],
            path: "SocketXClient"
        ),
        .testTarget(
            name: "SocketXClientTests",
            dependencies: [
                .target(name: "SocketXClient")
            ],
            path: "Tests/SocketXClientTests"
        ),
    ]
)
