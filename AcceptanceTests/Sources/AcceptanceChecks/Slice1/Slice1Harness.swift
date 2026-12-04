import CoreGraphics

/// What slice 1's checks (A001, A003–A008) need from the driver. The driver implements it
/// against the installed app; the checks' unit tests implement it with a fake.
///
/// Rules every implementation keeps (issue 138, CLAUDE.md Privacy): copies are synthetic
/// (made by the harness, unique per run); everything returned is shape only (IDs, counts,
/// sizes, timings, booleans); a paste can land only in the harness's own scratch window.
@MainActor
public protocol Slice1Harness: AnyObject {
  /// How many trials this run asked for. Fewer than a check requires makes it `skipped`.
  var counts: TrialCounts { get }
  /// The owner stopped the run (Ctrl-C).
  var interrupted: Bool { get }
  func pause(_ seconds: Double)

  /// Opens the target's scratch window if needed and brings it to the front.
  func prepare(_ target: TargetApp) throws
  func close(_ target: TargetApp) throws

  /// Copies a new synthetic text item (rich text with a plain-text twin) and waits until
  /// Orbit has stored it.
  func copyText(_ label: String) throws -> SyntheticItem
  /// Copies a new small synthetic PNG and waits until Orbit has stored it.
  func copyImage() throws -> SyntheticItem
  /// Pins `item` (the newest copy) with ⌘P in the panels.
  func pin(_ item: SyntheticItem) throws
  /// Unpins a pin the harness made, finding it by search.
  func unpin(_ item: SyntheticItem) throws
  func pinCount(_ panel: Panel) throws -> Int
  /// IDs in quick slots ⌘1–⌘9: the nine newest unpinned items across both panels.
  func quickSlotIDs() throws -> [String]

  /// Opens the panels with the hotkey (keyboard mode) and waits for them.
  func openPanels() throws
  func closePanels() throws
  /// Rows selected in the text list while the panels are open, or nil if unreadable.
  func selectedTextRows() -> Int?
  /// Opens the panels, finds where each quick slot's item is drawn and where the badges
  /// are, and closes them.
  func badgeLayout() throws -> BadgeLayout

  /// Opens the panels, asks `trigger` (called while they're open) what to press or click,
  /// makes Orbit write `item` that way into `target`'s scratch window, and reports what
  /// happened. The target must already be prepared.
  func write(_ item: SyntheticItem, path: WritePath, into target: TargetApp,
             trigger: () throws -> Trigger) throws -> PasteObservation

  /// Moves the pointer in place so the user counts as active; returns seconds since the last
  /// input, read just after the move (near zero when the move counted as activity).
  func nudgePointer() -> Double
  /// Makes one synthetic copy from `source` and returns milliseconds from the pasteboard
  /// change until the item is in Orbit's store, or nil if it never arrived (3 s).
  func timeCapture(_ label: String, from source: CopySource) throws -> Double?
}

public struct TrialCounts: Sendable, Equatable {
  public var trialsPerApp: Int
  public var clickTrials: Int
  public var latencyTrials: Int

  public init(trialsPerApp: Int, clickTrials: Int, latencyTrials: Int) {
    self.trialsPerApp = trialsPerApp
    self.clickTrials = clickTrials
    self.latencyTrials = latencyTrials
  }
}

/// Paste targets. The raw value names the app in results ("SafariPassed").
public enum TargetApp: String, Sendable, CaseIterable {
  case textEdit = "TextEdit", safari = "Safari", terminal = "Terminal"
}

public enum Panel: String, Sendable {
  case text, images
}

/// A001's two ways to copy: the harness's own pasteboard write, or ⌘A ⌘C in TextEdit.
public enum CopySource: Sendable {
  case pasteboard, textEdit
}

/// A synthetic item the harness copied and Orbit stored: its ID, label and size only.
public struct SyntheticItem: Sendable, Equatable {
  public let id: String
  public let label: String
  /// UTF-8 bytes of the token for text, 0 for an image.
  public let size: Int
  public let isImage: Bool

  public init(id: String, label: String, size: Int, isImage: Bool) {
    self.id = id
    self.label = label
    self.size = size
    self.isImage = isImage
  }

