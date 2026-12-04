import AcceptanceChecks
import CoreGraphics
import Testing

/// A harness that pastes perfectly unless told otherwise, recording what the checks asked for.
@MainActor
private final class FakeHarness: Slice1Harness {
  var counts = TrialCounts(trialsPerApp: 50, clickTrials: 50, latencyTrials: 10)
  var interrupted = false
  var failWriteNumber: Int?
  var selectedRows: Int? = 1
  var unpinFails = false
  var captureMs: [Double?] = []
  var badgeShift: CGFloat = 0

  private var newestFirst: [String] = []
  private var pinned: Set<String> = []
  private var made = 0
  private(set) var writes: [(path: WritePath, target: TargetApp, trigger: Trigger)] = []
  private(set) var prepared: Set<TargetApp> = []

  func pause(_ seconds: Double) {}
  func prepare(_ target: TargetApp) throws { prepared.insert(target) }
  func close(_ target: TargetApp) throws { prepared.remove(target) }

  private func make(label: String, image: Bool) -> SyntheticItem {
    made += 1
    let item = SyntheticItem(id: "item\(made)", label: label, size: image ? 0 : 100 + made, isImage: image)
    newestFirst.insert(item.id, at: 0)
    return item
  }

  func copyText(_ label: String) throws -> SyntheticItem { make(label: label, image: false) }
  func copyImage() throws -> SyntheticItem { make(label: "image", image: true) }
  func pin(_ item: SyntheticItem) throws { pinned.insert(item.id) }
  func unpin(_ item: SyntheticItem) throws {
    if unpinFails { throw HarnessError("⌘P did not unpin the driver's pin") }
    pinned.remove(item.id)
  }
  func pinCount(_ panel: Panel) throws -> Int { panel == .text ? pinned.count : 0 }
  func quickSlotIDs() throws -> [String] { Array(newestFirst.filter { !pinned.contains($0) }.prefix(9)) }
  func openPanels() throws {}
  func closePanels() throws {}
  func selectedTextRows() -> Int? { selectedRows }

  func badgeLayout() throws -> BadgeLayout {
    let frames = (1...9).map { CGRect(x: 0, y: CGFloat($0) * 40, width: 400, height: 32) }
    return BadgeLayout(
      expected: Dictionary(uniqueKeysWithValues: (1...9).map { ($0, frames[$0 - 1]) }),
      visible: [CGRect(x: 0, y: 0, width: 400, height: 1000)],
      badges: (1...9).map { BadgeLayout.Badge(slot: $0, center: CGPoint(x: 380, y: frames[$0 - 1].midY + badgeShift)) })
  }

  func write(_ item: SyntheticItem, path: WritePath, into target: TargetApp,
             trigger: () throws -> Trigger) throws -> PasteObservation {
    guard prepared.contains(target) else { throw HarnessError("target not prepared") }
    let action = try trigger()
    writes.append((path, target, action))
    let bad = writes.count == failWriteNumber
    return PasteObservation(
      path: path, expectedDelta: item.pasteDelta, actualDelta: path.pastes && !bad ? item.pasteDelta : 0,
      orbitPasteKeyDowns: path.pastes ? 1 : 0, vetoed: false, markerMatches: true, markedItems: 1, typesMatch: true,
      targetStayedFrontmost: true, activationsDuringTrial: 0, panelsClosed: true, ownWriteTouched: true,
      itemCountUnchanged: true, copiesUnchanged: true)
  }

  func nudgePointer() -> Double { 0.05 }
  func timeCapture(_ label: String, from source: CopySource) throws -> Double? {
    captureMs.isEmpty ? 250 : captureMs.removeFirst()
  }
}

@MainActor
private func run(_ id: String, _ harness: FakeHarness) throws -> CheckResult {
  let check = try #require(Slice1.checks.first { $0.id == id })
  return try check.run(on: harness)
}

@Suite("Slice 1 checks")
@MainActor
struct Slice1Tests {
  @Test("Slice 1 builds A001 and A003–A008, needing no special hardware")
  func registers() {
    #expect(Slice1.checks.map(\.id) == ["A001", "A003", "A004", "A005", "A006", "A007", "A008"])
    #expect(Slice1.checks.allSatisfy { $0.requirements.isEmpty })
    #expect(Registry.slices().contains { $0 == Slice1.self })
    let resolved = Registry.resolveLinked()
    #expect(Slice1.checks.allSatisfy { resolved.checks[$0.id] != nil })
  }

  @Test("A001 passes when every copy arrives within 1 s; a miss or a late copy fails it")
  func a001() throws {
    let fast = FakeHarness()
    let pass = try run("A001", fast)
    #expect(pass.status == .pass && pass.details["fromTextEdit"] == .int(5) && pass.details["seen"] == .int(10))
    let missed = FakeHarness()
    missed.captureMs = [250, nil]
    #expect(try run("A001", missed).status == .fail)
    let late = FakeHarness()
    late.captureMs = [250, 1200]
    #expect(try run("A001", late).status == .fail)
  }

