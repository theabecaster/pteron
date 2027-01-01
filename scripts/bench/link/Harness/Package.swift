// swift-tools-version: 6.0
import PackageDescription

// The protocol half of the link benchmark (scripts/bench/link/run.mjs): RexKit as the app uses it,
// with no app around it. Not part of any product. REXKIT names another checkout's package to
// measure (against.sh); without it this checkout's is.
let package = Package(
    name: "LinkHarness",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: Context.environment["REXKIT"] ?? "../../../../Packages/RexKit")],
    targets: [.executableTarget(name: "linkharness", dependencies: ["RexKit"])]
)
