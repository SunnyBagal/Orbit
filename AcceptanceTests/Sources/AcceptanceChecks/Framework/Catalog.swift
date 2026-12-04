/// One acceptance ID (`A001`–`A028`, as listed in Orbit's feature list).
public struct AcceptanceID: Sendable, Equatable {
  public let id: String
  public let summary: String

  public init(_ id: String, _ summary: String) {
    self.id = id
    self.summary = summary
  }
}

/// Every acceptance ID, in run order. This list is complete: a later slice adds checks for
/// these IDs (see `CheckSlice`), never an entry here. A001 runs first, while the owner was
/// active moments ago (B9 is defined while the user is active).
public enum Catalog {
  public static let all: [AcceptanceID] = [
    .init("A001", "Copy appears in Orbit within 1 s"),
    .init("A002", "Hotkey opens keyboard mode without activating Orbit"),
    .init("A003", "With 3 pins, hotkey then Return pastes the newest copy"),
    .init("A004", "Return pastes into TextEdit, Safari and Terminal, 50/50"),
    .init("A005", "A click with 0-3 px of movement pastes, 50/50"),
    .init("A006", "Shift pastes plain text, Command copies only, no multi-selection"),
    .init("A007", "Command-1 to 9 paste the nine newest unpinned items; badges match"),
    .init("A008", "Every write path carries the item-id marker and creates no duplicate"),
    .init("A009", "Hover dwell opens the panels; a fast pass does not"),
    .init("A010", "Keystrokes reach TextEdit while panels are hover-opened"),
    .init("A011", "Hover panels survive the gap and close after leaving"),
    .init("A012", "Open on hover defaults per screen type"),
    .init("A013", "Hotkey, query, Return pastes into the previous app"),
    .init("A014", "Space opens preview; typed spaces reach the query"),
    .init("A015", "Esc clears then closes; Return with no matches does nothing"),
    .init("A016", "Hotkey again moves the selection down"),
    .init("A017", "Arrow keys switch and move; initial selection is the newest copy"),
    .init("A018", "Context menu on tiles and rows"),
    .init("A019", "Delete, pin and reorder keys"),
    .init("A020", "Without Accessibility, copy only with a hint"),
    .init("A021", "Panels over a full-screen app and on a second Space"),
    .init("A022", "Panels hang from the top centre on a screen without a notch"),
    .init("A023", "End-to-end privacy of skipped copies"),
    .init("A024", "Menu bar menu items"),
    .init("A025", "Settings persist across relaunch"),
    .init("A026", "Contrast of black text on both panel colours"),
    .init("A027", "Empty states and image placeholders"),
    .init("A028", "Rows and tiles deallocate"),
  ]

  public static func contains(_ id: String) -> Bool { all.contains { $0.id == id } }
}

/// Hardware or environment a check needs. A run on a Mac without it reports `skipped`.
public enum Requirement: String, Codable, Sendable, CaseIterable {
  case notch
  case screenWithoutNotch
  case secondScreen
  case fullScreenApp
}

/// What this machine offers, detected by the driver before any check runs.
public struct HardwareProfile: Sendable, Equatable {
  public var screens: Int
  public var hasNotchScreen: Bool
  public var hasScreenWithoutNotch: Bool
  public var fullScreenAppAvailable: Bool

  public init(screens: Int, hasNotchScreen: Bool, hasScreenWithoutNotch: Bool, fullScreenAppAvailable: Bool) {
    self.screens = screens
    self.hasNotchScreen = hasNotchScreen
    self.hasScreenWithoutNotch = hasScreenWithoutNotch
    self.fullScreenAppAvailable = fullScreenAppAvailable
  }

  public func offers(_ requirement: Requirement) -> Bool {
    switch requirement {
    case .notch: hasNotchScreen
    case .screenWithoutNotch: hasScreenWithoutNotch
    case .secondScreen: screens >= 2
    case .fullScreenApp: fullScreenAppAvailable
    }
  }
}
