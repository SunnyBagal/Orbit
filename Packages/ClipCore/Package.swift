// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "ClipCore",
  platforms: [.macOS(.v15)],
  products: [
    .library(name: "ClipCore", targets: ["ClipCore"]),
    .library(name: "ClipCoreTestSupport", targets: ["ClipCoreTestSupport"]),
    .executable(name: "clipcore-ingest", targets: ["clipcore-ingest"]),
  ],
  targets: [
    // Capture policy, storage, blob store, thumbnailer, retention, search. No AppKit UI.
    .target(name: "ClipCore"),
    // Recording pasteboard snapshots, synthetic data, fixture loader. Used by tests,
    // the fixture CLI and the bench workload. Never contains real clipboard content.
    .target(name: "ClipCoreTestSupport", dependencies: ["ClipCore"]),
    .executableTarget(name: "clipcore-ingest", dependencies: ["ClipCore", "ClipCoreTestSupport"]),
    // Behaviour tests through ClipCore's public API (seam 1). Red until features land.
    .testTarget(name: "ClipCoreTests", dependencies: ["ClipCore", "ClipCoreTestSupport"]),
    // Self-tests of the verifier itself. Must be green now.
    .testTarget(name: "HarnessTests", dependencies: ["ClipCore", "ClipCoreTestSupport"]),
  ]
)
