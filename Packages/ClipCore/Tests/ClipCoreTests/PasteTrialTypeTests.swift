import Foundation
import Testing

@Suite("Paste trial type matching")
struct PasteTrialTypeTests {
  @Test("Accepts AppKit aliases and catches missing or leaked representations")
  func testsObservedTypeLists() throws {
    let repository = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let helper = repository.appendingPathComponent("scripts/paste-trial-types.swift")
    let source = try String(contentsOf: helper, encoding: .utf8)
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: temp) }
    let probe = temp.appendingPathComponent("type-probe.swift")
    let checks = """
      import Darwin

      let marker = "com.sunnybagal.orbit.item-id"
      let plainTypes = [
        "public.utf8-plain-text", "NSStringPboardType", "public.utf16-external-plain-text",
        "CorePasteboardFlavorType 0x75743136", marker
      ]
      let rtfAlias = "NeXT Rich Text Format v1.0 pasteboard type"
      let richTypes = plainTypes + ["public.rtf", rtfAlias]
      let cases = [
        ("rich AppKit aliases", matchesPasteTrialTypes(richTypes, plain: false)),
        ("plain AppKit aliases", matchesPasteTrialTypes(plainTypes, plain: true)),
        ("missing RTF", !matchesPasteTrialTypes(plainTypes + [rtfAlias], plain: false)),
        ("missing marker", !matchesPasteTrialTypes(plainTypes.filter { $0 != marker }, plain: true)),
        ("missing canonical plain text", !matchesPasteTrialTypes(richTypes.filter { $0 != "public.utf8-plain-text" }, plain: false)),
        ("leaked canonical RTF", !matchesPasteTrialTypes(plainTypes + ["public.rtf"], plain: true)),
        ("leaked legacy RTF", !matchesPasteTrialTypes(plainTypes + [rtfAlias], plain: true)),
        ("leaked HTML", !matchesPasteTrialTypes(plainTypes + ["public.html"], plain: true)),
      ]
      let failures = cases.filter { !$0.1 }.map { $0.0 }
      for failure in failures { print("FAIL: " + failure) }
      exit(failures.isEmpty ? 0 : 1)
      """
    try (source + "\n" + checks).write(to: probe, atomically: true, encoding: .utf8)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    process.arguments = ["swift", "-module-cache-path", temp.appendingPathComponent("modules").path, probe.path]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let diagnostics = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    #expect(process.terminationStatus == 0, Comment(rawValue: diagnostics))
  }
}
