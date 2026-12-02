/// Decides whether an activation posts ⌘V or falls back to copy-only with a hint when
/// Accessibility permission is missing (SPEC: Paste / Accessibility first-run, story 43b, F044).
///
/// The injected trust check runs on every paste activation with no caching, so granting
/// (or revoking) Accessibility takes effect on the next activation without a relaunch.
/// Explicit `⌘` copy-only activations never post ⌘V and never show a permission hint.
public struct PasteDecision {
  public static let missingAccessibilityHint = "Copied. Press ⌘V to paste"

  public enum Outcome: Equatable, Sendable {
    /// Write the item and post ⌘V into the frontmost app.
    case postCommandV
    /// Explicit ⌘ copy-only activation: write the item without posting ⌘V or showing a hint.
    case copyOnly
    /// Accessibility is not granted on a paste activation: write the item, never post ⌘V,
    /// and show the hint (`"Copied. Press ⌘V to paste"`).
    case copyOnlyWithHint(String)

    public var shouldPostCommandV: Bool {
      self == .postCommandV
    }

    public var hint: String? {
      if case .copyOnlyWithHint(let text) = self { return text }
      return nil
    }
  }

  private let isAccessibilityTrusted: () -> Bool

  public init(isAccessibilityTrusted: @escaping () -> Bool) {
    self.isAccessibilityTrusted = isAccessibilityTrusted
  }

  /// Resolves what to do after writing `mode` to the pasteboard.
  public func resolve(mode: WriteMode) -> Outcome {
    guard mode != .copyOnly else { return .copyOnly }
    return isAccessibilityTrusted()
      ? .postCommandV
      : .copyOnlyWithHint(Self.missingAccessibilityHint)
  }
}
