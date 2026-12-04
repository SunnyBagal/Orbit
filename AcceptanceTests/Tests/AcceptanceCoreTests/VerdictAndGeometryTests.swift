import AcceptanceCore
import CoreGraphics
import Testing

private func observation(_ path: WritePath = .normal, delta: Int? = 120, keyDowns: Int = 1) -> PasteObservation {
  PasteObservation(path: path, expectedDelta: 120, actualDelta: delta, orbitPasteKeyDowns: keyDowns, vetoed: false,
                   markerMatches: true, markedItems: 1, typesMatch: true, targetStayedFrontmost: true,
                   activationsDuringTrial: 0, panelsClosed: true, ownWriteTouched: true, itemCountUnchanged: true,
                   copiesUnchanged: true)
}

@Suite("Trial verdicts")
struct VerdictTests {
  @Test("A clean paste passes; a clean copy-only passes with nothing pasted")
  func cleanTrials() {
    #expect(observation().passed)
    #expect(observation(.copyOnly, delta: 0, keyDowns: 0).passed)
    #expect(observation(.quickSlot).passed && observation(.plainText).passed)
  }

  @Test("Every expectation can fail the trial on its own")
  func eachFailure() {
    var cases: [PasteObservation] = []
    func variant(_ change: (inout PasteObservation) -> Void) {
      var copy = observation()
      change(&copy)
      cases.append(copy)
    }
    variant { $0.vetoed = true }
    variant { $0.orbitPasteKeyDowns = 2 }
    variant { $0.orbitPasteKeyDowns = 0 }
    variant { $0.actualDelta = 240 }
    variant { $0.actualDelta = nil }
    variant { $0.markerMatches = false }
    variant { $0.markedItems = 0 }
    variant { $0.typesMatch = false }
    variant { $0.targetStayedFrontmost = false }
    variant { $0.activationsDuringTrial = 1 }
    variant { $0.panelsClosed = false }
    variant { $0.ownWriteTouched = false }
    variant { $0.itemCountUnchanged = false }
    variant { $0.copiesUnchanged = false }
    for trial in cases { #expect(trial.failures.count == 1, "\(trial.failures)") }
    #expect(!observation(.copyOnly, delta: 120, keyDowns: 0).passed)
    #expect(!observation(.copyOnly, delta: 0, keyDowns: 1).passed)
  }

  @Test("A full run passes, a failed or stopped one fails, a shortened one is skipped")
  func tallies() {
    var tally = Tally()
    for _ in 0..<50 { tally.record(observation()) }
    #expect(tally.result(id: "A004", planned: 50, required: 50, label: "x").status == .pass)

    var shortened = Tally()
    for _ in 0..<5 { shortened.record(observation()) }
    let skipped = shortened.result(id: "A004", planned: 5, required: 50, label: "x")
    #expect(skipped.status == .skipped && skipped.reason.contains("shortened"))

    var failed = shortened
    failed.record(observation(delta: 0))
    let failure = failed.result(id: "A004", planned: 6, required: 50, label: "pastes")
    #expect(failure.status == .fail)
    #expect(failure.reason == "5/6 pastes: target gained 0 characters, expected 120")

    let stopped = shortened.result(id: "A004", planned: 50, required: 50, label: "x")
    #expect(stopped.status == .fail && stopped.reason.contains("stopped early"))
    #expect(stopped.details["attempted"] == .int(5) && stopped.details["planned"] == .int(50))
  }

  @Test("Merging keeps counts and the first distinct failures")
  func merging() {
    var a = Tally()
    a.record(["one"])
    a.record([])
    var b = Tally()
    b.record(["one", "two"])
    a.merge(b)
    #expect(a.attempted == 3 && a.passed == 1 && a.firstFailures == ["one", "two"])
  }

  @Test("A001 passes only when every copy is visible within the limit")
  func latency() {
    #expect(Latency.percentile([5, 1, 3, 2, 4], 50) == 3)
    #expect(Latency.percentile([5, 1, 3, 2, 4], 95) == 5)
    #expect(Latency.percentile([], 50) == nil)
    let pass = Latency.result(id: "A001", samples: [400, 620, 980], misses: 0, planned: 3, limitMs: 1000)
    #expect(pass.status == .pass && pass.details["maxMs"] == .number(980))
    #expect(Latency.result(id: "A001", samples: [400, 1001], misses: 0, planned: 2, limitMs: 1000).status == .fail)
    #expect(Latency.result(id: "A001", samples: [400], misses: 1, planned: 2, limitMs: 1000).status == .fail)
    #expect(Latency.result(id: "A001", samples: [400], misses: 0, planned: 2, limitMs: 1000).status == .fail)
  }
}

@Suite("Pasteboard shape")
struct PasteboardShapeTests {
  let marker = PasteboardShape.marker

  @Test("Rich, plain and image writes are told apart by type names alone")
  func shapes() {
    let rich = ["public.utf8-plain-text", "public.rtf", marker]
    #expect(PasteboardShape.matches(rich, .rich))
    #expect(!PasteboardShape.matches(rich, .plain))
    #expect(PasteboardShape.matches(["NSStringPboardType", marker], .plain))
    #expect(!PasteboardShape.matches(["public.utf8-plain-text", "public.html", marker], .plain))
    #expect(!PasteboardShape.matches(["public.utf8-plain-text", "public.rtf"], .rich))
    #expect(PasteboardShape.matches(["public.png", "public.tiff", marker], .image))
    #expect(!PasteboardShape.matches(["public.utf8-plain-text", marker], .image))
  }

