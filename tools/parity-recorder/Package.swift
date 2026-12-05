// swift-tools-version: 6.0
import PackageDescription

// Shadow-week parity recorder (issue 162, SPEC "Further Notes": parity diff records). For each
// new copy it compares what Orbit stored with what Maccy stored and appends one shape-only
// record per difference to a 0600, rotating log. Both stores are opened read-only. Only the
// owner runs it; tests use synthetic SQLite fixtures they build themselves.
let package = Package(
  name: "parity-recorder",
  platforms: [.macOS(.v15)],
  products: [
    .executable(name: "parity-recorder", targets: ["parity-recorder"]),
  ],
  targets: [
    // Everything but the command line: read-only store readers, pairing, comparison, the
    // deliberate-difference rules, records and the log.
    .target(name: "ParityCore", linkerSettings: [.linkedLibrary("sqlite3")]),
    .executableTarget(name: "parity-recorder", dependencies: ["ParityCore"]),
    .testTarget(name: "ParityCoreTests", dependencies: ["ParityCore"]),
  ]
)
