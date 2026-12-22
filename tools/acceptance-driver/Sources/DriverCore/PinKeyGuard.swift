import AcceptanceChecks

/// The only way the driver presses ⌘P for its own pin and unpin helpers. ⌘P acts on whatever
/// row is selected, so it is sent only after the text list's AX-selected row maps, through the
/// store's IDs, to one of the driver's own items. When that can't be confirmed nothing more is
/// pressed: the check fails with `refusal` and the leftover pins are listed in the summary.
public enum PinKeyGuard {
  public static let refusal = "cleanup could not confirm selection"

  /// The most pins Orbit shows in a panel's Pins section. Mirrors `SearchIndex.pinLimit`
  /// (Packages/ClipCore/Sources/ClipCore/SearchIndex.swift:21): `ClipStore.pins` loads
  /// `LIMIT pinLimit`, and pins past it stay in the history list, so the driver's row model
  /// (every pin in the Pins section) no longer matches the panel.
  public static let pinLimit = 500

  /// Why no row action may run, or nil: either panel has more pins than Orbit shows.
  public static func overPinLimit(textPins: Int, imagePins: Int) -> String? {
    guard textPins > pinLimit || imagePins > pinLimit else { return nil }
    return "a panel has more than \(pinLimit) pins, more than Orbit shows in its Pins section, so the driver "
      + "can't tell which row is its item; no pin, unpin, menu, delete or row click was sent"
  }

  /// Keys that change an item: ⌘P (pin or unpin), Delete (⌘⌫ deletes) and ⌥⌘↑/↓ (reorder).
  public static func changesItems(_ key: PanelKey, _ modifiers: KeyModifiers) -> Bool {
    switch key {
    case .p: modifiers.contains(.command)
    case .delete: true
    case .up, .down: modifiers.contains(.option) && modifiers.contains(.command)
    default: false
    }
  }

  /// The text list as the store orders it: pins in display order, then unpinned items newest
  /// first. With pins, row 0 is the "Pins" heading and a "History" heading follows the pins.
  public struct TextRows: Equatable, Sendable {
    public var pins: [String]
    public var unpinned: [String]

    public init(pins: [String], unpinned: [String]) {
      self.pins = pins
      self.unpinned = unpinned
    }

    /// The item ID at display row `row`, or nil for a heading, an unknown row or no selection.
    public func itemID(atRow row: Int?) -> String? {
      guard let row, row >= 0 else { return nil }
      if pins.isEmpty { return row < unpinned.count ? unpinned[row] : nil }
      if row == 0 { return nil }
      if row <= pins.count { return pins[row - 1] }
      let history = row - pins.count - 2
      return history >= 0 && history < unpinned.count ? unpinned[history] : nil
    }

    /// The display row of `id`, or nil when the store doesn't list it.
    public func row(of id: String) -> Int? {
      if let pin = pins.firstIndex(of: id) { return pin + 1 }
      guard let history = unpinned.firstIndex(of: id) else { return nil }
      return pins.isEmpty ? history : history + pins.count + 2
    }
  }

  public enum Step: Equatable, Sendable {
    case pressPinKey
    case up
    case down
    case refuse
  }

  /// The next move toward `item`. `.pressPinKey` only when the selected row's store ID is
  /// `item` and `item` is one of the driver's own.
  public static func step(selectedRow: Int?, item: String, rows: TextRows, driverItems: Set<String>) -> Step {
    guard driverItems.contains(item), let target = rows.row(of: item), let selectedRow else { return .refuse }
    if selectedRow == target { return rows.itemID(atRow: selectedRow) == item ? .pressPinKey : .refuse }
    return selectedRow > target ? .up : .down
  }

  public enum Outcome: Equatable, Sendable {
    case pressed
    case refused
    case overPinLimit(String)
  }

  /// Makes the text list active, moves its selection to `item` with ↑/↓, and sends ⌘P only
  /// once the selection is confirmed. Sends no key at all when either panel has more than
  /// `pinLimit` pins. Returns `.refused`, with ⌘P not sent, when it can't confirm the
  /// selection within `maxMoves` arrow keys. The store and selection are read again before
  /// every step, so a list that changes under the driver stops it. `guarded` sends ⌘P (`ClipGuard`).
  public static func press(
    item: String, driverItems: Set<String>, maxMoves: Int,
    pinCounts: () throws -> (text: Int, images: Int),
    activateTextList: () throws -> Void,
    rows: () throws -> TextRows,
    selectedRow: () -> Int?,
    move: (_ up: Bool) throws -> Void,
    guarded: (_ send: () throws -> Void) throws -> Void = { try $0() },
    pressPinKey: () throws -> Void
  ) throws -> Outcome {
    let counts = try pinCounts()
    if let reason = overPinLimit(textPins: counts.text, imagePins: counts.images) { return .overPinLimit(reason) }
    try activateTextList()
    var movedFrom: Int?
    for _ in 0...max(maxMoves, 0) {
      let row = selectedRow()
      // Orbit hasn't handled the last arrow yet. Another one now would overshoot under the ⌘P.
      if row != nil, row == movedFrom { continue }
      movedFrom = row
      switch step(selectedRow: row, item: item, rows: try rows(), driverItems: driverItems) {
      case .pressPinKey:
        try withoutActuallyEscaping(pressPinKey) { try guarded($0) }
        return .pressed
      case .up: try move(true)
      case .down: try move(false)
      case .refuse: return .refused
      }
    }
    return .refused
  }

  /// The recorded result. A check that hit the pin limit is `skipped` with that reason (no
  /// row action ran); otherwise one that ran while the guard refused ⌘P fails with `refusal`,
  /// whatever it reported.
  public static func apply(refused: Bool, overPinLimit: String? = nil, to result: CheckResult) -> CheckResult {
    if let overPinLimit {
      return CheckResult(id: result.id, status: .skipped, reason: overPinLimit, details: result.details,
                         durationMs: result.durationMs)
    }
    guard refused else { return result }
    let reason = result.status == .fail && !result.reason.isEmpty ? result.reason + "; " + refusal : refusal
    return CheckResult(id: result.id, status: .fail, reason: reason, details: result.details,
                       durationMs: result.durationMs)
  }

  /// Summary lines for synthetic pins still in Orbit: the label and the search key that finds
  /// each one (both synthetic), sorted so the summary is stable.
  public static func leftoverLines(_ leftovers: [(label: String, searchKey: String)]) -> [String] {
    guard !leftovers.isEmpty else { return [] }
    let header = "Synthetic pins left in Orbit (\(leftovers.count)); unpin them by hand, searching Orbit for each key:"
    return [header] + leftovers.sorted { $0.searchKey < $1.searchKey }.map { "  \($0.label): \($0.searchKey)" }
  }
}
