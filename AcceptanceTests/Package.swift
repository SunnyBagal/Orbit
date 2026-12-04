// swift-tools-version: 6.0
import PackageDescription

// Acceptance driver (SPEC seam 2): drives the installed /Applications/Orbit.app from outside
// with the real pasteboard, CGEvent input and Accessibility queries. It imports no app code.
// Only the owner runs the driver (it needs Accessibility); CI builds it and runs the unit tests
// of its pure parts.
let package = Package(
  name: "AcceptanceTests",
  platforms: [.macOS(.v15)],
  products: [
    .executable(name: "orbit-acceptance", targets: ["orbit-acceptance"]),
  ],
  targets: [
    // Pure parts: catalog, results, verdicts, geometry, tokens, options. No AppKit, no I/O
    // beyond writing result files.
    .target(name: "AcceptanceCore"),
    // The driver itself: AppKit, Accessibility, CGEvent, read-only SQLite.
    .executableTarget(name: "orbit-acceptance", dependencies: ["AcceptanceCore"]),
    .testTarget(name: "AcceptanceCoreTests", dependencies: ["AcceptanceCore"]),
  ]
)
