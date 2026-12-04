import Foundation
import Testing

/// Rules for every check source, later slices included (CLAUDE.md Privacy and Maccy;
/// issue 138: synthetic content only, results record shape only). Checks reach the app only
/// through their harness: no pasteboard, Accessibility, event, AppleScript or SQLite calls.
@Suite("Check source rules")
struct CheckSourceRulesTests {
  static let sources = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()  // AcceptanceChecksTests
    .deletingLastPathComponent()  // Tests
    .deletingLastPathComponent()  // AcceptanceTests
    .appendingPathComponent("Sources/AcceptanceChecks", isDirectory: true)

  static func files() throws -> [(name: String, text: String)] {
    let walker = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
    return try walker.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
      .map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
  }

  @Test("Checks import nothing that reaches the app directly")
  func importsOnly() throws {
    let files = try Self.files()
    #expect(files.count >= 6)
    for (name, text) in files {
      for line in text.split(separator: "\n") where line.hasPrefix("import ") {
        #expect(["import Foundation", "import CoreGraphics", "import ObjectiveC"].contains(String(line)),
                "\(line) in \(name)")
      }
      for banned in ["NSPasteboard", "AXUIElement", "CGEvent", "NSAppleScript", "sqlite3", "Process(", "dlopen"] {
        #expect(!text.contains(banned), "\(banned) in \(name)")
      }
    }
  }

  @Test("Results hold no text measure; checks never print, log or name Maccy or the feature list")
  func shapeOnly() throws {
    let files = try Self.files()
    let results = try #require(files.first { $0.name == "Results.swift" }?.text)
    #expect(results.contains("case int(Int)") && !results.contains("case text"))
    for (name, text) in files {
      #expect(!text.contains("print(") && !text.contains("NSLog") && !text.contains("os_log"), "output in \(name)")
      #expect(!text.lowercased().contains("maccy"), "Maccy named in \(name)")
      #expect(!text.contains("features.json"), "the feature list named in \(name)")
      #expect(!text.contains("FileManager") && !text.contains(".write(to"), "file I/O in \(name)")
    }
  }
}
