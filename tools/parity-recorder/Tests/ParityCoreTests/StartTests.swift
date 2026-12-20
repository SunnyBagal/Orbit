import Foundation
import Testing

/// Starting the recorder and its default log (issue 339), checked in the command line's source:
/// no test runs it, because it opens the real stores.
@Suite("Parity recorder start")
struct StartTests {
  static func main() throws -> String {
    PrivacyTests.code(try #require(try PrivacyTests.sources("Sources/parity-recorder").first { $0.name == "main.swift" }?.text))
  }

  @Test("Recording stops without --owner-run before it opens a store or the log; summarize doesn't ask for it")
  func ownerCheckFirst() throws {
    let main = try Self.main()
    let run = try #require(main.range(of: "func run() {"))
    let body = main[run.lowerBound...]
    let gate = try #require(body.range(of: "guard options.ownerRun else {"))
    for action in ["umask(", "noteOldLog(", "OrbitStore(", "MaccyStore(", "ParityLog(", "Recorder("] {
      let first = try #require(body.range(of: action))
      #expect(gate.lowerBound < first.lowerBound, "\(action) before the owner check")
    }
    let summarize = try #require(main.range(of: "func summarize("))
    #expect(!main[summarize.lowerBound..<run.lowerBound].contains("ownerRun"))
  }

  @Test("The old default log is only checked for existence, and its note goes to stderr in fixed words")
  func oldLog() throws {
    let main = try Self.main()
    #expect(main.contains("appendingPathComponent(\"Projects/orbit-work/parity/parity.jsonl\")"))
    #expect(main.components(separatedBy: "oldLogPath").count == 3, "its definition and one existence check")
    #expect(main.contains("guard logPath == defaultLogPath, FileManager.default.fileExists(atPath: oldLogPath.path) else { return }"))
    let notes = main.split(separator: "\n").filter { $0.contains("note(\"") }
    #expect(notes.count == 2 && notes.allSatisfy { !$0.contains("\\(") })
    #expect(notes.contains { $0.contains("--log ~/Library/Logs/OrbitParity/parity.jsonl") })
    let note = try #require(main.split(separator: "\n").first { $0.contains("func note(") })
    #expect(note.contains("FileHandle.standardError.write("))
  }
}
