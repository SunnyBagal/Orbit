import AcceptanceChecks
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import DriverCore

/// Orbit's saved settings as A025 found them: the raw `OrbitSettings` value and the
/// preferences kept beside it. Held in memory to put back exactly; never printed or stored.
struct SavedSettingsState {
  /// The raw `OrbitSettings` property list, or nil when Orbit never saved one.
  let settings: Data?
  /// The hover and hotkey preferences, by key; a missing key was never saved.
  let separate: [String: AnyObject]

  static let separateKeys = [
    OrbitPreferences.openOnHoverKey(notchScreens: true), OrbitPreferences.openOnHoverKey(notchScreens: false),
    SavedSettings.hotkeyKey,
  ]
  /// The keys A025 may write back: only those of the settings it changes.
  static let restoredKeys = [
    OrbitPreferences.settingsKey, OrbitPreferences.openOnHoverKey(notchScreens: true),
    OrbitPreferences.openOnHoverKey(notchScreens: false),
  ]

  var decoded: [String: Any]? { SavedSettings.decode(settings) }
}

/// A025 against the installed app: changes go through Orbit's Settings window; the put-back
/// writes the saved values while Orbit is quit, then launches it again.
extension Session {
  private func currentSettingsState() -> SavedSettingsState? {
    let raw = orbitSavedPreference(OrbitPreferences.settingsKey)
    if raw != nil && !(raw is Data) { return nil }
    var separate: [String: AnyObject] = [:]
    for key in SavedSettingsState.separateKeys {
      if let value = orbitSavedPreference(key) { separate[key] = value }
    }
    return SavedSettingsState(settings: raw as? Data, separate: separate)
  }

  /// Opens the Settings window if needed and returns it.
  private func settingsWindow() throws -> AXUIElement {
    if let window = OrbitMenus.settingsWindow(orbit.processIdentifier) { return window }
    try chooseStatusMenu([.settings])
    var window: AXUIElement?
    guard wait(2.0, until: { window = OrbitMenus.settingsWindow(orbit.processIdentifier); return window != nil }),
          let window else { throw DriverError("Orbit's Settings window did not open") }
    runLoopPause(0.3)
    return window
  }

  private func settingsControl(_ setting: PersistedSetting) throws -> AXUIElement {
    let window = try settingsWindow()
    guard OrbitMenus.selectTab(SettingsLabels.tab(for: setting), in: window) else {
      throw DriverError("the Settings tab for \(setting.rawValue) was not found")
    }
    runLoopPause(0.3)
    guard let control = OrbitMenus.control(setting, in: window) else {
      throw DriverError("the Settings control for \(setting.rawValue) was not found")
    }
    return control
  }

  func settingsSnapshot() -> SettingsSnapshot? {
    // Opening the window lets Orbit settle what it refreshes then (launch at login), so the
    // snapshot and later reads compare like with like.
    if !settingsWindowOpen(), (try? settingsWindow()) != nil { try? closeSettingsWindow() }
    guard let state = currentSettingsState(), state.decoded != nil else { return nil }
    let token = settingsSnapshots.count + 1
    settingsSnapshots[token] = state
    return SettingsSnapshot(token: token)
  }

  func savedSetting(_ setting: PersistedSetting, entry: String?) -> SettingValue? {
    guard let settings = decodedOrbitSettings() else { return nil }
    let separate = SavedSettings.separateKey(for: setting).flatMap { orbitSavedPreference($0) }
    return SavedSettings.value(setting, settings: settings, separate: separate, entry: entry)
  }

  func shownSetting(_ setting: PersistedSetting) throws -> SettingValue? {
    guard !setting.isList else { return nil }
    let control = try settingsControl(setting)
    if SettingsLabels.isToggle(setting) { return OrbitMenus.boolValue(control).map { .bool($0) } }
    return OrbitMenus.intValue(control).map { .int($0) }
  }

  func changeSetting(_ setting: PersistedSetting, to value: SettingValue, entry: String?) throws {
    guard PersistedSetting.changed.contains(setting) else {
      throw DriverError("the driver changes only settings it can put back exactly")
    }
    let control = try settingsControl(setting)
    let pid = orbit.processIdentifier
    // These keys go to Orbit's key window. Over open history panels Return would paste.
    guard panelFrames() == nil else { throw DriverError("the history panels were open, so no setting was changed") }
    switch value {
    case .bool(let on):
      guard SettingsLabels.isToggle(setting) else { throw DriverError("\(setting.rawValue) is not a toggle") }
      if OrbitMenus.boolValue(control) != on, !OrbitMenus.press(control) {
        throw DriverError("the \(setting.rawValue) toggle could not be pressed")
      }
    case .int(let number):
      guard setting == .hoverDwell, (50...2_000).contains(number) else { throw DriverError("only the dwell takes a number") }
      // Typing happens only once the field is confirmed to have focus.
      guard OrbitMenus.focus(control) else { throw DriverError("the dwell field did not take focus") }
      try Input.key(kVK_ANSI_A, flags: .maskCommand, to: pid)
      try Input.type(String(number), to: pid)
      try confirmSetting(control, pid)
    case .listContains(true):
      guard setting.isList, let entry, entry == syntheticEntry(for: setting) else {
        throw DriverError("only the driver's synthetic entry is added to a list")
      }
      guard OrbitMenus.focus(control) else { throw DriverError("the \(setting.rawValue) field did not take focus") }
      try Input.type(entry, to: pid)
      try confirmSetting(control, pid)
    case .listContains(false):
      throw DriverError("the driver never removes list entries through the window")
    }
    runLoopPause(0.3)
  }

