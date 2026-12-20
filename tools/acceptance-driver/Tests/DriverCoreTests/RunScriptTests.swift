import DriverCore
import Foundation
import Testing

/// `run.sh` starts only with `--owner-run` and passes it to the driver (issue 339). Its
/// behaviour with process doubles is tested in `scripts/test_acceptance_start.py`.
@Suite("Acceptance run script")
struct RunScriptTests {
  @Test("The owner check comes before the workspace, the build and the driver")
  func ownerCheckFirst() throws {
    let script = try String(contentsOf: PrivacyTests.package.appendingPathComponent("run.sh"), encoding: .utf8)
    let check = try #require(script.range(of: "if [[ \"${1:-}\" != --owner-run ]]; then"))
    let dropped = try #require(script.range(of: "\nshift\n", range: check.upperBound..<script.endIndex))
    for action in ["orbit_work.py", "swift build", "\"$BIN\" --owner-run --out"] {
      let first = try #require(script.range(of: action))
      #expect(dropped.upperBound <= first.lowerBound, "\(action) before the owner check")
    }
  }

  @Test("A later option cannot override an earlier value")
  func duplicates() {
    for option in [["--out", "elsewhere"], ["--revision", "two"], ["--only", "A001"], ["--plain-text-default"]] {
      let args = option[0] == "--out" ? ["--out", "r"] + option : ["--out", "r"] + option + option
      #expect(throws: Options.ParseError.self) { try Options.parse(args) }
    }
  }

  @Test("The executable requires the owner flag before either mode")
  func driverRequiresTheFlag() throws {
    let args = try Options.ownerArguments(["--owner-run", "--out", "results"])
    #expect(try Options.parse(args).output == "results")
    #expect(Options.usage.contains("--owner-run"))
    for invalid in [["--out", "results"], ["--terminal-receiver", "scratch"],
                    ["--out", "results", "--owner-run"], ["--owner-run", "--owner-run"]] {
      #expect(throws: Options.ParseError.self) { try Options.ownerArguments(invalid) }
    }
    let source = try #require(try PrivacyTests.sources("orbit-acceptance").first { $0.name == "main.swift" }?.text)
    let gate = try #require(source.range(of: "try Options.ownerArguments("))
    for action in ["receiveTerminalInput(", "NSScreen.screens", "ResultWriter.write("] {
      let start = try #require(source.range(of: action))
      #expect(gate.upperBound <= start.lowerBound)
    }
  }
}