  @Test("⇧ reverses the plain-text default; ⌘ copies what is stored; images stay images")
  func expectations() {
    #expect(PasteboardShape.expected(for: .normal, plainTextDefault: false, image: false) == .rich)
    #expect(PasteboardShape.expected(for: .plainText, plainTextDefault: false, image: false) == .plain)
    #expect(PasteboardShape.expected(for: .normal, plainTextDefault: true, image: false) == .plain)
    #expect(PasteboardShape.expected(for: .plainText, plainTextDefault: true, image: false) == .rich)
    #expect(PasteboardShape.expected(for: .quickSlot, plainTextDefault: true, image: false) == .plain)
    #expect(PasteboardShape.expected(for: .copyOnly, plainTextDefault: true, image: false) == .rich)
    #expect(PasteboardShape.expected(for: .plainText, plainTextDefault: false, image: true) == .image)
    #expect(WritePath.allCases.filter(\.pastes) == [.normal, .plainText, .quickSlot])
  }
}

@Suite("Panel geometry")
struct GeometryTests {
  let images = CGRect(x: 100, y: 37, width: 440, height: 360)
  let text = CGRect(x: 740, y: 37, width: 440, height: 360)

  @Test("Finds the two panels among Orbit's status-level windows")
  func findsPanels() {
    let windows = [
      WindowInfo(number: 1, layer: 25, bounds: text), WindowInfo(number: 2, layer: 25, bounds: images),
      WindowInfo(number: 3, layer: 25, bounds: CGRect(x: 540, y: 0, width: 200, height: 37)),  // notch tracker
      WindowInfo(number: 4, layer: 25, bounds: CGRect(x: 548, y: 0, width: 184, height: 30)),  // search pill
      WindowInfo(number: 5, layer: 0, bounds: CGRect(x: 0, y: 0, width: 800, height: 600)),
    ]
    #expect(PanelFrames.find(in: windows, statusLayer: 25) == PanelFrames(images: images, text: text))
    #expect(PanelFrames.find(in: Array(windows.dropFirst()), statusLayer: 25) == nil)
  }

  @Test("Text rows: 32 pt high under a 12 pt inset, history after the pins section")
  func textRows() {
    #expect(TextRows.firstHistoryRow(pinCount: 0) == 0)
    #expect(TextRows.firstHistoryRow(pinCount: 3) == 5)
    #expect(TextRows.frame(row: 0, panel: text) == CGRect(x: 748, y: 49, width: 424, height: 32))
    #expect(TextRows.frame(row: 5, panel: text).minY == 209)
    #expect(TextRows.row(atY: 209 + 16, panel: text) == 5)
    #expect(TextRows.row(atY: 40, panel: text) == nil)
  }

  @Test("Image tiles mirror the grid: 3 columns, 133 pt tiles at 440 pt, headings with pins")
  func imageTiles() {
    #expect(ImageTiles.localFrame(index: 0, width: 440, headings: []) == CGRect(x: 12, y: 12, width: 133, height: 133))
    #expect(ImageTiles.localFrame(index: 4, width: 440, headings: []) == CGRect(x: 153, y: 153, width: 133, height: 133))
    // Two pins: heading 0, pins 1–2, heading 3, history from 4.
    let headings = ImageTiles.headings(pinCount: 2)
    #expect(headings == [0, 3] && ImageTiles.firstHistoryTile(pinCount: 2) == 4)
    #expect(ImageTiles.localFrame(index: 0, width: 440, headings: headings).height == 22)
    #expect(ImageTiles.localFrame(index: 1, width: 440, headings: headings).minY == 42)
    #expect(ImageTiles.localFrame(index: 3, width: 440, headings: headings).minY == 183)
    #expect(ImageTiles.localFrame(index: 4, width: 440, headings: headings) == CGRect(x: 12, y: 213, width: 133, height: 133))
    let tile = ImageTiles.frame(index: 4, panel: images, pinCount: 2)
    #expect(ImageTiles.index(at: tile.center, panel: images, pinCount: 2) == 4)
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
    let rowOne = TextRows.frame(row: 0, panel: text)
    let rowTwo = TextRows.frame(row: 1, panel: text)
    let hidden = TextRows.frame(row: 20, panel: text)
    let visible = [text, images]
    let outcome = BadgeCheck.evaluate(
      expected: [1: rowOne, 2: rowTwo, 3: hidden], visible: visible,
      badges: [(1, rowOne.center), (2, rowOne.center), (7, rowTwo.center)])
    #expect(outcome == BadgeCheck.Outcome(verified: 1, offscreen: 1, mismatched: 2))
    #expect(BadgeLabel.slot("⌘3") == 3)
    #expect(BadgeLabel.slot("⌘0") == nil && BadgeLabel.slot("3") == nil && BadgeLabel.slot("⌘10") == nil)
    #expect(BadgeLabel.slot(nil) == nil && BadgeLabel.slot("Pins") == nil)
  }
}
