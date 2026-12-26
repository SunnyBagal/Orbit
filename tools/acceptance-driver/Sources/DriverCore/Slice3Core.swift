import AcceptanceChecks
import CoreGraphics
import CryptoKit
import Foundation

/// Status-menu titles → entries. Compared with Orbit's fixed labels (`OrbitApp.swift`,
/// `CaptureControls.swift`, `ClearHistoryCommand.swift`) and dropped; anything else is `.other`.
public enum StatusMenuTitles {
  public static func entry(_ title: String?) -> StatusMenuEntry {
    guard let title else { return .other }
    if title.hasPrefix("Paused (") { return .pausedStatus }  // "Paused (Until Resumed)", "Paused (14:59)"
    switch title {
    case "Settings…", "Settings...": return .settings
    case "Open on Hover": return .openOnHover
    case "Pause Capture": return .pauseCapture
    case "Resume Capture": return .resumeCapture
    case "Ignore Next Copy": return .ignoreNextCopy
    case "Clear History…", "Clear History...": return .clearHistory
    case "Clear All…", "Clear All...": return .clearAll
    case "Quit Soltro", "Quit Orbit": return .quit
    case "Until Resumed": return .pauseUntilResumed
    case "15 Minutes": return .pauseFifteenMinutes
    case "1 Hour": return .pauseOneHour
    default: return .other
    }
  }
}

/// Orbit's Settings window: tabs and the controls A025 drives, by their fixed labels
/// (`SettingsWindow.swift`). Labels are compared here and dropped.
public enum SettingsLabels {
  public enum Tab: Sendable, Equatable { case general, history, filters }

  public static func tab(_ label: String?) -> Tab? {
    switch label {
    case "General": .general
    case "History": .history
    case "Filters": .filters
    default: nil
    }
  }

  /// The setting a toggle or text field stands for, or nil.
  public static func control(_ label: String?) -> PersistedSetting? {
    switch label {
    case "Paste as plain text by default": .plainTextDefault
    case "Open on hover on displays with a notch": .openOnHoverNotched
    case "Open on hover on displays without a notch": .openOnHoverUnnotched
    case "Hover dwell (ms)": .hoverDwell
    case "Pasteboard type": .ignoredTypes
    case "Regular expression": .regexRules
    default: nil
    }
  }

  public static func tab(for setting: PersistedSetting) -> Tab {
    setting.isList ? .filters : .general
  }

  /// Orbit's toggles are `NSSwitch`es: to Accessibility a button with the subrole AXSwitch, or a checkbox.
  public static func hasRole(of setting: PersistedSetting, role: String, subrole: String?) -> Bool {
    guard isToggle(setting) else { return role == "AXTextField" }
    return role == "AXCheckBox" || role == "AXButton" && subrole == "AXSwitch"
  }

  /// A toggle stands for these; the rest are text fields.
  public static func isToggle(_ setting: PersistedSetting) -> Bool {
    [.plainTextDefault, .openOnHoverNotched, .openOnHoverUnnotched].contains(setting)
  }
}

/// Orbit's saved settings. `OrbitSettings` is a property list of `AppSettings.Values`
/// (`App/Sources/AppSettings.swift`); a missing key means Orbit's default. Answers about one
/// setting at a time; list contents are only tested for one entry, never returned.
public enum SavedSettings {
  public static let hotkeyKey = "KeyboardShortcuts_OrbitOpenHistory"  // `Hotkey.name` (App/Sources/Hotkey.swift)

  /// ClipCore's defaults (`Packages/ClipCore/Sources/ClipCore/Model.swift`, `Settings`).
  public static let defaultIgnoredApps = ["com.apple.Passwords", "com.apple.keychainaccess"]
  public static let defaultIgnoredTypes = ["Pasteboard generator type", "com.agilebits.onepassword", "com.typeit4me.clipping",
                                           "de.petermaurer.TransientPasteboardType", "net.antelle.keeweb"]

  /// The decoded settings: an empty dictionary when Orbit never saved any (all defaults),
  /// nil when the saved value can't be decoded.
  public static func decode(_ saved: Data?) -> [String: Any]? {
    guard let saved else { return [:] }
    return (try? PropertyListSerialization.propertyList(from: saved, format: nil)) as? [String: Any]
  }

  public static func bool(_ key: String, in settings: [String: Any], default fallback: Bool) -> Bool {
    settings[key] as? Bool ?? fallback
  }

