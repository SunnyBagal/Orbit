import AcceptanceChecks
import CoreGraphics
import DriverCore
import Testing

@Suite("Slice 2 driver parts")
struct Slice2CoreTests {
  static let status = 25
  static let images = WindowInfo(number: 1, layer: status, bounds: CGRect(x: 216, y: 37, width: 440, height: 360))
  static let text = WindowInfo(number: 2, layer: status, bounds: CGRect(x: 856, y: 37, width: 440, height: 360))
  static let hoverWindow = WindowInfo(number: 3, layer: status, bounds: CGRect(x: 656, y: 0, width: 200, height: 397))

  static func pill(width: CGFloat) -> WindowInfo {
    WindowInfo(number: 4, layer: status, bounds: CGRect(x: 756 - width / 2, y: 45, width: width, height: 30))
  }

  @Test("Panel state: closed, hover (magnifier pill), keyboard (wide pill), or unknown without a pill")
  func panelState() {
    #expect(OrbitWindows.panels(in: [Self.hoverWindow], statusLayer: Self.status).state == .closed)
    let hover = OrbitWindows.panels(in: [Self.images, Self.text, Self.hoverWindow, Self.pill(width: 30)],
                                    statusLayer: Self.status)
    #expect(hover.state == .hover && hover.images == Self.images.bounds && hover.text == Self.text.bounds)
    #expect(OrbitWindows.panels(in: [Self.images, Self.text, Self.pill(width: 184)], statusLayer: Self.status).state
      == .keyboard)
    #expect(OrbitWindows.panels(in: [Self.images, Self.text, Self.hoverWindow], statusLayer: Self.status).state
      == .openUnknownMode)
  }

  @Test("Preview and newly appeared windows are told apart by frame")
  func otherWindows() {
    let preview = WindowInfo(number: 5, layer: 0, bounds: CGRect(x: 546, y: 83, width: 420, height: 320))
    #expect(OrbitWindows.previewOpen(in: [Self.images, preview]) && !OrbitWindows.previewOpen(in: [Self.images]))
    let hint = WindowInfo(number: 6, layer: Self.status, bounds: CGRect(x: 656, y: 45, width: 200, height: 30))
    let appeared = OrbitWindows.appeared([Self.images, Self.text, preview, hint], since: [1, 2], statusLayer: Self.status)
    #expect(appeared == [hint])
  }

  @Test("Menu labels map to fixed entries; anything else is other")
  func menuTitles() {
    #expect(["Paste", "Paste as Plain Text", "Pin", "Unpin", "Preview", "Delete"].map(MenuTitles.entry)
      == [.paste, .pastePlainText, .pin, .unpin, .preview, .delete])
    #expect(MenuTitles.entry("Copy") == .other && MenuTitles.entry(nil) == .other)
  }

  @Test("Orbit's settings keys and the dwell")
  func preferences() {
    #expect(OrbitPreferences.openOnHoverKey(notchScreens: true) == "OrbitOpenOnHoverNotched")
    #expect(OrbitPreferences.openOnHoverKey(notchScreens: false) == "OrbitOpenOnHoverUnnotched")
    #expect(OrbitPreferences.dwellMs(fromSettings: ["hoverDwellMilliseconds": 350, "historyLimit": 1000]) == 350)
    #expect(OrbitPreferences.dwellMs(fromSettings: nil) == nil)
  }

  @Test("--accessibility-denied marks an A020 owner run")
  func deniedOption() throws {
    #expect(try Options.parse(["--out", "r", "--only", "A020", "--accessibility-denied"]).accessibilityDenied)
    #expect(!(try Options.parse(["--out", "r"]).accessibilityDenied))
  }

  @Test("Slice 2's store queries are listed and read pin order and per-panel history")
  func storeQueries() {
    #expect(StoreQueries.all.contains(StoreQueries.unpinnedInPanel) && StoreQueries.all.contains(StoreQueries.pinsInPanel))
    #expect(StoreQueries.pinsInPanel.hasSuffix("ORDER BY pinOrder"))
  }
}
