import AcceptanceChecks
import CoreFoundation
@testable import DriverCore
import Testing

/// Whose settings are read and written. macOS's three calls are replaced here, so no app's settings are touched.
@MainActor
@Suite("Only the test copy's settings")
struct CopyPreferencesTests {
  @Test("m10, m11: every read and every write names the test copy, whatever the key")
  func oneApp() {
    var calls: [[String]] = []
    let saved = CopyPreferences(copy: { calls.append(["copy", $1 as String, $0 as String]); return "x" as CFString },
                                set: { calls.append(["set", $2 as String, $0 as String, $1.map { "\($0)" } ?? "removed"]) },
                                synchronize: { calls.append(["synchronize", $0 as String]); return true })
    #expect(saved.value("OrbitSettings") as? String == "x")
    saved.save([("a", 1 as CFNumber), ("com.sunnybagal.orbit", nil)])
    let app = "com.sunnybagal.orbit.testcopy"
    #expect(calls == [["synchronize", app], ["copy", app, "OrbitSettings"],
                      ["set", app, "a", "1"], ["set", app, "com.sunnybagal.orbit", "removed"], ["synchronize", app]])
  }

  @Test("Settings are put back only while the copy is quit")
  func putBack() throws {
    let bench = try Bench()
    bench.running = [TestCopy.bundleID]
    #expect(throws: HarnessError.self) { try bench.outbox.putBack([("a", nil)]) }
    #expect(bench.putBack == [])
    bench.running = []
    try bench.outbox.putBack([("a", nil)])
    #expect(bench.putBack == [[TestCopy.bundleID, "a", "removed"]])
  }
}