  public static func list(_ key: String, in settings: [String: Any]) -> [String] {
    if let list = settings[key] as? [String] { return list }
    switch key {
    case "ignoredApps": return defaultIgnoredApps
    case "ignoredTypes": return defaultIgnoredTypes
    default: return []
    }
  }

  public static func clearOnQuit(_ settings: [String: Any]) -> Bool { bool("clearOnQuit", in: settings, default: false) }
  public static func dwell(_ settings: [String: Any]) -> Int { settings["hoverDwellMilliseconds"] as? Int ?? 200 }

  /// The keys in `OrbitSettings` each setting lives under (hover and hotkey live elsewhere).
  public static func keys(for setting: PersistedSetting) -> [String] {
    switch setting {
    case .plainTextDefault: ["plainTextDefault"]
    case .hoverDwell: ["hoverDwellMilliseconds"]
    case .ignoredTypes: ["ignoredTypes"]
    case .regexRules: ["regexRules"]
    case .launchAtLogin: ["launchAtLogin"]
    case .historyLimit: ["historyLimit"]
    case .diskBudget: ["diskBudgetMB"]
    case .ageLimit: ["expireAfterDays"]
    case .clearOnQuit: ["clearOnQuit"]
    case .excludeFromBackup: ["excludeFromBackup"]
    case .ignoredApps: ["ignoredApps"]
    case .ignoreAllExceptListed: ["ignoreAllAppsExceptListed"]
    case .openOnHoverNotched, .openOnHoverUnnotched, .hotkey: []
    }
  }

  /// The preference key outside `OrbitSettings`, if the setting has one.
  public static func separateKey(for setting: PersistedSetting) -> String? {
    switch setting {
    case .openOnHoverNotched: OrbitPreferences.openOnHoverKey(notchScreens: true)
    case .openOnHoverUnnotched: OrbitPreferences.openOnHoverKey(notchScreens: false)
    case .hotkey: hotkeyKey
    default: nil
    }
  }

  /// One setting's saved value. Hover: a missing key is Orbit's default (on for notch
  /// screens, off otherwise; `HoverPreferences`).
  public static func value(_ setting: PersistedSetting, settings: [String: Any], separate: Any?, entry: String?) -> SettingValue? {
    switch setting {
    case .plainTextDefault: return .bool(bool("plainTextDefault", in: settings, default: false))
    case .openOnHoverNotched: return .bool(separate as? Bool ?? true)
    case .openOnHoverUnnotched: return .bool(separate as? Bool ?? false)
    case .hoverDwell: return .int(dwell(settings))
    case .ignoredTypes, .regexRules:
      guard let entry, let key = keys(for: setting).first else { return nil }
      return .listContains(list(key, in: settings).contains(entry))
    default: return nil
    }
  }

  /// Whether a setting's saved state is the same in two decoded snapshots (in memory only).
  public static func same(_ setting: PersistedSetting, _ a: [String: Any], _ b: [String: Any],
                          separateA: Any?, separateB: Any?) -> Bool {
    if separateKey(for: setting) != nil { return equal(separateA, separateB) }
    return keys(for: setting).allSatisfy { equal(a[$0], b[$0]) }
  }

  public static func equal(_ a: Any?, _ b: Any?) -> Bool {
    switch (a, b) {
    case (nil, nil): true
    case (let a?, let b?): (a as AnyObject).isEqual(b as AnyObject)
    default: false
    }
  }
}

/// A023's synthetic copies: their text, the pasteboard types they carry, and the blob name
/// Orbit would give them.
public enum MarkedCopies {
  /// Longer than Orbit's 4 KB inline limit (`BlobStore.inlineLimit`), so a stored copy is a blob.
  public static let length = 4_600

  /// `orbit-acceptance <key> [<extra> ]xxx…`, `length` bytes, ASCII.
  public static func text(runTag: String, label: String, containing extra: String?) -> String {
    let key = TokenFactory.searchKey(runTag: runTag, label: TokenFactory.safeLabel(label))
    let head = "\(TokenFactory.prefix) \(key) " + (extra.map { "\($0) " } ?? "")
    return head + String(repeating: "x", count: max(length - head.count, 1))
  }

  /// The extra types for a marking, each with its data, beside the plain text.
  public static func extraTypes(_ marking: CopyMarking) -> [(type: String, data: Data)] {
    switch marking {
    case .none, .containing: []
    case .concealed: [(CopyMarking.concealedType, Data())]
    case .transient: [(CopyMarking.transientType, Data())]
    case .autoGenerated: [(CopyMarking.autoGeneratedType, Data())]
    case .ignoredType(let type): [(type, Data("1".utf8))]
    case .sourceApp(let app): [(CopyMarking.sourceType, Data(app.utf8))]
    }
  }

