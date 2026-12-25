import AppKit
import ClipCore

/// "Ignore all apps except those listed" has a list of its own. The switch never turns allowed apps into
/// ignored ones or the other way round, and an earlier version still reads what is saved.
/// Disposable preferences, a Settings window that is never shown, and an answer given to the question.
@main
@MainActor
enum AppListsAppProbe {
  struct Failure: Error { let what: String }
  static var failed = 0
  static let key = "OrbitSettings", title = "Ignore all apps except those listed"
  static let passwords = "com.apple.Passwords", allowed = "org.example.allowed", ignored = "org.example.ignored"

  static func check(_ ok: Bool, _ what: String, _ detail: String = "") {
    print((ok ? "ok    " : "FAULT ") + what + (detail.isEmpty ? "" : " (\(detail))"))
    if !ok { failed += 1 }
  }

  static func views(_ root: NSView) -> [NSView] { root.subviews.flatMap { [$0] + views($0) } }

  static func saves(_ settings: AppSettings, _ app: String) -> Bool { settings.initialStoreSettings.permitsCapture(from: app) }

  /// What is saved, as an earlier version reads it: only the keys it knows.
  static func saved(_ defaults: UserDefaults) throws -> (apps: [String], only: Bool) {
    guard let data = defaults.data(forKey: key),
          let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let apps = values["ignoredApps"] as? [String], let only = values["ignoreAllAppsExceptListed"] as? Bool
    else { throw Failure(what: "nothing an earlier version could read") }
    return (apps, only)
  }

  /// Settings with a saved single list, as every version until now wrote it.
  /// `other`: the list of the other mode, which only later versions save.
  static func page(_ apps: [String], other: [String]? = nil, only: Bool,
                   _ body: (UserDefaults, AppSettings, () throws -> Void) throws -> Void) throws {
    let suite = "orbit-lists-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    var old: [String: Any] = ["ignoredApps": apps, "ignoreAllAppsExceptListed": only]
    old["otherModeApps"] = other
    defaults.set(try PropertyListSerialization.data(fromPropertyList: old, format: .binary, options: 0), forKey: key)
    let settings = AppSettings(defaults: defaults)
    OrbitSettingsViewController.lastSelectedTab = .filters
    let owner = SettingsWindow()
    owner.prepareWindow(settings: settings)
    guard let window = owner.window, let content = window.contentView else { throw Failure(what: "no Settings window") }
    defer { window.close() }
    guard let settingsPage = window.contentViewController as? OrbitSettingsViewController else { throw Failure(what: "no Settings page") }
    settingsPage.showRefusal = { _ in }
    settingsPage.pickApps = { _ in picks }
    settingsPage.askAllowlist = { _ in
      asked += 1
      return agrees ? .alertSecondButtonReturn : .alertFirstButtonReturn
    }
    try body(defaults, settings) {
      window.layoutIfNeeded()
      guard let control = views(content).compactMap({ $0 as? NSSwitch }).first(where: { $0.accessibilityLabel() == title })
      else { throw Failure(what: "no switch") }
      control.state = control.state == .on ? .off : .on
      NSApp.sendAction(control.action!, to: control.target, from: control)
    }
  }

  /// Whether the person agrees to capture only from the listed apps, and which apps they pick.
  static var agrees = true, picks: [String] = [], asked = 0

  /// The first time, no app is allowed yet: the person picks them, and may still say no.
  static func firstTime() throws {
    defer { (agrees, picks) = (true, []) }
    for (picked, agreed) in [([], true), ([allowed], false), ([allowed], true)] as [([String], Bool)] {
      try page([passwords, ignored], only: false) { defaults, settings, flip in
        (agrees, picks, asked) = (agreed, picked, 0)
        try flip()
        let on = agreed && !picked.isEmpty, name = picked.isEmpty ? "no app picked" : agreed ? "an app picked" : "an app picked, then Cancel"
        check(settings.values.ignoreAllAppsExceptListed == on && settings.values.ignoredApps == (on ? [allowed] : [passwords, ignored]),
              "\(name): " + (on ? "only that app is allowed" : "nothing changes"))
        check(asked == (picked.isEmpty ? 0 : 1), "\(name): \(picked.isEmpty ? "no question" : "one question")", "\(asked)")
      }
    }
  }

  static func fromAllowed() throws {
    try page([allowed], only: true) { defaults, settings, flip in
      check(saves(settings, allowed) && !saves(settings, passwords) && !saves(settings, "org.example.other"),
            "control: a saved list of allowed apps stays one")
      try flip()
      check(!settings.values.ignoreAllAppsExceptListed, "control: the switch is off")
      check(saves(settings, allowed), "switched off: an allowed app isn't ignored")
      check(!saves(settings, passwords) && !saves(settings, "com.apple.keychainaccess"), "switched off: passwords are ignored")
      let old = try saved(defaults)
      check(!old.only && old.apps.contains(passwords) && !old.apps.contains(allowed), "…also for an earlier version")
      let again = AppSettings(defaults: defaults)
      check(saves(again, allowed) && !saves(again, passwords), "…and after a restart")
      try flip()
      check(settings.values.ignoreAllAppsExceptListed && settings.values.ignoredApps == [allowed], "switched on again: the same apps are allowed",
            "\(settings.values.ignoredApps.count) listed")
      let back = try saved(defaults)
      check(back.only && back.apps == [allowed], "…also for an earlier version")
    }
  }

  static func fromIgnored() throws {
    try page([passwords, ignored], other: [allowed], only: false) { defaults, settings, flip in
      check(!saves(settings, ignored) && saves(settings, "org.example.other"), "control: a saved list of ignored apps stays one")
      try flip()
      check(settings.values.ignoreAllAppsExceptListed, "control: the switch is on")
      check(!saves(settings, passwords) && !saves(settings, ignored), "switched on: an ignored app isn't allowed")
      check(saves(settings, allowed) && !saves(settings, "org.example.other"), "switched on: the allowed apps are")
      try flip()
      let old = try saved(defaults)
      check(!old.only && old.apps == [passwords, ignored], "switched off again: the same apps are ignored")
    }
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    for (name, run) in [("Allowed", fromAllowed), ("Ignored", fromIgnored), ("First time", firstTime)] {
      do { try run() } catch { check(false, "\(name) stopped", "\(error)") }
    }
    print(failed == 0 ? "App lists: every check passed." : "App lists: \(failed) checks failed.")
    if failed > 0 { exit(1) }
  }
}
