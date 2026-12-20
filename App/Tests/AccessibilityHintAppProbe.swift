import AppKit
import ClipCore

/// Standalone AppKit probe for the A020 missing-Accessibility hint panel and
/// read-only layout keycode lookup (SPEC story 42, 43a, 43b; never posts CGEvents
/// or changes keyboard layouts).
@main
@MainActor
enum AccessibilityHintAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  static func main() {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try verifyHintLifecycle()
      try verifyPasteKeyCodeLookup()
      print("Accessibility hint and paste keycode probe passed.")
    } catch {
      print("Accessibility hint probe failed: \(error)")
      exit(1)
    }
  }

  private static func hintWindows() -> [NSWindow] {
    NSApp.windows.filter { $0.accessibilityLabel() == AccessibilityPasteHint.messageAccessibilityLabel }
  }

  private static func findButton(in view: NSView?, label: String) -> NSButton? {
    guard let view else { return nil }
    if let button = view as? NSButton, button.accessibilityLabel() == label {
      return button
    }
    for subview in view.subviews {
      if let found = findButton(in: subview, label: label) { return found }
    }
    return nil
  }

  private static func verifyHintLifecycle() throws {
    let geometry = NotchGeometry(
      screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
      menuBarHeight: 37,
      notchWidth: 200
    )
    var openedURLs: [URL] = []
    let controller = AccessibilityHintController { openedURLs.append($0) }
    try require(hintWindows().isEmpty, "Hint panel must not allocate a window before show()")

    controller.show(message: AccessibilityPasteHint.message, in: geometry)
    let shown = hintWindows()
    try require(shown.count == 1, "Expected exactly one visible hint panel after show(), got \(shown.count)")
    let panel = shown[0]
    try require(panel.isVisible, "Hint panel should be visible after show()")
    try require(!panel.canBecomeKey && !panel.canBecomeMain, "Hint panel must remain non-activating")
    try require(orbitRequestedLevel(panel) == .statusBar, "Hint panel must request statusBar level")
    try require(panel.level.rawValue < NSWindow.Level.normal.rawValue, "Hint panel must stay below normal windows")
    try require(
      panel.collectionBehavior.contains(.canJoinAllSpaces) &&
        panel.collectionBehavior.contains(.fullScreenAuxiliary),
      "Hint panel must appear across all Spaces and full-screen apps"
    )

    guard let settingsButton = findButton(
      in: panel.contentView,
      label: AccessibilityPasteHint.settingsButtonAccessibilityLabel
    ) else {
      throw Failure(description: "Missing Open Accessibility Settings button in hint panel")
    }
    settingsButton.performClick(nil)
    try require(
      openedURLs == [AccessibilityPasteHint.accessibilitySettingsURL],
      "Clicking Settings button did not open the Accessibility settings URL"
    )
    try require(
      hintWindows().allSatisfy { !$0.isVisible },
      "Clicking Settings button should dismiss the hint panel"
    )

    // Repeated show + dismiss must leave zero visible hint panels and never leak windows.
    controller.show(message: AccessibilityPasteHint.message, in: geometry)
    controller.show(message: AccessibilityPasteHint.message, in: geometry)
    try require(
      hintWindows().filter(\.isVisible).count == 1,
      "Repeated show() should replace the previous hint panel instead of stacking"
    )
    controller.dismiss()
    try require(
      hintWindows().allSatisfy { !$0.isVisible },
      "dismiss() should hide and tear down the hint panel"
    )
  }

  private static func verifyPasteKeyCodeLookup() throws {
    let code = Paster.currentPasteKeyCode()
    try require(code < 128, "Resolved virtual keycode \(code) is outside the valid 0..<128 range")
  }

  private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw Failure(description: message) }
  }
}
