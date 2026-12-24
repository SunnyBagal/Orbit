import AcceptanceChecks

/// What the gate reads about Orbit. The driver's `Session` answers from Accessibility, the
/// read-only store and the pasteboard's change count; tests answer from a made-up Orbit.
@MainActor
public protocol ClipDesk: AnyObject {
  /// Store IDs of the items this run made.
  var created: Set<String> { get }
  /// Ctrl-C.
  var stopRequested: Bool { get }
  /// What is selected on screen, and how many rows the text list has (headings included).
  func shown() -> ClipGuard.Shown
  func storeView() throws -> ClipGuard.StoreView
  /// Adds items this run copied but hadn't listed yet to `created`; false when any captured item isn't the run's.
  func adoptOwnCaptures() throws -> Bool
  /// The pasteboard holds this run's own write, or Orbit's write of one of its items.
  func pasteboardIsOurs() -> Bool
  /// Lets Orbit's lists settle before another look.
  func settle()
}

/// The second layer: `TestCopy` already keeps every event off a real clip. The one gate for every event
/// that opens the panels or acts on a clip. It looks at the screen, reads the store, looks at the
/// screen again and then at the pasteboard's change count, and sends in the same breath: only when nothing but this run's items was captured since the run began, and
/// every clip the event would act on is one of them. IDs and order only, never content.
public enum ClipGuard {
  public static let outsideCopy = "another copy happened, run again"

  public enum Refusal: Error, Equatable, Sendable {
    case interrupted, outsideCopy, notOurs

    public var reason: String {
      switch self {
      case .interrupted: "run interrupted; nothing was sent"
      case .outsideCopy: ClipGuard.outsideCopy
      case .notOurs: "nothing was sent: could not confirm that it would act on this run's own clip"
      }
    }
  }

  /// Where a click lands: the text list's display row or the place among the tiles, and the item's ⌘n.
  public struct Place: Equatable, Sendable {
    public let id: String
    public let index: Int
    public let slot: Int?
    public let isTile: Bool

    public init(id: String, index: Int, slot: Int?, isTile: Bool) {
      self.id = id
      self.index = index
      self.slot = slot
      self.isTile = isTile
    }
  }

  /// An event by what it acts on. An ID says which of the run's items it must be; nil, any of them.
  public enum Event: Equatable, Sendable {
    /// Opens the panels, moves the selection or types a query.
    case noClip
    /// ⌘P, ⌘⌫, Space and ⌘Y.
    case selected(String?)
    /// Return with any modifiers. With no query and no row chosen Orbit takes the newest item in
    /// its store, not the row it shows, so both must be the run's.
    case returnKey(String?)
    /// ⌥⌘↑ or ⌥⌘↓: the selected pin, and the pin it trades places with.
    case movePin(up: Bool)
    case quickSlot(Int, String)
    case click(Place)
    /// An entry of the menu that a click on `Place` opened. Orbit fixed the menu's item at that click.
    case menuEntry(Place)
  }

  /// The event a panel key is; nil for Esc, which only clears or closes and is always allowed.
  public static func event(for key: PanelKey, _ modifiers: KeyModifiers) -> Event? {
    switch key {
    case .escape: nil
    case .returnKey: .returnKey(nil)
    case .space, .delete: .selected(nil)
    case .p, .y: modifiers.contains(.command) ? .selected(nil) : .noClip
    case .up, .down:
      modifiers.contains(.option) && modifiers.contains(.command) ? .movePin(up: key == .up) : .noClip
    case .left, .right: .noClip
    }
  }

  public enum Selection: Equatable, Sendable {
    case row(Int), tile(Int)
    /// The only result of a query that matches this one item of the run.
    case result(String)
    /// A query without matches: there is no clip to act on.
    case nothing
    case unknown
  }

  /// The selected tile's place, none selected, or tiles whose selection can't be read.
  public enum TileSelection: Equatable, Sendable {
    case tile(Int), none, unreadable

    /// From what each tile says about itself in display order; nil when the grid couldn't be read.
    public init(_ selected: [Bool?]?) {
      guard let selected else { self = .unreadable; return }
      if let index = selected.firstIndex(of: true) { self = .tile(index) }
      else { self = selected.contains(nil) ? .unreadable : .none }
    }
  }

