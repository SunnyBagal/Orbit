import AcceptanceChecks
import CoreGraphics
import DriverCore
import Foundation
import Testing

@Suite("Slice 3 driver parts")
struct Slice3CoreTests {
  @Test("Status-menu titles map to fixed entries; the paused line by its prefix; anything else is other")
  func statusTitles() {
    #expect(StatusMenuTitles.entry("Settings…") == .settings && StatusMenuTitles.entry("Quit Orbit") == .quit)
    #expect(StatusMenuTitles.entry("Quit Soltro") == .quit)
    #expect(StatusMenuTitles.entry("Clear History…") == .clearHistory && StatusMenuTitles.entry("Clear All…") == .clearAll)
    #expect(StatusMenuTitles.entry("Pause Capture") == .pauseCapture && StatusMenuTitles.entry("Resume Capture") == .resumeCapture)
    #expect(StatusMenuTitles.entry("Until Resumed") == .pauseUntilResumed && StatusMenuTitles.entry("1 Hour") == .pauseOneHour)
    #expect(StatusMenuTitles.entry("Paused (14:59)") == .pausedStatus && StatusMenuTitles.entry("Ignore Next Copy") == .ignoreNextCopy)
    #expect(StatusMenuTitles.entry("Something else") == .other && StatusMenuTitles.entry(nil) == .other)
  }

  @Test("Settings labels map to tabs and to the six settings A025 changes, and nothing else")
  func settingsLabels() {
    #expect(SettingsLabels.tab("Filters") == .filters && SettingsLabels.tab("Other") == nil)
    #expect(SettingsLabels.control("Hover dwell (ms)") == .hoverDwell && SettingsLabels.control("Regular expression") == .regexRules)
    #expect(SettingsLabels.control("Clear all history when quitting") == nil, "A025 never finds the clear-on-quit toggle")
    #expect(SettingsLabels.control("Unpinned items to keep") == nil && SettingsLabels.control("App bundle identifier") == nil)
    let mapped = ["Paste as plain text by default", "Open on hover on displays with a notch",
                  "Open on hover on displays without a notch", "Hover dwell (ms)", "Pasteboard type", "Regular expression"]
      .compactMap(SettingsLabels.control)
    #expect(Set(mapped) == Set(PersistedSetting.changed))
    #expect(SettingsLabels.tab(for: .ignoredTypes) == .filters && SettingsLabels.tab(for: .hoverDwell) == .general)
  }

