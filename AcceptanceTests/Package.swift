// swift-tools-version: 6.0
import PackageDescription

// Orbit's acceptance checks (issue 138): what each acceptance ID does and how its verdict is
// reached. Frozen once on main (CLAUDE.md), so it is laid out for later slices to add files
// only, never to edit one:
//
// - Each slice is a folder under Sources/AcceptanceChecks/ (Slice1/, Slice2/, …) with its own
//   harness protocol and one `CheckSlice` subclass that lists its checks. `Registry` finds
//   every slice at run time; there is no central list to edit.
// - Each slice's tests are new files under Tests/AcceptanceChecksTests/.
// - An acceptance ID with no check reports `skipped` ("not built").
//
// The machinery that drives the real app (events, windows, Accessibility, the read-only store
// probe, options, result files) lives in tools/acceptance-driver/, which depends on this
// package and implements the harness protocols. This package has no I/O and drives nothing.
let package = Package(
  name: "AcceptanceTests",
  platforms: [.macOS(.v15)],
  products: [
    .library(name: "AcceptanceChecks", targets: ["AcceptanceChecks"]),
  ],
  targets: [
    .target(name: "AcceptanceChecks"),
    .testTarget(name: "AcceptanceChecksTests", dependencies: ["AcceptanceChecks"]),
  ]
)
