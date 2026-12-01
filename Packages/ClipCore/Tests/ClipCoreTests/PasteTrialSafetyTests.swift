import Foundation
import Testing

@Suite("Paste trial safety")
struct PasteTrialSafetyTests {
  @Test("The runner never closes windows by position or saves Terminal input")
  func usesOwnedTargets() throws {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()  // ClipCoreTests
      .deletingLastPathComponent()  // Tests
      .deletingLastPathComponent()  // ClipCore
      .deletingLastPathComponent()  // Packages
      .deletingLastPathComponent()  // repository
    let scripts = root.appendingPathComponent("scripts")
    let trialFiles = try FileManager.default.contentsOfDirectory(at: scripts, includingPropertiesForKeys: nil)
      .filter { $0.lastPathComponent.hasPrefix("paste-trial") }

    #expect(!trialFiles.isEmpty)
    for file in trialFiles {
      let source = try String(contentsOf: file, encoding: .utf8)
      #expect(!source.contains("close document 1"), "TextEdit cleanup must hold a scratch document reference")
      #expect(!source.contains("close current tab of front window"), "Safari cleanup must hold a scratch window reference")
      #expect(!source.contains("cat >>"), "Terminal input must not be written to disk")
    }
  }
}
