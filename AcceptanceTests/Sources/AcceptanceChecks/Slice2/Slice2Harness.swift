import CoreGraphics

/// What slice 2's checks (A002, A009–A022) need from the driver, on top of slice 1's harness.
/// The driver implements it against the installed app; the checks' unit tests implement it
/// with a fake.
///
/// The same rules as slice 1 hold (issue 138, CLAUDE.md Privacy): copies are synthetic,
/// everything returned is shape only (IDs, counts, frames, timings, booleans), keys typed
/// through the system go only to a scratch window, and anything the harness changes in
/// Orbit (pins, the driver's own items) is put back or left as synthetic history.
@MainActor
public protocol Slice2Harness: Slice1Harness {
  /// Seconds on a monotonic clock. `pause` advances it.
  var clock: Double { get }

  // MARK: Screens and Orbit's settings

  /// Every screen, in global top-left coordinates (the space of pointer positions).
  func screens() -> [ScreenInfo]
  /// The screen holding most of `target`'s scratch window, as an index into `screens()`.
  func screenIndex(of target: TargetApp) -> Int?
  /// Orbit's saved "Open on hover" choice for notch screens (`true`) or other screens
  /// (`false`); nil when it was never changed, so Orbit's default applies.
  func savedOpenOnHover(notchScreens: Bool) -> Bool?
  /// Orbit's saved hover dwell in milliseconds; nil when never changed.
  func savedHoverDwellMs() -> Int?

  // MARK: Input

  /// Moves the pointer at once (no click).
  func movePointer(to point: CGPoint)
  /// Moves the pointer in a straight line over `seconds`, in small steps (no click).
  func sweepPointer(from start: CGPoint, to end: CGPoint, seconds: Double)
  /// Presses Orbit's hotkey through the system, as the user would.
  func pressHotkey() throws
  /// Sends one key to Orbit's process (the open panels).
  func sendKey(_ key: PanelKey, _ modifiers: KeyModifiers) throws
  /// Types `text` (ASCII letters, digits, `-` and spaces) into Orbit's process; a space is
  /// the Space key.
  func typeQuery(_ text: String) throws
  /// Types lowercase letters through the system, where the window server sends them (the
  /// key window). Refuses unless `target`'s scratch window is frontmost.
  func typeThroughSystem(_ text: String, expecting target: TargetApp) throws
  /// A query that finds `item` and nothing else in Orbit's history. `item` must be one of
  /// the harness's copies.
  func searchQuery(for item: SyntheticItem) -> String

  // MARK: Observations

  func panels() -> PanelsObservation
  /// Characters in Orbit's search query, or nil if the field can't be read.
  func queryLength() -> Int?
  func previewOpen() -> Bool
  /// Characters (TextEdit, Safari) or bytes (Terminal) in the target's scratch input.
  func inputSize(_ target: TargetApp) throws -> Int
  /// The target app is frontmost with its scratch window in front.
  func isFrontmost(_ target: TargetApp) -> Bool
  /// App activations (of any app, Orbit included) since the run started.
  var activationCount: Int { get }
  /// ⌘V key-downs Orbit posted since the run started (the event guard blocks any that
  /// isn't part of a paste trial).
  var orbitPasteCount: Int { get }
  var pasteboardChangeCount: Int { get }
  /// Orbit is still the process the run started with (it wasn't relaunched).
  var orbitProcessUnchanged: Bool { get }

  // MARK: Orbit's store (shape only)

  /// A panel's unpinned item IDs, newest first (at least the first 12).
  func unpinnedIDs(_ panel: Panel) throws -> [String]
  /// A panel's pinned item IDs, in display order.
  func pinnedIDs(_ panel: Panel) throws -> [String]
  func itemExists(_ id: String) throws -> Bool

  // MARK: Selection and menus

  /// With the panels open, presses ⌘Return (copy only) and returns the item ID in the
  /// marker Orbit wrote, or nil if nothing was written within 1.5 s. Leaves the panels closed.
  func copySelectedItem() throws -> String?
  /// The text list's selected display row (0 is the top row), or nil if none or unreadable.
  func selectedTextRow() -> Int?
  /// With the panels open, right-clicks `spot`, reads the context menu's entries in order,
  /// then chooses `choose`, or dismisses the menu when it is nil.
  func contextMenu(on spot: Trigger.Spot, choose: MenuEntry?) throws -> [MenuEntry]

