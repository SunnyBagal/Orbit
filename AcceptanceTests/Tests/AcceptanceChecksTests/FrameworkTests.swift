import AcceptanceChecks
import Foundation
import Testing

@MainActor
private final class NoHarness {}

private func check(_ id: String, _ requirements: Set<Requirement> = []) -> Check {
  Check(id, requirements: requirements, harness: NoHarness.self) { _ in CheckResult(id: id, status: .pass, reason: "") }
}

@Suite("Catalog, registry and planning")
struct FrameworkTests {
  @Test("The catalog lists A001–A028 once each, in order")
  func listsEveryID() {
    #expect(Catalog.all.map(\.id) == (1...28).map { String(format: "A%03d", $0) })
    #expect(Catalog.contains("A028") && !Catalog.contains("A029"))
  }

  @Test("Every linked check has a catalog ID and no ID is claimed twice")
  func linkedChecksResolve() {
    let resolved = Registry.resolveLinked()
    #expect(resolved.conflicts.isEmpty && resolved.unknown.isEmpty)
    #expect(!resolved.checks.isEmpty)
    #expect(Registry.slices().allSatisfy { !$0.checks.isEmpty })
  }

  @Test("A twice-claimed ID runs neither check; an ID outside the catalog never runs")
  func resolveConflicts() {
    let resolved = Registry.resolve([check("A002"), check("A002"), check("A002"), check("A099"), check("A009")])
    #expect(resolved.conflicts == ["A002"] && resolved.unknown == ["A099"])
    #expect(Set(resolved.checks.keys) == ["A009"])
  }

  @Test("Unbuilt, unselected and hardware-limited IDs are skipped, never run")
  func skipReasons() {
    let profile = HardwareProfile(screens: 1, hasNotchScreen: false, hasScreenWithoutNotch: true,
                                  fullScreenAppAvailable: false)
    #expect(Planner.skipReason(for: "A004", check: check("A004"), profile: profile, selected: nil) == nil)
    #expect(Planner.skipReason(for: "A004", check: check("A004"), profile: profile, selected: ["A001"])?
      .contains("not selected") == true)
    #expect(Planner.skipReason(for: "A002", check: nil, profile: profile, selected: nil)?
      .contains("not built") == true)
    let notchOnly = check("A009", [.notch, .secondScreen])
    #expect(Planner.skipReason(for: "A009", check: notchOnly, profile: profile, selected: nil)
      == "this Mac lacks: notch, secondScreen")
    let notch = HardwareProfile(screens: 2, hasNotchScreen: true, hasScreenWithoutNotch: true,
                                fullScreenAppAvailable: true)
    #expect(Planner.skipReason(for: "A009", check: notchOnly, profile: notch, selected: nil) == nil)
  }

  @Test("A driver without the check's harness fails the check; a result under another ID fails")
  @MainActor
  func harnessMismatch() throws {
    let wrong = try check("A004").run(on: NSObject())
    #expect(wrong.status == .fail && wrong.reason.contains("does not provide"))
    let misfiled = Check("A004", harness: NoHarness.self) { _ in CheckResult(id: "A005", status: .pass, reason: "") }
    #expect(try misfiled.run(on: NoHarness()).status == .fail)
    #expect(try check("A004").run(on: NoHarness()).status == .pass)
  }

  @Test("Results encode shape only: details are numbers and booleans")
  func encodesShapeOnly() throws {
    let result = CheckResult(id: "A004", status: .pass, reason: "150/150",
                             details: ["passed": .int(150), "p95Ms": .number(12.3456), "fromTextEdit": .flag(true)],
                             durationMs: 42)
    let data = try JSONEncoder().encode(result)
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(Set(object.keys) == ["id", "status", "reason", "details", "durationMs"])
    let details = try #require(object["details"] as? [String: Any])
    #expect(details.values.allSatisfy { $0 is NSNumber })
    #expect(details["p95Ms"] as? Double == 12.346)
    #expect(try JSONDecoder().decode(CheckResult.self, from: data).details["passed"] == .int(150))
  }

  @Test("The trial loop records errors as failures and stops after three in a row")
  func trialLoop() {
    var tally = Tally()
    var ran = 0
    tally.run(10, stop: { false }) { _ in
      ran += 1
      throw HarnessError("panels did not open")
    }
    #expect(ran == 3 && tally.attempted == 3 && tally.passed == 0)
    #expect(tally.firstFailures == ["trial could not run: panels did not open"])
    var stopped = Tally()
    stopped.run(10, stop: { true }) { _ in throw HarnessError("unreachable") }
    #expect(stopped.attempted == 0)
    #expect(stopped.result(id: "A004", planned: 10, required: 10, label: "x").status == .fail)
  }
}
