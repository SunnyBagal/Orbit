import AppKit
import ClipCore

/// When the preview beside the panels opens: after a rest on one row, never while the pointer only
/// passes over the rows, however slowly. Its own clock and pointer path, so nothing here waits or
/// depends on the real pointer.
@main
@MainActor
enum PreviewRestAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static func require(_ ok: Bool, _ message: @autoclosure () -> String) throws {
    if !ok { throw Failure(description: message()) }
  }

  /// Time and a pointer that move in steps of 10 ms over rows as high as the text list's.
  @MainActor
  final class Bench {
    static let row: CGFloat = 43, step = 0.01
    private(set) var now = 0.0
    private var jobs: [Int: (due: Double, work: @MainActor () -> Void)] = [:]
    private var made = 0
    var pointer = NSPoint(x: 200, y: 0)
    var isOpen = false
    private(set) var shown: [(id: ItemID, at: Double)] = []
    private(set) lazy var dwell = PreviewHoverDwell(
      wait: { [unowned self] delay, work in
        made += 1
        let job = made
        jobs[job] = (now + delay, work)
        return { [weak self] in self?.jobs[job] = nil }
      },
      pointer: { [unowned self] in pointer },
      isOpen: { [unowned self] in isOpen },
      show: { [unowned self] id in shown.append((id, now)); isOpen = true })

    func hover(towardPreview: Bool = false) {
      dwell.hover(ItemID("row \(Int(floor(pointer.y / Self.row)))"), towardPreview: towardPreview)
    }

    /// Moves at this speed (points a second) for this long, reporting the row under the pointer as the list does.
    func move(_ dx: CGFloat = 0, _ dy: CGFloat = 0, for seconds: Double, towardPreview: Bool = false) {
      for _ in 0..<Int((seconds / Self.step).rounded()) {
        now += Self.step
        pointer.x += dx * Self.step
        pointer.y += dy * Self.step
        if dx != 0 || dy != 0 { hover(towardPreview: towardPreview) }
        while let (job, next) = jobs.first(where: { $0.value.due <= now + 1e-9 }) {
          jobs[job] = nil
          next.work()
        }
      }
    }
  }

  static func main() {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try rest()
      try pass()
      try open()
      print("Preview rest: \(wait) s on one row opens it, a slow pass over ten rows does not, and an open one follows as before.")
    } catch {
      print("Preview rest probe failed: \(error)")
      exit(1)
    }
  }

  /// How long the app waits before the first preview.
  static let wait = PreviewHoverDwell.firstRest

  static func rest() throws {
    // At rest from the start, with a hand that trembles by a point, and stopping just after coming onto the row.
    let still = Bench()
    still.hover()
    still.move(for: wait - 0.01)
    try require(still.shown.isEmpty, "The preview opened before \(wait) s")
    still.move(for: 0.02)
    try require(still.shown.count == 1, "A rest of \(wait) s on one row did not open the preview")
    let trembling = Bench()
    trembling.pointer.y = 20
    trembling.hover()
    while trembling.now < wait + 0.01 { trembling.move(50, 50, for: 0.02); trembling.move(-50, -50, for: 0.02) }
    try require(trembling.shown.count == 1 && trembling.shown[0].at < wait + 0.02, "A trembling hand kept the preview away")
    let arriving = Bench()
    arriving.pointer.y = -20
    arriving.hover()
    arriving.move(0, 200, for: 0.2)
    arriving.move(for: wait - 0.09)
    try require(arriving.shown.map(\.id) == [ItemID("row 0")], "Coming to a stop on a row did not open its preview \(wait) s after reaching it")
  }

  static func pass() throws {
    for seconds in [0.1, 0.35, 0.5, 0.7, 1.0] {
      let bench = Bench()
      bench.hover()
      bench.move(0, Bench.row / seconds, for: seconds * 10 - 0.02)
      try require(bench.shown.isEmpty, "A pass over ten rows, \(seconds) s each, opened the preview")
      bench.move(for: wait + 0.02)
      try require(bench.shown.count == 1, "Stopping after a pass of \(seconds) s a row did not open the preview")
    }
    // Across one wide picture, then off it.
    let wide = Bench()
    wide.hover()
    wide.move(100, 0, for: 1.5)
    wide.dwell.hover(nil)
    wide.move(for: 1)
    try require(wide.shown.isEmpty, "Crossing one item without stopping opened the preview")
  }

  static func open() throws {
    let bench = Bench()
    bench.isOpen = true
    bench.hover()
    bench.move(for: 0.07)
    try require(bench.shown.isEmpty, "An open preview followed before 0.08 s")
    bench.move(for: 0.02)
    try require(bench.shown.count == 1, "An open preview did not follow after 0.08 s")
    bench.pointer.y += Bench.row
    bench.hover(towardPreview: true)
    bench.move(for: 0.39)
    try require(bench.shown.count == 1, "A row crossed on the way to the preview replaced it")
    bench.move(for: 0.02)
    try require(bench.shown.count == 2, "Stopping on the way to the preview did not change it")
  }
}
