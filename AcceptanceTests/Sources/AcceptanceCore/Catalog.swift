/// Hardware or environment an acceptance ID needs. A run that lacks one reports `skipped`.
public enum Requirement: String, Codable, Sendable, CaseIterable {
  case notch
  case screenWithoutNotch
  case secondScreen
  case fullScreenApp
}

/// One acceptance ID from `features.json` (`A001`–`A028`) and what this driver knows about it.
public struct AcceptanceCheck: Sendable, Equatable {
  public let id: String
  public let summary: String
  public let slice: Int
  public let requirements: Set<Requirement>
  /// Built in this driver. Unbuilt IDs always report `skipped`.
  public let implemented: Bool

  public init(id: String, summary: String, slice: Int, requirements: Set<Requirement> = [], implemented: Bool) {
    self.id = id
    self.summary = summary
    self.slice = slice
    self.requirements = requirements
    self.implemented = implemented
  }
}

public enum Catalog {
  /// Every acceptance ID, in run order. A001 runs first, while the owner was active moments
  /// ago (B9 is defined while the user is active).
  public static let all: [AcceptanceCheck] = [
    .init(id: "A001", summary: "Copy appears in Orbit within 1 s", slice: 1, implemented: true),
    .init(id: "A002", summary: "Hotkey opens keyboard mode without activating Orbit", slice: 2, implemented: false),
    .init(id: "A003", summary: "With 3 pins, hotkey then Return pastes the newest copy", slice: 1, implemented: true),
    .init(id: "A004", summary: "Return pastes into TextEdit, Safari and Terminal, 50/50", slice: 1, implemented: true),
    .init(id: "A005", summary: "A click with 0-3 px of movement pastes, 50/50", slice: 1, implemented: true),
    .init(id: "A006", summary: "Shift pastes plain text, Command copies only, no multi-selection", slice: 1, implemented: true),
    .init(id: "A007", summary: "Command-1 to 9 paste the nine newest unpinned items; badges match", slice: 1, implemented: true),
    .init(id: "A008", summary: "Every write path carries the item-id marker and creates no duplicate", slice: 1, implemented: true),
    .init(id: "A009", summary: "Hover dwell opens the panels; a fast pass does not", slice: 2,
          requirements: [.notch], implemented: false),
    .init(id: "A010", summary: "Keystrokes reach TextEdit while panels are hover-opened", slice: 2,
          requirements: [.notch], implemented: false),
    .init(id: "A011", summary: "Hover panels survive the gap and close after leaving", slice: 2,
          requirements: [.notch], implemented: false),
    .init(id: "A012", summary: "Open on hover defaults per screen type", slice: 2, implemented: false),
    .init(id: "A013", summary: "Hotkey, query, Return pastes into the previous app", slice: 2, implemented: false),
    .init(id: "A014", summary: "Space opens preview; typed spaces reach the query", slice: 2, implemented: false),
    .init(id: "A015", summary: "Esc clears then closes; Return with no matches does nothing", slice: 2, implemented: false),
    .init(id: "A016", summary: "Hotkey again moves the selection down", slice: 2, implemented: false),
    .init(id: "A017", summary: "Arrow keys switch and move; initial selection is the newest copy", slice: 2, implemented: false),
    .init(id: "A018", summary: "Context menu on tiles and rows", slice: 2, implemented: false),
    .init(id: "A019", summary: "Delete, pin and reorder keys", slice: 2, implemented: false),
    .init(id: "A020", summary: "Without Accessibility, copy only with a hint", slice: 2, implemented: false),
    .init(id: "A021", summary: "Panels over a full-screen app and on a second Space", slice: 2,
          requirements: [.fullScreenApp], implemented: false),
    .init(id: "A022", summary: "Panels hang from the top centre on a screen without a notch", slice: 2,
          requirements: [.screenWithoutNotch], implemented: false),
    .init(id: "A023", summary: "End-to-end privacy of skipped copies", slice: 3, implemented: false),
    .init(id: "A024", summary: "Menu bar menu items", slice: 3, implemented: false),
    .init(id: "A025", summary: "Settings persist across relaunch", slice: 3, implemented: false),
    .init(id: "A026", summary: "Contrast of black text on both panel colours", slice: 3, implemented: false),
    .init(id: "A027", summary: "Empty states and image placeholders", slice: 3, implemented: false),
    .init(id: "A028", summary: "Rows and tiles deallocate", slice: 3, implemented: false),
  ]

  public static func check(_ id: String) -> AcceptanceCheck? { all.first { $0.id == id } }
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

public enum Planner {
  /// Why `check` must report `skipped` before it runs, or nil when it should run.
  /// A skipped check never becomes `pass`.
  public static func skipReason(for check: AcceptanceCheck, profile: HardwareProfile, selected: Set<String>?) -> String? {
    if let selected, !selected.contains(check.id) { return "not selected in this run (--only)" }
    if !check.implemented { return "not built in this driver yet (slice \(check.slice))" }
    let missing = check.requirements.filter { !profile.offers($0) }.map(\.rawValue).sorted()
    if !missing.isEmpty { return "this Mac lacks: " + missing.joined(separator: ", ") }
    return nil
  }
}