  /// `typed` is what the driver typed since the panels opened; `ours` maps each of the run's search keys to its item.
  /// `tiles` is nil when the image window can't be read. Without a query, no tiles at all counts as
  /// unread too: the run copies an image before it sends anything.
  public static func selection(typed: String, queryLength: Int?, rows: Int?, tiles: Int?, ours: [String: String],
                               row: Int?, tile: TileSelection) -> Selection {
    guard let length = queryLength ?? (typed.isEmpty ? 0 : nil), let rows, let tiles else { return .unknown }
    if length > 0 {
      guard length == typed.count, tiles == 0 else { return .unknown }
      if rows == 0 { return .nothing }
      return rows == 1 ? ours[typed].map(Selection.result) ?? .unknown : .unknown
    }
    guard tiles > 0 else { return .unknown }
    switch tile {
    case .tile(let index): return .tile(index)
    case .unreadable: return .unknown
    case .none: return row.map(Selection.row) ?? .unknown
    }
  }

  /// How many tiles the image grid has on screen. The driver always asks; only made-up desks don't.
  public enum Tiles: Equatable, Sendable { case count(Int), unread, notAsked }

  public struct Shown: Equatable, Sendable {
    public var selection: Selection
    public var textRows: Int?
    public var tiles: Tiles

    public init(selection: Selection, textRows: Int?, tiles: Tiles = .notAsked) {
      self.selection = selection
      self.textRows = textRows
      self.tiles = tiles
    }
  }

  /// The store as the panels show it: IDs in display order, a count, and what was captured since the run began.
  public struct StoreView: Equatable, Sendable {
    public var text: PinKeyGuard.TextRows
    public var images: PinKeyGuard.TextRows
    /// The nine newest unpinned items.
    public var slots: [String]
    /// All text items, pins included.
    public var textItems: Int
    public var captured: [String]
    /// All images, pins included.
    public var imageItems: Int
    /// The history is full: a new copy pushes an old one out and no count changes, so an
    /// out-of-date list can't be told from a current one.
    public var atLimit: Bool

    public init(text: PinKeyGuard.TextRows, images: PinKeyGuard.TextRows, slots: [String], textItems: Int, captured: [String],
                imageItems: Int? = nil, atLimit: Bool = false) {
      self.text = text
      self.images = images
      self.slots = slots
      self.textItems = textItems
      self.captured = captured
      self.imageItems = imageItems ?? images.pins.count + images.unpinned.count
      self.atLimit = atLimit
    }

    /// Rows the text list has once it shows this store. Another number means it shows an older one.
    var textRows: Int {
      text.pins.isEmpty ? textItems : textItems + (textItems > text.pins.count ? 2 : 1)
    }
    var tiles: [String] { images.pins + images.unpinned }

    /// The grid shows this store: all its images, or as many as fit when there are more than that.
    func shows(_ tiles: Tiles) -> Bool {
      switch tiles {
      case .count(let count): count == imageItems || (count >= ClipGuard.fullGrid && count < imageItems)
      case .unread: false
      case .notAsked: true
      }
    }
  }

  /// Fewer tiles than this always fit, so the grid must show every image the store has.
  static let fullGrid = 9

  /// The items an event would act on; nil stands for one that can't be told or isn't the one wanted.
  static func targets(of event: Event, shown: Shown, in store: StoreView) -> [String?] {
    let current = shown.textRows == store.textRows && !store.atLimit
    func item(row: Int) -> String? { current ? store.text.itemID(atRow: row) : nil }
    func item(tile: Int) -> String? { store.shows(shown.tiles) && !store.atLimit ? item(at: tile, in: store.tiles) : nil }
    func item(at index: Int, in list: [String]) -> String? { list.indices.contains(index) ? list[index] : nil }
    func selected() -> String? {
      switch shown.selection {
      case .row(let row): item(row: row)
      case .tile(let index): item(tile: index)
      case .result(let id): id
      case .nothing, .unknown: nil
      }
    }
    func only(_ wanted: String?, _ id: String?) -> String? { wanted == nil || wanted == id ? id : nil }
    func at(_ place: Place, _ id: String?) -> [String?] {
      [only(place.id, id), only(place.id, place.slot.flatMap { item(at: $0 - 1, in: store.slots) })]
    }

    switch event {
    case .noClip: return []
    case .selected(let wanted):
      return shown.selection == .nothing && wanted == nil ? [] : [only(wanted, selected())]
    case .returnKey(let wanted):
      if shown.selection == .nothing && wanted == nil { return [] }
      if case .result = shown.selection { return [only(wanted, selected())] }
      return [only(wanted, selected()), only(wanted, store.slots.first)]
    case .movePin(let up):
      guard case .row = shown.selection, let id = selected(), let place = store.text.pins.firstIndex(of: id) else { return [nil] }
      let other = place + (up ? -1 : 1)
      return store.text.pins.indices.contains(other) ? [id, store.text.pins[other]] : [id]
    case .quickSlot(let number, let wanted):
      return [only(wanted, current ? item(at: number - 1, in: store.slots) : nil)]
    case .click(let place):
      return at(place, place.isTile ? item(tile: place.index) : item(row: place.index))
    case .menuEntry(let place):
      return at(place, place.isTile ? item(at: place.index, in: store.tiles) : store.text.itemID(atRow: place.index))
    }
  }

