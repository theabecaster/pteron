// swift-tools-version: 6.0
import PackageDescription

// The protocol half of the link benchmark (scripts/bench/link/run.mjs): RexKit as the app uses it,
// with no app around it. Not part of any product.
let package = Package(
    name: "LinkHarness",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "../../../../Packages/RexKit")],
    targets: [.executableTarget(name: "linkharness", dependencies: ["RexKit"])]
)