  /// Characters the target gains when this item is pasted: the ASCII token's length, or
  /// one attachment character for an image pasted into TextEdit's rich document.
  public var pasteDelta: Int { isImage ? 1 : size }
}

public struct KeyModifiers: OptionSet, Sendable, Hashable {
  public let rawValue: Int
  public init(rawValue: Int) { self.rawValue = rawValue }
  public static let shift = KeyModifiers(rawValue: 1)
  public static let command = KeyModifiers(rawValue: 2)
}

/// What makes Orbit write.
public enum Trigger: Sendable, Equatable {
  public enum Key: Sendable, Equatable {
    case returnKey
    /// 1–9 (with ⌘, a quick slot).
    case digit(Int)
  }

  /// Where to click, worked out by the harness from Orbit's layout.
  public enum Spot: Sendable, Equatable {
    /// The text list's first history row; the item must be the newest unpinned text.
    case newestRow(SyntheticItem)
    /// The image grid's first history tile; the item must be the newest unpinned image.
    case newestTile(SyntheticItem)
  }

  /// A key sent to Orbit's panels.
  case key(Key, KeyModifiers)
  /// A click, moving the pointer by the vector between mouse-down and mouse-up.
  case click(Spot, CGVector, KeyModifiers)
}

/// A005 (DD-10): pointer movement between mouse-down and mouse-up, cycling through 0–3 px
/// (Euclidean length) in every direction. Each must still paste.
public enum ClickPlan {
  public static let offsets: [CGVector] = [
    CGVector(dx: 0, dy: 0), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: -1), CGVector(dx: -1, dy: 1),
    CGVector(dx: 2, dy: 0), CGVector(dx: 0, dy: 2), CGVector(dx: -2, dy: -2), CGVector(dx: 3, dy: 0),
    CGVector(dx: 0, dy: -3), CGVector(dx: -3, dy: 0), CGVector(dx: 2, dy: -2), CGVector(dx: 0, dy: 3),
  ]

  public static func offset(forTrial trial: Int) -> CGVector { offsets[trial % offsets.count] }

  public static func length(_ vector: CGVector) -> CGFloat { (vector.dx * vector.dx + vector.dy * vector.dy).squareRoot() }
}

/// Where the panels draw each quick slot's item, and where Accessibility found badges.
/// Frames are global screen points (top-left origin).
public struct BadgeLayout: Sendable, Equatable {
  /// Slot (1–9) → its item's row or tile frame.
  public var expected: [Int: CGRect]
  /// The panels' list areas; a frame outside them can't be seen.
  public var visible: [CGRect]
  public var badges: [Badge]

  public struct Badge: Sendable, Equatable {
    public let slot: Int
    public let center: CGPoint
    public init(slot: Int, center: CGPoint) {
      self.slot = slot
      self.center = center
    }
  }

  public init(expected: [Int: CGRect], visible: [CGRect], badges: [Badge]) {
    self.expected = expected
    self.visible = visible
    self.badges = badges
  }
}

/// A007: each quick-slot badge sits on its item's row or tile.
public enum BadgeCheck {
  public struct Outcome: Equatable, Sendable {
    public var verified = 0
    public var offscreen = 0
    public var mismatched = 0
    public init(verified: Int = 0, offscreen: Int = 0, mismatched: Int = 0) {
      self.verified = verified
      self.offscreen = offscreen
      self.mismatched = mismatched
    }
  }

  /// A slot whose frame isn't fully visible can't be checked (offscreen). A visible slot
  /// passes when exactly one badge names it and that badge lies inside its frame. A badge
  /// naming a slot with no expected frame is a mismatch.
  public static func evaluate(_ layout: BadgeLayout) -> Outcome {
    var outcome = Outcome()
    for slot in 1...9 {
      guard let frame = layout.expected[slot] else {
        if layout.badges.contains(where: { $0.slot == slot }) { outcome.mismatched += 1 }
        continue
      }
      guard layout.visible.contains(where: { $0.contains(frame) }) else {
        outcome.offscreen += 1
        continue
      }
      let named = layout.badges.filter { $0.slot == slot }
      if named.count == 1, frame.contains(named[0].center) { outcome.verified += 1 } else { outcome.mismatched += 1 }
    }
    return outcome
  }
}