  // MARK: Full screen and Spaces

  /// Puts `target`'s scratch window into full screen or back; true when it got there.
  func setFullScreen(_ on: Bool, _ target: TargetApp) throws -> Bool
  /// Switches to the next (or previous) desktop Space; true when the Space changed.
  func switchDesktopSpace(forward: Bool) throws -> Bool

  // MARK: Accessibility denied (A020)

  /// The owner started this run after turning off Orbit's Accessibility permission.
  var accessibilityDeniedRun: Bool { get }
  /// Opens the panels, presses Return on `item` (the newest copy) and observes the result.
  func returnWithoutAccessibility(_ item: SyntheticItem, into target: TargetApp) throws -> DeniedObservation
  /// Asks the owner to turn Orbit's Accessibility permission back on and waits until they
  /// say it's done; false when they didn't (time-out or no answer).
  func waitForOwnerToGrantAccessibility() -> Bool
}

/// One screen. Frames are global top-left coordinates.
public struct ScreenInfo: Sendable, Equatable {
  public let frame: CGRect
  public let hasNotch: Bool
  public let menuBarHeight: CGFloat
  /// Where hovering opens the panels: the notch, or on a screen without one the
  /// notch-sized area at the top centre.
  public let hoverArea: CGRect

  public init(frame: CGRect, hasNotch: Bool, menuBarHeight: CGFloat, hoverArea: CGRect) {
    self.frame = frame
    self.hasNotch = hasNotch
    self.menuBarHeight = menuBarHeight
    self.hoverArea = hoverArea
  }
}

public enum PanelState: Sendable, Equatable {
  case closed
  /// Opened by hover: the panels don't take keys.
  case hover
  /// Opened by the hotkey: the panels take keys without activating Orbit.
  case keyboard
  /// Open, but the mode couldn't be told.
  case openUnknownMode

  public var isOpen: Bool { self != .closed }
}

public struct PanelsObservation: Sendable, Equatable {
  public var state: PanelState
  public var images: CGRect?
  public var text: CGRect?

  public init(state: PanelState, images: CGRect? = nil, text: CGRect? = nil) {
    self.state = state
    self.images = images
    self.text = text
  }
}

/// Keys the checks send to Orbit's panels.
public enum PanelKey: Sendable, Equatable {
  case escape, space, returnKey, left, right, up, down, delete, y, p
}

extension KeyModifiers {
  public static let option = KeyModifiers(rawValue: 4)
}

/// Context menu entries (SPEC: Right-click menu), as the harness recognised them.
public enum MenuEntry: String, Sendable, Equatable {
  case paste, pastePlainText, pin, unpin, preview, delete, addToShelf, addToQueue
  /// An entry the harness didn't recognise. Its text is never kept.
  case other

  /// Paste · Paste as plain text · Pin/Unpin · Preview · Delete · Add to Shelf · Add to Queue.
  public static func expected(pinned: Bool) -> [MenuEntry] {
    [.paste, .pastePlainText, pinned ? .unpin : .pin, .preview, .delete, .addToShelf, .addToQueue]
  }
}

/// A020: Return while Orbit lacks Accessibility.
public struct DeniedObservation: Sendable, Equatable {
  /// The pasteboard's marker names the item: Orbit copied it.
  public var markerMatches: Bool
  /// Characters the target gained (it must gain none).
  public var targetDelta: Int?
  public var orbitPasteKeyDowns: Int
  /// The "Copied. Press ⌘V to paste" hint appeared.
  public var hintShown: Bool
  /// An explanation offering to open System Settings was on screen.
  public var explanationShown: Bool
  public var targetStayedFrontmost: Bool

  public init(markerMatches: Bool, targetDelta: Int?, orbitPasteKeyDowns: Int, hintShown: Bool,
              explanationShown: Bool, targetStayedFrontmost: Bool) {
    self.markerMatches = markerMatches
    self.targetDelta = targetDelta
    self.orbitPasteKeyDowns = orbitPasteKeyDowns
    self.hintShown = hintShown
    self.explanationShown = explanationShown
    self.targetStayedFrontmost = targetStayedFrontmost
  }