  private static func readsScreen(_ event: Event) -> Bool {
    switch event {
    case .noClip, .menuEntry: false
    case .selected, .returnKey, .movePin, .click, .quickSlot: true
    }
  }

  /// Why `event` must not be sent now, or nil. The screen is read before and after the store, so a
  /// selection that moved meanwhile is noticed; the pasteboard's change count and Ctrl-C come last.
  @MainActor
  static func refusal(of event: Event, on desk: some ClipDesk) throws -> Refusal? {
    if desk.stopRequested { return .interrupted }
    let shown = readsScreen(event) ? desk.shown() : Shown(selection: .unknown, textRows: nil)
    var store = try desk.storeView()
    if !desk.created.isSuperset(of: store.captured) {
      guard try desk.adoptOwnCaptures() else { return .outsideCopy }
      store = try desk.storeView()
      guard desk.created.isSuperset(of: store.captured) else { return .outsideCopy }
    }
    let targets = targets(of: event, shown: shown, in: store)
    let moved = readsScreen(event) && desk.shown() != shown
    guard desk.pasteboardIsOurs() else { return .outsideCopy }
    if desk.stopRequested { return .interrupted }
    return !moved && targets.allSatisfy { $0.map(desk.created.contains) ?? false } ? nil : .notOurs
  }

  /// Sends `event` with `send`, or throws a `Refusal` and sends nothing. While the lists are still
  /// filling the target can't be confirmed yet, so it looks again, up to `looks` times.
  @MainActor
  public static func act(_ event: Event, on desk: some ClipDesk, looks: Int = 20, send: () throws -> Void) throws {
    for look in 1...max(looks, 1) {
      guard let refusal = try refusal(of: event, on: desk) else { return try send() }
      guard refusal == .notOurs, look < looks else { throw refusal }
      desk.settle()
    }
  }

  /// After a check: whether a copy that isn't the run's happened since its last event. A store that
  /// can't be read counts as one.
  @MainActor
  public static func sawOutsideCopy(on desk: some ClipDesk) -> Bool {
    do { try act(.noClip, on: desk) {} }
    catch Refusal.interrupted { return false }
    catch { return true }
    return false
  }

  /// Every captured item is the run's: its images are known by ID, and the store holds exactly as
  /// many items with the run's own marker as there are others.
  public static func allOurs(captured: Set<String>, images: Set<String>, marked: Int) -> Bool {
    captured.subtracting(images).count == marked
  }

  /// Orbit's ⌘V may reach the scratch window only while the pasteboard holds exactly Orbit's one
  /// write, marked as the item under test. The marker is read between two reads of the change count.
  public static func allowsPaste(of item: String, expectedChange: Int, change: () -> Int, marker: () -> String?) -> Bool {
    change() == expectedChange && marker() == item && change() == expectedChange
  }

  /// A check during which another copy happened can't pass, whatever it saw.
  public static func apply(outsideCopy happened: Bool, to result: CheckResult) -> CheckResult {
    apply(ended: happened ? outsideCopy : nil, to: result)
  }

  /// Nor can a check during which the run ended for `why`.
  public static func apply(ended why: String?, to result: CheckResult) -> CheckResult {
    guard let why, result.status != .skipped else { return result }
    let reason = result.status == .fail && !result.reason.isEmpty && !result.reason.contains(why)
      ? result.reason + "; " + why : result.status == .fail && !result.reason.isEmpty ? result.reason : why
    return CheckResult(id: result.id, status: .fail, reason: reason, details: result.details, durationMs: result.durationMs)
  }
}
