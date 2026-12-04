import CoreGraphics
import Foundation

/// Text, Accessibility labels, timing, Settings link, and placement math for the A020
/// "Copied. Press ⌘V to paste" hint shown near the notch when Accessibility is not granted
/// (SPEC story 43b, `SPEC.md:254`, `SPEC.md:418`, issue 154).
public enum AccessibilityPasteHint {
  /// Exact SPEC hint text (`SPEC.md:254`, `PasteDecision.missingAccessibilityHint`).
  public static let message = PasteDecision.missingAccessibilityHint

  /// Accessibility label on the hint text so external checks (A020) can read it.
  public static let messageAccessibilityLabel = PasteDecision.missingAccessibilityHint

  /// Short explanation accompanying the Settings link (`SPEC.md:253`, `SPEC.md:418`).
  public static let explanation = "Enable auto-paste in"

  /// Title of the button that opens System Settings → Privacy & Security → Accessibility.
  public static let settingsButtonTitle = "Accessibility Settings…"

  /// Accessibility label for the System Settings link button.
  public static let settingsButtonAccessibilityLabel = "Open Accessibility Settings"

  /// Deep link to System Settings → Privacy & Security → Accessibility.
  public static let accessibilitySettingsURL = URL(
    string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
  )!

  /// Duration the hint stays at full opacity before fading out (~1.5 s).
  public static let displayDuration: TimeInterval = 1.5

  /// Fade-out animation duration before the panel is ordered out and released.
  public static let fadeOutDuration: TimeInterval = 0.25

  /// Compact panel dimensions in points: wide enough for the SPEC text and Settings button
  /// (< 300 pt), tall enough (> 40 pt) to separate cleanly from the 30 pt search pill while
  /// staying well below history panel dimensions.
  public static let panelSize = CGSize(width: 288, height: 58)

  /// Vertical gap below the notch / menu bar bottom edge.
  public static let topMargin: CGFloat = 8

  /// Minimum horizontal margin from screen edges when clamping on narrow displays.
  public static let horizontalInset: CGFloat = 12

  /// Computes the hint panel frame in AppKit screen coordinates (bottom-left origin),
  /// centred under `notchRect` (or the 200 pt top-centre virtual notch on displays without
  /// a physical notch) and clamped horizontally inside `screenFrame`.
  public static func frame(
    underNotch notchRect: CGRect,
    within screenFrame: CGRect,
    size: CGSize = Self.panelSize,
    topMargin: CGFloat = Self.topMargin,
    horizontalInset: CGFloat = Self.horizontalInset
  ) -> CGRect {
    let idealX = (notchRect.midX - size.width / 2).rounded()
    let minX = screenFrame.minX + horizontalInset
    let maxX = max(minX, screenFrame.maxX - horizontalInset - size.width)
    let clampedX = min(max(idealX, minX), maxX)
    let y = (notchRect.minY - topMargin - size.height).rounded()
    return CGRect(x: clampedX, y: y, width: size.width, height: size.height)
  }
}
