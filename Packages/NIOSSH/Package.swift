// swift-tools-version: 6.1
import PackageDescription

// The SSH library: a copy of apple/swift-nio-ssh with four changes. PATCHES.md names the upstream
// commit, each change and when it goes; Sources and Tests are otherwise upstream's, byte for byte
// (scripts/check-nio-ssh.sh). Only RexSSH uses it. Don't edit it for style.
//
// Built for size in Release: it is most of what SSH adds to the app. Its warnings are upstream's,
// not ours, so they are off.
let settings: [SwiftSetting] = [
    .enableUpcomingFeature("MemberImportVisibility"),
    .unsafeFlags(["-suppress-warnings"]),
    .unsafeFlags(["-Osize"], .when(configuration: .release)),
]

let package = Package(
    name: "NIOSSH",
    platforms: [.iOS(.v18), .macOS(.v14)],
    products: [.library(name: "NIOSSH", targets: ["NIOSSH"])],
    // Exact versions, the ones these need in turn too (Packages/RexSSH/Package.swift).
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.1"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.4.0"),
        .package(url: "https://github.com/apple/swift-atomics.git", exact: "1.3.1"),
    ],
    targets: [
        .target(
            name: "NIOSSH",
            dependencies: [
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOFoundationCompat", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Atomics", package: "swift-atomics"),
            ],
            swiftSettings: settings
        ),
        .testTarget(
            name: "NIOSSHTests",
            dependencies: [
                "NIOSSH",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "NIOFoundationCompat", package: "swift-nio"),
            ],
            swiftSettings: settings
        ),
    ]
)
