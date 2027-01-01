import AppKit

/// The one way Orbit writes the clipboard.
///
/// What is on it can be a copy that the poll hasn't seen yet, or one that is still being saved, and a
/// write would lose it for good. So `write` takes a `Pass`, and only a look at the clipboard gives one.
/// Copies that aren't to be saved (secret, paused, an ignored app or Ignore Next Copy) hold nothing up.
@MainActor
enum ClipboardDoor {
  /// Everything on `board` up to `changeCount` is saved, or isn't to be.
  struct Pass {
    let board: NSPasteboard
    let changeCount: Int
    fileprivate init(_ board: NSPasteboard, _ changeCount: Int) {
      self.board = board
      self.changeCount = changeCount
    }
  }

  /// How long a write waits for a copy that is being saved. As long as Return does.
  static let waitLimit: TimeInterval = 2.0

  private struct Watch { weak var capture: CaptureService? }
  /// The running capture of each pasteboard.
  private static var watches: [NSPasteboard.Name: Watch] = [:]

  static func watch(_ board: NSPasteboard, with capture: CaptureService) { watches[board.name] = Watch(capture: capture) }
  static func unwatch(_ board: NSPasteboard, _ capture: CaptureService) {
    if watches[board.name]?.capture === capture { watches[board.name] = nil }
  }

  /// Looks at the clipboard now. `nil` while a copy on it is being saved.
  /// With nothing new there, this is one `changeCount` check, and once per copy a look at its types.
  static func pass(_ board: NSPasteboard) -> Pass? {
    guard let capture = watches[board.name]?.capture else { return Pass(board, board.changeCount) }
    return capture.look().map { Pass(board, $0) }
  }

  /// Whether a copy is still being judged, on any pasteboard, after a look at what was added since. It can
  /// take back a clip that was saved a moment ago: a mark as secret can come late.
  static func isJudging() -> Bool {
    let running = watches.values.compactMap(\.capture)
    running.forEach { $0.glance() }
    return running.contains(where: \.isJudging)
  }

  /// Looks, and waits if a copy is being saved. Answers before it returns when nothing is.
  /// `nil`: the copy couldn't be saved, or not in time, so it has to stay on the clipboard.
  /// `asksAgain`: some time has passed since the first look for the same write, so what the copy lacked can be there.
  static func look(_ board: NSPasteboard, asksAgain: Bool = false, then: @escaping @MainActor (Pass?) -> Void) {
    if asksAgain { watches[board.name]?.capture?.askAgain() }
    if let pass = pass(board) { return then(pass) }
    guard let capture = watches[board.name]?.capture else { return then(nil) }
    let failures = capture.failures, end = ContinuousClock.now + .seconds(waitLimit)
    Task {
      while ContinuousClock.now < end {
        try? await Task.sleep(for: .milliseconds(4))
        // Stopped, or the copy couldn't be saved: Orbit has said so, and the next try goes through.
        guard watches[board.name]?.capture === capture, capture.failures == failures else { break }
        if let pass = pass(board) { return then(pass) }
      }
      then(nil)
    }
  }

  /// Waits until nothing is being saved, on any pasteboard, or the limit has passed.
  static func settle() async {
    for board in watches.keys.map({ NSPasteboard(name: $0) }) {
      await withCheckedContinuation { done in look(board) { _ in done.resume() } }
    }
  }

  /// Waits until every copy so far has been judged, on any pasteboard. `settle` lets a write go ahead of a
  /// copy that isn't to be saved, but that one can still take back a clip saved a moment ago: a mark as
  /// secret can come late. False if the limit has passed.
  static func judged() async -> Bool {
    let end = ContinuousClock.now + .seconds(waitLimit)
    for board in watches.keys.map({ NSPasteboard(name: $0) }) {
      _ = pass(board) // a look at what was added since
      while watches[board.name]?.capture?.isJudging == true {
        guard ContinuousClock.now < end else { return false }
        try? await Task.sleep(for: .milliseconds(4))
      }
    }
    return true
  }

  /// Empties the clipboard and lets `fill` write. Answers the change count of that write, or `nil` if it
  /// failed or something else was copied after the look or during the write: that stays, and isn't
  /// marked as Orbit's. `isNew`: the clip isn't in the history, so capture takes it like any other copy,
  /// but it doesn't use up Ignore Next Copy.
  static func write(_ pass: Pass, isNew: Bool = false, _ fill: (NSPasteboard) -> Bool) -> Int? {
    let board = pass.board
    guard board.changeCount == pass.changeCount else { return nil }
    let own = board.clearContents()
    guard fill(board), board.changeCount == own else { return nil }
    let capture = watches[board.name]?.capture
    capture?.noteWrite(own)
    if isNew { capture?.wroteNew(own) } else { capture?.wrote(own) }
    return own
  }

  /// A clipboard that only Orbit knows, with a text on it that says nothing. Whoever asks for it releases it.
  static func ownBoard() -> NSPasteboard {
    let board = NSPasteboard.withUniqueName()
    board.clearContents()
    board.setString("-", forType: .string)
    return board
  }
}