  @Test("Saved settings: defaults when never saved, nil when undecodable, one entry tested at a time")
  func savedSettings() throws {
    #expect(SavedSettings.decode(nil)?.isEmpty == true)
    #expect(SavedSettings.decode(Data("junk".utf8)) == nil)
    let data = try PropertyListSerialization.data(fromPropertyList: [
      "plainTextDefault": true, "hoverDwellMilliseconds": 350, "regexRules": ["orbitacceptancetagrx"], "clearOnQuit": false,
    ], format: .binary, options: 0)
    let settings = try #require(SavedSettings.decode(data))
    #expect(SavedSettings.value(.plainTextDefault, settings: settings, separate: nil, entry: nil) == .bool(true))
    #expect(SavedSettings.value(.hoverDwell, settings: settings, separate: nil, entry: nil) == .int(350))
    #expect(SavedSettings.value(.regexRules, settings: settings, separate: nil, entry: "orbitacceptancetagrx") == .listContains(true))
    #expect(SavedSettings.value(.ignoredTypes, settings: settings, separate: nil, entry: "com.agilebits.onepassword")
      == .listContains(true), "a list never saved holds Orbit's defaults")
    #expect(SavedSettings.value(.openOnHoverNotched, settings: [:], separate: nil, entry: nil) == .bool(true))
    #expect(SavedSettings.value(.openOnHoverUnnotched, settings: [:], separate: false as NSNumber, entry: nil) == .bool(false))
    #expect(SavedSettings.value(.clearOnQuit, settings: settings, separate: nil, entry: nil) == nil)
    #expect(!SavedSettings.clearOnQuit(settings) && SavedSettings.dwell([:]) == 200)
  }

  @Test("Two snapshots differ only in the setting that changed")
  func sameSetting() {
    let a: [String: Any] = ["historyLimit": 1_000, "ignoredApps": ["com.apple.Passwords"], "plainTextDefault": false]
    var b = a
    b["plainTextDefault"] = true
    #expect(SavedSettings.same(.historyLimit, a, b, separateA: nil, separateB: nil))
    #expect(SavedSettings.same(.ignoredApps, a, b, separateA: nil, separateB: nil))
    #expect(!SavedSettings.same(.plainTextDefault, a, b, separateA: nil, separateB: nil))
    #expect(!SavedSettings.same(.hotkey, a, a, separateA: "x" as NSString, separateB: nil))
    #expect(SavedSettings.same(.openOnHoverNotched, a, b, separateA: true as NSNumber, separateB: true as NSNumber))
  }

  @Test("Marked copies are over the inline limit, carry their marker types, and name their blob by SHA-256")
  func markedCopies() {
    let text = MarkedCopies.text(runTag: "tag2", label: "S3 skip-A!", containing: nil)
    #expect(text.utf8.count == MarkedCopies.length && text.utf8.count > 4_096)
    #expect(text.hasPrefix("orbit-acceptance tag2-s3skipa x"))
    #expect(MarkedCopies.text(runTag: "tag2", label: "hit", containing: "orbitacceptancetag2rx").contains(" orbitacceptancetag2rx "))
    #expect(MarkedCopies.extraTypes(.none).isEmpty)
    #expect(MarkedCopies.extraTypes(.concealed).map(\.type) == ["org.nspasteboard.ConcealedType"])
    #expect(MarkedCopies.extraTypes(.sourceApp("com.apple.Passwords")).map(\.data) == [Data("com.apple.Passwords".utf8)])
    #expect(MarkedCopies.blobName(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    #expect(MarkedCopies.filterEntry(runTag: "tag2", setting: .regexRules) == "orbitacceptancetag2rx")
    #expect(MarkedCopies.filterEntry(runTag: "tag2", setting: .ignoredTypes) == "org.orbitacceptance.tag2")
  }

  @Test("Paused marks are Orbit's 68×18 status-level windows")
  func pausedMarks() {
    let windows = [WindowInfo(number: 1, layer: 25, bounds: CGRect(x: 686, y: 40, width: 68, height: 18)),
                   WindowInfo(number: 2, layer: 0, bounds: CGRect(x: 0, y: 0, width: 68, height: 18)),
                   WindowInfo(number: 3, layer: 25, bounds: CGRect(x: 0, y: 0, width: 440, height: 360))]
    #expect(OrbitMarks.pausedMarks(in: windows, statusLayer: 25) == [windows[0].bounds])
  }

  @Test("Relative luminance follows WCAG: black 0, white 1, mid grey about 0.216")
  func luminance() {
    #expect(Luminance.relative(r: 0, g: 0, b: 0) == 0 && abs(Luminance.relative(r: 255, g: 255, b: 255) - 1) < 1e-9)
    #expect(abs(Luminance.relative(r: 128, g: 128, b: 128) - 0.2158) < 0.001)
    // A 2×2 buffer: white, black / white, white. The top-left pixel is first in memory.
    let rgba: [UInt8] = [255, 255, 255, 255, 0, 0, 0, 255, 255, 255, 255, 255, 255, 255, 255, 255]
    #expect(Luminance.values(rgba: rgba, width: 2, height: 2, in: CGRect(x: 1, y: 0, width: 1, height: 1)) == [0])
    #expect(Luminance.values(rgba: rgba, width: 2, height: 2, in: CGRect(x: 5, y: 5, width: 2, height: 2)).isEmpty)
    #expect(Luminance.percentile([0.5, 0.1, 0.9, 0.3, 0.7], 0) == 0.1 && Luminance.percentile([], 0.5) == nil)
    #expect(Luminance.backgroundStrip(panelSize: CGSize(width: 440, height: 360)) == CGRect(x: 88, y: 3, width: 264, height: 6))
  }

  @Test("A tile shows the placeholder while a small image view sits in it, the thumbnail when only the full one does")
  func tileImages() {
    let tile = CGRect(x: 100, y: 100, width: 133, height: 133)
    let thumbnailView = tile.insetBy(dx: 4, dy: 4)
    let placeholder = CGRect(x: 156, y: 156, width: 22, height: 20)
    #expect(TileImages.state(imageFrames: [thumbnailView, placeholder], tile: tile) == .placeholder)
    #expect(TileImages.state(imageFrames: [thumbnailView], tile: tile) == .thumbnail)
    #expect(TileImages.state(imageFrames: [CGRect(x: 400, y: 400, width: 125, height: 125)], tile: tile) == nil)
    #expect(TileImages.tileCount(imageFrames: [thumbnailView, placeholder, thumbnailView]) == 2)
  }
}
