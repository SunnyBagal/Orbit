import ParityCore
import Testing

@Suite("Parity recorder start")
struct StartTests {
  @Test("Recording requires exactly one standalone flag")
  func recording() {
    for args in [[], ["--once"], ["--log", "--owner-run"], ["--orbit-store", "--owner-run"],
                 ["--maccy-store", "--owner-run"], ["--owner-run", "--owner-run"], ["--owner-run=yes"],
                 ["summarize", "--owner-run"], ["--owner-run", "--bogus"]] {
      #expect(Start.parse(args).action == .refuse)
    }
    #expect(Start.parse(["--once", "--owner-run"]).action == .record)
    #expect(Start.parse(["--owner-run", "--help"]).action == .help)
    #expect(Start.parse(["--help"]).action == .help)
    #expect(Start.parse(["summarize", "-h"]).action == .help)
    #expect(Start.parse(["summarize"]).action == .summarize)
  }

  @Test("An explicit path is distinguishable even when it names the default")
  func override() {
    let path = "~/Projects/orbit-work/parity/parity.jsonl"
    for command in ["--owner-run", "summarize"] {
      #expect(Start.parse([command]).log == nil)
      #expect(Start.parse([command, "--log", path]).log == path)
    }
  }

  @Test("Numeric options are bounded positive whole numbers")
  func limits() {
    for (flag, limit) in [("--interval", 86_400), ("--since", 31_536_000),
                          ("--max-log-bytes", 1_000_000_000), ("--keep-logs", 100)] {
      for value in ["0", "-1", "0.1", "1.5", "inf", "1e500", "99999999999999999999999", String(limit + 1)] {
        #expect(Start.parse(["--owner-run", flag, value]).action == .refuse)
      }
      #expect(Start.parse(["--owner-run", flag, String(limit)]).action == .record)
    }
  }
}