  @Test("A003 pastes with three pins and removes them; a pin left behind fails it")
  func a003() throws {
    let harness = FakeHarness()
    let result = try run("A003", harness)
    #expect(result.status == .pass && result.details["textPins"] == .int(3))
    #expect(try harness.pinCount(.text) == 0)
    #expect(harness.writes.map(\.trigger) == [.key(.returnKey, [])])
    let stuck = FakeHarness()
    stuck.unpinFails = true
    let failed = try run("A003", stuck)
    #expect(failed.status == .fail && failed.details["driverPinsRemoved"] == .flag(false))
  }

  @Test("A004 needs 50 Return pastes in each app; fewer is skipped, one bad paste fails")
  func a004() throws {
    let full = FakeHarness()
    let pass = try run("A004", full)
    #expect(pass.status == .pass && pass.details["passed"] == .int(150) && pass.details["SafariPassed"] == .int(50))
    #expect(Set(full.writes.map(\.target)) == Set(TargetApp.allCases))
    let short = FakeHarness()
    short.counts.trialsPerApp = 5
    #expect(try run("A004", short).status == .skipped)
    let bad = FakeHarness()
    bad.failWriteNumber = 70
    let failed = try run("A004", bad)
    #expect(failed.status == .fail && failed.reason.hasPrefix("149/150"))
  }

  @Test("A005 clicks rows and tiles with 0–3 px of movement")
  func a005() throws {
    let harness = FakeHarness()
    #expect(try run("A005", harness).status == .pass)
    var rows = 0
    var tiles = 0
    for write in harness.writes {
      guard case .click(let spot, let movement, let modifiers) = write.trigger else {
        Issue.record("A005 sent a key")
        continue
      }
      #expect(ClickPlan.length(movement) <= 3 && modifiers.isEmpty)
      if case .newestRow = spot { rows += 1 } else { tiles += 1 }
    }
    #expect(rows == 50 && tiles == 50)
  }

  @Test("A006 runs 16 modified writes; more than one selected row fails them")
  func a006() throws {
    let harness = FakeHarness()
    #expect(try run("A006", harness).status == .pass)
    #expect(harness.writes.count == 16)
    #expect(harness.writes.filter { $0.path == .copyOnly }.count == 8)
    let multi = FakeHarness()
    multi.selectedRows = 2
    let failed = try run("A006", multi)
    #expect(failed.status == .fail && failed.reason.contains("2 text rows selected"))
  }

  @Test("A007 checks the badges, then ⌘1–⌘9 paste the nine slots")
  func a007() throws {
    let harness = FakeHarness()
    let pass = try run("A007", harness)
    #expect(pass.status == .pass && pass.details["badgesVerified"] == .int(9))
    #expect(harness.writes.map(\.trigger) == (1...9).map { .key(.digit($0), .command) })
    let shifted = FakeHarness()
    shifted.badgeShift = 40
    #expect(try run("A007", shifted).status == .fail)
  }

  @Test("A008 writes twice on each path")
  func a008() throws {
    let harness = FakeHarness()
    #expect(try run("A008", harness).status == .pass)
    #expect(harness.writes.map(\.path) == [.normal, .normal, .plainText, .plainText, .quickSlot, .quickSlot,
                                           .copyOnly, .copyOnly])
  }

  @Test("An interrupted run fails the check rather than passing it")
  func interrupted() throws {
    let harness = FakeHarness()
    harness.interrupted = true
    #expect(try run("A004", harness).status == .fail)
    #expect(try run("A001", harness).status == .fail)
  }

  @Test("Click movement stays within 3 px and covers 0 and 3 px in every direction")
  func clickPlan() {
    let lengths = ClickPlan.offsets.map(ClickPlan.length)
    #expect(lengths.allSatisfy { $0 <= 3 })
    #expect(lengths.contains(0) && lengths.contains(3))
    #expect(ClickPlan.offsets.contains { $0.dx < 0 } && ClickPlan.offsets.contains { $0.dx > 0 })
    #expect(ClickPlan.offsets.contains { $0.dy < 0 } && ClickPlan.offsets.contains { $0.dy > 0 })
    #expect(ClickPlan.offset(forTrial: ClickPlan.offsets.count) == ClickPlan.offsets[0])
  }

  @Test("Badges: verified on their item, offscreen when unseen, mismatched otherwise")
  func badges() {
    let rowOne = CGRect(x: 748, y: 49, width: 424, height: 32)
    let rowTwo = rowOne.offsetBy(dx: 0, dy: 32)
    let hidden = rowOne.offsetBy(dx: 0, dy: 640)
    let panel = CGRect(x: 740, y: 37, width: 440, height: 360)
    let center = { (rect: CGRect) in CGPoint(x: rect.midX, y: rect.midY) }
    let outcome = BadgeCheck.evaluate(BadgeLayout(
      expected: [1: rowOne, 2: rowTwo, 3: hidden], visible: [panel],
      badges: [.init(slot: 1, center: center(rowOne)), .init(slot: 2, center: center(rowOne)),
               .init(slot: 7, center: center(rowTwo))]))
    #expect(outcome == BadgeCheck.Outcome(verified: 1, offscreen: 1, mismatched: 2))
  }
}
