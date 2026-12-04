import ClipCore
import CoreGraphics
import Foundation
import Testing

@Suite("Missing-Accessibility paste hint (issue 154)")
struct AccessibilityPasteHintTests {
  @Test("Hint text, AX labels, timing, and Accessibility Settings deep link match SPEC")
  func hintCopyTimingAndSettingsURLMatchSpec() {
    #expect(AccessibilityPasteHint.message == "Copied. Press ⌘V to paste")
    #expect(AccessibilityPasteHint.message == PasteDecision.missingAccessibilityHint)
    #expect(AccessibilityPasteHint.messageAccessibilityLabel == "Copied. Press ⌘V to paste")
    #expect(!AccessibilityPasteHint.explanation.isEmpty)
    #expect(!AccessibilityPasteHint.settingsButtonTitle.isEmpty)
    #expect(!AccessibilityPasteHint.settingsButtonAccessibilityLabel.isEmpty)

    #expect(AccessibilityPasteHint.accessibilitySettingsURL.absoluteString
      == "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    #expect(AccessibilityPasteHint.displayDuration == 1.5)
    #expect(AccessibilityPasteHint.fadeOutDuration > 0 && AccessibilityPasteHint.fadeOutDuration <= 0.5)

    // Dimensions stay distinct from both the 30 pt search pill (> 40 pt) and 440x360 panels.
    #expect(AccessibilityPasteHint.panelSize.height > 40)
    #expect(AccessibilityPasteHint.panelSize.height < 200)
    #expect(AccessibilityPasteHint.panelSize.width < 300)
  }

  @Test("Hint frame centers under the notch on notched screens and top centre on non-notch screens")
  func framePlacementOnNotchedAndUnnotchedScreens() {
    // 1. Notched MacBook display (1512x982, 37 pt notch centred at x = 756).
    let notchedScreen = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let notchRect = CGRect(x: 656, y: 945, width: 200, height: 37)
    let notchedFrame = AccessibilityPasteHint.frame(underNotch: notchRect, within: notchedScreen)
    #expect(notchedFrame.size == AccessibilityPasteHint.panelSize)
    #expect(notchedFrame.midX == notchRect.midX)
    #expect(notchedFrame.maxY == notchRect.minY - AccessibilityPasteHint.topMargin)

    // 2. External non-notch display (2560x1440, 24 pt menu bar, 200 pt virtual notch at top centre).
    let externalScreen = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    let topCentreRect = CGRect(x: 1180, y: 1416, width: 200, height: 24)
    let externalFrame = AccessibilityPasteHint.frame(underNotch: topCentreRect, within: externalScreen)
    #expect(externalFrame.midX == externalScreen.midX)
    #expect(externalFrame.maxY == topCentreRect.minY - AccessibilityPasteHint.topMargin)

    // 3. Secondary display positioned to the left of primary (negative X coordinates).
    let leftScreen = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
    let leftNotchRect = CGRect(x: -1060, y: 1056, width: 200, height: 24)
    let leftFrame = AccessibilityPasteHint.frame(underNotch: leftNotchRect, within: leftScreen)
    #expect(leftFrame.midX == leftScreen.midX)
    #expect(leftFrame.minX >= leftScreen.minX + AccessibilityPasteHint.horizontalInset)
    #expect(leftFrame.maxX <= leftScreen.maxX - AccessibilityPasteHint.horizontalInset)

    // 4. Clamping when notch is near the left or right edge of a screen.
    let edgeNotch = CGRect(x: 10, y: 900, width: 80, height: 24)
    let clampedLeft = AccessibilityPasteHint.frame(underNotch: edgeNotch, within: notchedScreen)
    #expect(clampedLeft.minX == notchedScreen.minX + AccessibilityPasteHint.horizontalInset)
  }

  @Test("PasteDecision pairs copy-only fallback with the exact hint text and never posts Command-V without grant")
  func pasteDecisionProducesHintOnlyWhenAccessibilityMissing() {
    var trusted = false
    let decision = PasteDecision { trusted }

    let deniedNormal = decision.resolve(mode: .normal)
    #expect(deniedNormal == .copyOnlyWithHint(AccessibilityPasteHint.message))
    #expect(deniedNormal.shouldPostCommandV == false)
    #expect(deniedNormal.hint == AccessibilityPasteHint.message)

    let deniedPlain = decision.resolve(mode: .plainText)
    #expect(deniedPlain == .copyOnlyWithHint(AccessibilityPasteHint.message))
    #expect(deniedPlain.shouldPostCommandV == false)

    let explicitCopy = decision.resolve(mode: .copyOnly)
    #expect(explicitCopy == .copyOnly)
    #expect(explicitCopy.shouldPostCommandV == false)
    #expect(explicitCopy.hint == nil)

    // Granting Accessibility resumes posting ⌘V with no hint and no relaunch.
    trusted = true
    let grantedNormal = decision.resolve(mode: .normal)
    #expect(grantedNormal == .postCommandV)
    #expect(grantedNormal.shouldPostCommandV == true)
    #expect(grantedNormal.hint == nil)
  }
}
