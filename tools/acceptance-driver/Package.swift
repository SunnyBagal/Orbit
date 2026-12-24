// swift-tools-version: 6.0
import PackageDescription

// Acceptance driver (issue 138, SPEC seam 2): drives a test copy of Orbit, never the installed app, from
// outside with the real pasteboard, CGEvent input and Accessibility queries. It imports no app
// code. It runs the checks in AcceptanceTests/ (frozen) by implementing their harness
// protocols; this folder is protected but not frozen, so the driver can be fixed after a run.
// Only the owner runs the driver (it needs Accessibility); CI builds it and runs the unit
// tests of its pure parts.
let package = Package(
  name: "acceptance-driver",
  platforms: [.macOS(.v15)],
  products: [
    .executable(name: "orbit-acceptance", targets: ["orbit-acceptance"]),
  ],
  dependencies: [
    .package(path: "../../AcceptanceTests"),
  ],
  targets: [
    // Pure parts: options, panel geometry, synthetic tokens, store statements, result files.
    .target(name: "DriverCore", dependencies: [.product(name: "AcceptanceChecks", package: "AcceptanceTests")]),
    // The driver itself: AppKit, Accessibility, CGEvent, AppleScript, read-only SQLite.
    .executableTarget(name: "orbit-acceptance", dependencies: [
      "DriverCore", .product(name: "AcceptanceChecks", package: "AcceptanceTests"),
    ]),
    .testTarget(name: "DriverCoreTests", dependencies: [
      "DriverCore", "orbit-acceptance", .product(name: "AcceptanceChecks", package: "AcceptanceTests"),
    ]),
  ]
)
