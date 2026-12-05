import Foundation

/// Slice 3: settings persist across a relaunch (A025).
extension Slice3 {
  /// The settings A025 can't change safely, named in the `skipped` reason.
  static let keptUnchangedReason = "hotkey, launch at login, history and disk limits, age limit, clear on quit, "
    + "Time Machine exclusion and ignored apps were not changed (they can't be put back safely from outside), "
    + "only checked to survive the relaunch unchanged"

  /// The value A025 changes `current` to: the other state of a toggle, a dwell 10 ms away
  /// (inside Orbit's 50–2000 ms range), or the list holding the synthetic entry.
  static func changedValue(from current: SettingValue) -> SettingValue? {
    switch current {
    case .bool(let value): .bool(!value)
    case .int(let value): .int(value + 10 <= 2_000 ? value + 10 : value - 10)
    case .listContains(let holds): holds ? nil : .listContains(true)
    }
  }

  // MARK: - A025 (Settings (v1)): settings persist across a relaunch.

  /// Changes the harmless settings through Orbit's Settings window (each toggle, the hover
  /// dwell, a synthetic ignored type and a synthetic regex rule), checks Orbit saved them,
  /// quits and relaunches Orbit, and checks that each still holds, in the saved settings,
  /// in the window and (for the two lists) in what Orbit captures. Every other setting must
  /// come back unchanged. Then it puts the saved settings back exactly and reports each one
  /// as restored or not. It never quits Orbit while "Clear all history when quitting" is on.
  @MainActor
  static func a025(_ h: any Slice3Harness) throws -> CheckResult {
    let started = h.clock
    guard h.savedClearOnQuit() == false else {
      return .skipped("A025", "\"Clear all history when quitting\" is on or unreadable, so relaunching Orbit would erase the history")
    }
    guard let snapshot = h.settingsSnapshot() else {
      return .skipped("A025", "Orbit's saved settings can't be read, so they couldn't be put back exactly")
    }
    var tally = Tally()
    var notRun = [keptUnchangedReason]

    var targets: [(setting: PersistedSetting, value: SettingValue, entry: String?)] = []
    for setting in PersistedSetting.changed {
      let entry = setting.isList ? h.syntheticEntry(for: setting) : nil
      guard let current = h.savedSetting(setting, entry: entry), let value = changedValue(from: current) else {
        notRun.append("\(setting.rawValue) (its saved value can't be read)")
        continue
      }
      targets.append((setting, value, entry))
    }

    guard !targets.isEmpty else {
      return .skipped("A025", "no setting A025 changes could be read: " + notRun.dropFirst().joined(separator: "; "))
    }

    // 1. Change each through the Settings window; Orbit must save it.
    var changed: [PersistedSetting] = []
    for target in targets where !h.interrupted {
      Slice2.trials(1, &tally, h) { _ in
        changed.append(target.setting)
        try h.changeSetting(target.setting, to: target.value, entry: target.entry)
        let saved = Slice2.waitUntil(h, 1.5) { h.savedSetting(target.setting, entry: target.entry) == target.value }
        return saved != nil ? [] : ["\(target.setting.rawValue) was not saved"]
      }
    }
    if h.settingsWindowOpen() { try? h.closeSettingsWindow() }

    // 2. Relaunch, then 3. each change holds and 4. nothing else moved.
    var relaunched = false
    if !changed.isEmpty, !h.interrupted {
      Slice2.trials(1, &tally, h) { _ in
        guard try h.quitThroughMenu() else { return ["Quit did not exit Orbit"] }
        try h.relaunchOrbit()
        relaunched = true
        return []
      }
    }
    if relaunched {
      for target in targets where changed.contains(target.setting) && !h.interrupted {
        Slice2.trials(1, &tally, h) { _ in
          let name = target.setting.rawValue
          var failures: [String] = []
          if h.savedSetting(target.setting, entry: target.entry) != target.value { failures.append("\(name) was lost on relaunch") }
          if let entry = target.entry {
            let marking: CopyMarking = target.setting == .regexRules ? .containing(entry) : .ignoredType(entry)
            let label = target.setting == .regexRules ? "s3regexhit" : "s3typehit"
            let copy = try h.markedCopy(label, marking: marking, expectStored: false)
            if !copy.leftNothing { failures.append("after the relaunch Orbit stored a copy its \(name) should skip") }
          } else if try h.shownSetting(target.setting) != target.value {
            failures.append("the Settings window shows another \(name) after the relaunch")
          }
          return failures
        }
      }
      if h.settingsWindowOpen() { try? h.closeSettingsWindow() }
      Slice2.trials(1, &tally, h) { _ in
        PersistedSetting.keptUnchanged.compactMap { setting in
          h.settingUnchanged(setting, since: snapshot) == true ? nil : "\(setting.rawValue) changed across the relaunch"
        }
      }
    }

    // 5. Put everything back, whatever happened above.
    var details: [String: Measure] = [:]
    if !changed.isEmpty {
      Slice2.trials(1, &tally, h) { _ in
        let report = try h.restoreSettings(snapshot, changed: changed)
        for setting in changed { details["restored_" + setting.rawValue] = .flag(report[setting] == true) }
        let lost = changed.filter { report[$0] != true }.map(\.rawValue)
        return lost.isEmpty ? [] : ["not restored: " + lost.joined(separator: ", ")]
      }
    }

    let planned = targets.count * 2 + 3
    return Slice2.finish("A025", tally, planned: planned, notRun: notRun, label: "settings changed, kept and restored",
                         details: details, durationMs: elapsedMs(h, since: started))
  }
}