  /// Return in a Settings field, only while that field still has the focus and no history panel is open.
  private func confirmSetting(_ field: AXUIElement, _ pid: pid_t) throws {
    guard panelFrames() == nil, OrbitMenus.focus(field) else { throw DriverError("the Settings field lost the focus") }
    try Input.key(kVK_Return, to: pid)
  }

  func syntheticEntry(for setting: PersistedSetting) -> String {
    MarkedCopies.filterEntry(runTag: tokens.runTag, setting: setting)
  }

  func settingUnchanged(_ setting: PersistedSetting, since snapshot: SettingsSnapshot) -> Bool? {
    guard let then = settingsSnapshots[snapshot.token], let thenSettings = then.decoded,
          let now = currentSettingsState(), let nowSettings = now.decoded else { return nil }
    let key = SavedSettings.separateKey(for: setting)
    return SavedSettings.same(setting, thenSettings, nowSettings, separateA: key.flatMap { then.separate[$0] },
                              separateB: key.flatMap { now.separate[$0] })
  }

  /// Quits Orbit, writes back the snapshot's values of the keys A025 changes (or removes a key
  /// that wasn't saved), and launches Orbit again. Nothing is written while Orbit runs.
  func restoreSettings(_ snapshot: SettingsSnapshot, changed: [PersistedSetting]) throws -> [PersistedSetting: Bool] {
    guard let saved = settingsSnapshots[snapshot.token], let savedSettings = saved.decoded else {
      throw DriverError("the settings snapshot is missing")
    }
    if settingsWindowOpen() { try? closeSettingsWindow() }
    guard try quitThroughMenu(), orbit.isTerminated,
          NSRunningApplication.runningApplications(withBundleIdentifier: OrbitPreferences.domain).isEmpty else {
      settingsReport = restoreLines(changed, restored: [:], saved: savedSettings, separate: saved.separate)
      throw DriverError("Orbit did not quit, so its settings were not put back")
    }
    let domain = OrbitPreferences.domain as CFString
    for key in SavedSettingsState.restoredKeys {
      let value: CFPropertyList? = key == OrbitPreferences.settingsKey ? saved.settings as CFData? : saved.separate[key]
      CFPreferencesSetAppValue(key as CFString, value, domain)
    }
    CFPreferencesAppSynchronize(domain)
    try relaunchOrbit()

    var report: [PersistedSetting: Bool] = [:]
    if let now = currentSettingsState(), let nowSettings = now.decoded {
      for setting in changed {
        let key = SavedSettings.separateKey(for: setting)
        report[setting] = SavedSettings.same(setting, savedSettings, nowSettings, separateA: key.flatMap { saved.separate[$0] },
                                             separateB: key.flatMap { now.separate[$0] })
      }
    }
    settingsReport = restoreLines(changed, restored: report, saved: savedSettings, separate: saved.separate)
    return report
  }

  /// Summary lines: each changed setting restored, or what to set back by hand. Values shown
  /// are Orbit's own settings (on/off, a dwell) or the driver's synthetic entries.
  private func restoreLines(_ changed: [PersistedSetting], restored: [PersistedSetting: Bool],
                            saved: [String: Any], separate: [String: AnyObject]) -> [String] {
    changed.map { setting in
      if restored[setting] == true { return "A025 setting restored: \(setting.rawValue)" }
      let hint: String
      switch setting {
      case .plainTextDefault:
        hint = "set \"Paste as plain text by default\" " + (SavedSettings.bool("plainTextDefault", in: saved, default: false) ? "on" : "off")
      case .openOnHoverNotched, .openOnHoverUnnotched:
        let key = SavedSettings.separateKey(for: setting) ?? ""
        let fallback = setting == .openOnHoverNotched
        let on = (separate[key] as? Bool) ?? fallback
        hint = "set \"Open on hover on displays \(setting == .openOnHoverNotched ? "with" : "without") a notch\" " + (on ? "on" : "off")
      case .hoverDwell: hint = "set \"Hover dwell (ms)\" to \(SavedSettings.dwell(saved))"
      case .ignoredTypes: hint = "remove \(syntheticEntry(for: setting)) from Ignored pasteboard types"
      case .regexRules: hint = "remove \(syntheticEntry(for: setting)) from Regex rules"
      default: hint = "check it in Orbit's Settings"
      }
      return "A025 setting NOT restored: \(setting.rawValue). In Orbit's Settings, \(hint)."
    }
  }
}
