import DriverCore
import Foundation
import Testing

/// `run.sh` starts only with `--owner-run` and keeps that flag to itself (issue 339). Its
/// behaviour with process doubles is tested in `scripts/test_acceptance_start.py`.
@Suite("Acceptance run script")
struct RunScriptTests {
  @Test("The owner check comes before the workspace, the build and the driver")
  func ownerCheckFirst() throws {
    let script = try String(contentsOf: PrivacyTests.package.appendingPathComponent("run.sh"), encoding: .utf8)
    let check = try #require(script.range(of: "if [[ \"${1:-}\" != --owner-run ]]; then"))
    let dropped = try #require(script.range(of: "\nshift\n", range: check.upperBound..<script.endIndex))
    for action in ["orbit_work.py", "swift build", "\"$BIN\" --out"] {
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

  @Test("The driver itself doesn't know --owner-run")
  func driverRefusesTheFlag() {
    #expect(throws: Options.ParseError.self) { try Options.parse(["--out", "results", "--owner-run"]) }
    #expect(!Options.usage.contains("--owner-run"))
  }
}
