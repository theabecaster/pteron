// swift-tools-version: 6.1
import PackageDescription

// Rex over SSH: a `RexTransport` whose sockets run through one SSH connection to the computer's
// Rex socket. A package of its own, so that RexKit stays Foundation only and its tests need
// nothing from the network. The app and these tests use it; the extensions and the watch don't.
let package = Package(
    name: "RexSSH",
    platforms: [.iOS(.v18), .macOS(.v14)],
    products: [.library(name: "RexSSH", targets: ["RexSSH"])],
    // Exact versions of everything, the packages that only the others need too (the last three):
    // what the app is built from changes only with a commit here. Package.resolved holds each
    // one's commit, and CI builds from exactly those.
    dependencies: [
        .package(path: "../RexKit"),
        .package(path: "../NIOSSH"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.1"),
        .package(url: "https://github.com/apple/swift-nio-transport-services.git", exact: "1.28.1"),
        .package(url: "https://github.com/apple/swift-collections.git", exact: "1.7.8"),
        .package(url: "https://github.com/apple/swift-system.git", exact: "1.9.1"),
        .package(url: "https://github.com/apple/swift-asn1.git", exact: "1.8.1"),
    ],
    targets: [
        .target(
            name: "RexSSH",
            dependencies: [
                "RexKit",
                "NIOSSH",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOTransportServices", package: "swift-nio-transport-services"),
            ],
            // For size in Release, as NIOSSH.
            swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))]
        ),
        .testTarget(
            name: "RexSSHTests",
            dependencies: [
                "RexSSH", "RexKit", "NIOSSH",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                // Not for the tests: a package that no target names is a warning, and naming these
                // here is what lets their versions be fixed above.
                .product(name: "DequeModule", package: "swift-collections"),
                .product(name: "SystemPackage", package: "swift-system"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
            ]
        ),
    ]
)