  public static func extra(_ marking: CopyMarking) -> String? {
    if case .containing(let text) = marking { return text }
    return nil
  }

  /// The name Orbit's blob store gives these bytes: lowercase hex SHA-256 (`BlobStore.stage`).
  public static func blobName(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }

  /// LIKE and FTS patterns for the copy's marker (the search key, no `%` or `_`).
  public static func likePattern(_ key: String) -> String { "%\(key)%" }
  public static func ftsPhrase(_ key: String) -> String { "\"\(key)\"" }

  /// A synthetic entry no real copy has: lowercase letters and digits (also a literal regex).
  public static func filterEntry(runTag: String, setting: PersistedSetting) -> String {
    setting == .regexRules ? "orbitacceptance\(runTag)rx" : "org.orbitacceptance.\(runTag)"
  }
}

/// Paused marks and alerts among Orbit's windows (frames and layers only).
public enum OrbitMarks {
  /// The paused mark: a 68×18 pt status-level window under the notch (`CaptureControls`).
  public static func pausedMarks(in windows: [WindowInfo], statusLayer: Int) -> [CGRect] {
    windows.filter { $0.layer == statusLayer && abs($0.bounds.width - 68) <= 2 && abs($0.bounds.height - 18) <= 2 }
      .map(\.bounds)
  }

  /// Whether a window is a question Orbit asks (an alert): Accessibility calls it a dialog, or modal. Not a "system
  /// dialog": every panel that doesn't activate Orbit is one, the hover window over the notch included, and that one never closes.
  public static func isQuestion(subrole: String?, modal: Bool?) -> Bool {
    subrole == "AXDialog" || modal == true
  }
}

/// Relative luminance from rendered sRGB pixels (WCAG 2.x), and where A026 samples.
public enum Luminance {
  public static func linear(_ channel: UInt8) -> Double {
    let c = Double(channel) / 255
    return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
  }

  public static func relative(r: UInt8, g: UInt8, b: UInt8) -> Double {
    0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
  }

  /// Luminances of the pixels in `rect` (pixel coordinates, top-left origin) of an RGBA8 buffer.
  public static func values(rgba: [UInt8], width: Int, height: Int, in rect: CGRect) -> [Double] {
    let area = rect.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
    guard !area.isNull, area.width >= 1, area.height >= 1 else { return [] }
    var result: [Double] = []
    result.reserveCapacity(Int(area.width * area.height))
    for y in Int(area.minY)..<Int(area.maxY) {
      for x in Int(area.minX)..<Int(area.maxX) {
        let offset = (y * width + x) * 4
        result.append(relative(r: rgba[offset], g: rgba[offset + 1], b: rgba[offset + 2]))
      }
    }
    return result
  }

  /// The value below which `fraction` of `values` lie (nearest rank), or nil when empty.
  public static func percentile(_ values: [Double], _ fraction: Double) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let rank = Int((fraction * Double(sorted.count - 1)).rounded())
    return sorted[min(max(rank, 0), sorted.count - 1)]
  }

  /// A panel's background strip: the 12 pt inset above the first row or tile, away from the
  /// rounded corners (window-local points).
  public static func backgroundStrip(panelSize: CGSize) -> CGRect {
    CGRect(x: panelSize.width * 0.2, y: 3, width: panelSize.width * 0.6, height: 6)
  }

  /// The worst-case background over the grain: the 2nd-percentile luminance.
  public static let backgroundPercentile = 0.02
}

/// The image tile's state from its views' frames: Orbit's placeholder is a small symbol
/// centred in the tile; the thumbnail view fills it (`ImageGridItem`).
public enum TileImages {
  public static func state(imageFrames: [CGRect], tile: CGRect) -> TileImage? {
    let inside = imageFrames.filter { tile.insetBy(dx: -1, dy: -1).contains($0.center) }
    if inside.contains(where: { $0.width < tile.width * 0.6 }) { return .placeholder }
    if inside.contains(where: { $0.width >= tile.width * 0.6 }) { return .thumbnail }
    return nil
  }

  /// Image views at least this wide are thumbnails (one per tile); smaller ones are placeholders.
  public static func tileCount(imageFrames: [CGRect], minimumSide: CGFloat = 40) -> Int {
    imageFrames.filter { $0.width >= minimumSide && $0.height >= minimumSide }.count
  }
}