  /// Fixed phrases for each expectation that failed; empty means Return copied only.
  public var failures: [String] {
    var out: [String] = []
    if !markerMatches { out.append("Return did not copy the item") }
    if let targetDelta {
      if targetDelta != 0 { out.append("target gained \(targetDelta) characters, expected 0") }
    } else {
      out.append("target input size unavailable")
    }
    if orbitPasteKeyDowns != 0 { out.append("Orbit posted \(orbitPasteKeyDowns) ⌘V without Accessibility") }
    if !hintShown { out.append("no \"press ⌘V\" hint") }
    if !explanationShown { out.append("no explanation offering System Settings") }
    if !targetStayedFrontmost { out.append("target app lost frontmost") }
    return out
  }
}

/// A022 (SPEC: Placement): on a screen without a notch the panels hang from the menu bar at
/// the top centre, either side of the centre line. Frames are global top-left coordinates.
public enum PanelPlacement {
  public static let tolerance: CGFloat = 2

  public static func failures(images: CGRect, text: CGRect, on screen: ScreenInfo) -> [String] {
    var out: [String] = []
    let bounds = screen.frame.insetBy(dx: -tolerance, dy: -tolerance)
    if !bounds.contains(images) || !bounds.contains(text) { out.append("panels not on the active screen") }
    let menuBarBottom = screen.frame.minY + screen.menuBarHeight
    if abs(images.minY - menuBarBottom) > tolerance || abs(text.minY - menuBarBottom) > tolerance {
      out.append("panels don't hang from the menu bar")
    }
    if images.maxX > text.minX + tolerance { out.append("image panel not left of the text panel") }
    let leftGap = screen.frame.midX - images.maxX
    let rightGap = text.minX - screen.frame.midX
    if leftGap < -tolerance || rightGap < -tolerance || abs(leftGap - rightGap) > tolerance {
      out.append("panels not centred on the screen")
    }
    return out
  }
}

/// Where the hover checks put the pointer. Frames are global top-left coordinates.
public enum HoverPlan {
  /// Orbit's default dwell (SPEC: Hover mode, ~200 ms).
  public static let defaultDwellMs = 200

  public static func dwellMs(saved: Int?) -> Int { saved ?? defaultDwellMs }

  /// Hover is on for a screen: the saved choice, or the default (on for notch screens only).
  public static func enabled(saved: Bool?, hasNotch: Bool) -> Bool { saved ?? hasNotch }

  /// A point on `screen` outside the notch, both panels and the gap: below where the panels
  /// hang (at most 760 pt under the menu bar), clamped onto the screen.
  public static func away(on screen: ScreenInfo) -> CGPoint {
    let below = screen.frame.minY + screen.menuBarHeight + 760
    return CGPoint(x: screen.frame.midX, y: min(below, screen.frame.maxY - 8))
  }

  /// A fast pass along the menu bar across the hover area: from one hover-area width
  /// beyond one side to the same beyond the other, clamped onto the screen. Even-numbered
  /// passes go left to right.
  public static func pass(_ index: Int, on screen: ScreenInfo) -> (start: CGPoint, end: CGPoint) {
    let area = screen.hoverArea
    let y = area.midY
    let left = CGPoint(x: max(screen.frame.minX + 2, area.minX - area.width), y: y)
    let right = CGPoint(x: min(screen.frame.maxX - 2, area.maxX + area.width), y: y)
    return index % 2 == 0 ? (left, right) : (right, left)
  }

  /// Seconds for a pass so the pointer spends at most a third of the dwell over the hover
  /// area (it covers the area's width at constant speed).
  public static func passSeconds(_ index: Int, on screen: ScreenInfo, dwellMs: Int) -> Double {
    let (start, end) = pass(index, on: screen)
    let length = abs(end.x - start.x)
    guard length > 0, screen.hoverArea.width > 0 else { return 0.05 }
    let inside = Double(dwellMs) / 1000 / 3
    return max(0.02, inside * Double(length / screen.hoverArea.width))
  }
}
