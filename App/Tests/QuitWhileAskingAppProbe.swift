import AppKit
import ClipCore

/// Quit and logging out don't wait for a question that is open: the shelf's sheet, its New collection, and
/// the two about allowed apps in Settings. Nothing is shown: the sheet is only made, and stand-ins answer.
@main @MainActor
enum QuitWhileAskingAppProbe {
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func all(_ view: NSView?) -> [NSView] { view.map { [$0] + $0.subviews.flatMap(all) } ?? [] }

  static func run() {
    let draft = ShelfDraft(name: "Synthetic", group: "Second", tint: .blue, asGrid: false, shake: .allCases[0])
    for (name, kind) in [("New shelf", ShelfSheet.Kind.create), ("Customize shelf", .edit), ("New collection", .collection)] {
      let sheet = ShelfSheet(kind, draft, groups: ["First", "Second"], canDelete: true) { _ in false }
      check(!sheet.panel.preventsApplicationTerminationWhenModal, "\(name) doesn't hold up Quit")
    }

    let sheet = ShelfSheet(.edit, draft, groups: ["First", "Second"], canDelete: true) { _ in false }
    var asked: [Bool] = []
    let cancel: @convention(block) (NSAlert) -> Int = { alert in
      MainActor.assumeIsolated { asked.append(alert.window.preventsApplicationTerminationWhenModal) }
      return NSApplication.ModalResponse.alertSecondButtonReturn.rawValue
    }
    let runModal = class_getInstanceMethod(NSAlert.self, #selector(NSAlert.runModal))!
    let before = method_setImplementation(runModal, imp_implementationWithBlock(cancel))
    defer { method_setImplementation(runModal, before) }
    guard let menu = all(sheet.panel.contentView).compactMap({ $0 as? StudyPopUp }).first(where: { $0.itemTitles.contains("First") }) else { return check(false, "no collection menu") }
    menu.selectItem(withTitle: "New collection…")
    menu.onPick?(menu.indexOfSelectedItem)
    check(asked.count == 1, "control: the sheet asked for the new collection's name")
    check(asked == [false], "the question for its name doesn't hold up Quit")
  }

  static func allowlist() {
    let suite = "orbit-quit-asking-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    OrbitSettingsViewController.lastSelectedTab = .filters
    let owner = SettingsWindow()
    owner.prepareWindow(settings: settings)
    defer { owner.window?.close() }
    guard let window = owner.window, let page = window.contentViewController as? OrbitSettingsViewController else { return check(false, "no Settings page") }
    var asked: [Bool] = []
    page.pickApps = { _ in ["com.example.allowed"] }
    page.askAllowlist = { asked.append($0.window.preventsApplicationTerminationWhenModal); return .alertFirstButtonReturn }
    window.layoutIfNeeded()
    guard let control = all(window.contentView).compactMap({ $0 as? NSSwitch }).first(where: { $0.accessibilityLabel() == "Ignore all apps except those listed" })
    else { return check(false, "no switch") }
    control.state = .on
    NSApp.sendAction(control.action!, to: control.target, from: control)
    check(asked.count == 1 && !settings.values.ignoreAllAppsExceptListed, "control: Settings asked, and Cancel leaves the switch off")
    check(asked == [false], "Capture only from the listed apps? doesn't hold up Quit")

    settings.values.ignoredApps = ["com.example.allowed"]
    settings.values.ignoreAllAppsExceptListed = true
    var refused: [Bool] = []
    let again = SettingsWindow() // opened with the app on the list
    again.prepareWindow(settings: settings)
    defer { again.window?.close() }
    guard let window = again.window, let page = window.contentViewController as? OrbitSettingsViewController else { return check(false, "no Settings page") }
    page.showRefusal = { refused.append($0.window.preventsApplicationTerminationWhenModal) }
    window.layoutIfNeeded()
    guard let remove = all(window.contentView).compactMap({ $0 as? OrbitPillButton }).first(where: { $0.accessibilityName == "Remove com.example.allowed" })
    else { return check(false, "no Remove") }
    _ = remove.accessibilityPerformPress()
    check(refused == [false], "Add another app first doesn't hold up Quit", "\(refused)")
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do { try requireOrbitGuard(); run(); allowlist() } catch { check(false, "stopped", "\(error)") }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
