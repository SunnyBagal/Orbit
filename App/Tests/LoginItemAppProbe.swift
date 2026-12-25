import AppKit
import ClipCore
import KeyboardShortcuts
import ServiceManagement

/// Launch at login can be switched on when macOS doesn't know Orbit yet.
/// Every answer of macOS is made up here: nothing registers or unregisters a login item.
@main @MainActor
enum LoginItemAppProbe {
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }

  struct Refused: Error {}

  /// Switches from `status`; macOS then answers `after`, or refuses if that is nil.
  static func turn(_ on: Bool, from status: SMAppService.Status, after: SMAppService.Status?)
    -> (calls: [Bool], isOn: Bool, notice: String?) {
    let suite = "orbit-login-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let name = KeyboardShortcuts.Name(suite)
    defer { KeyboardShortcuts.reset(name); defaults.removePersistentDomain(forName: suite) }
    var answer = status, calls: [Bool] = []
    let settings = AppSettings(defaults: defaults, shortcutName: name, loginStatus: { answer }, registerLogin: {
      calls.append($0)
      guard let after else { throw Refused() }
      answer = after
    })
    settings.refreshLoginPreference()
    settings.setLaunchAtLogin(on)
    return (calls, settings.values.launchAtLogin, settings.loginNotice)
  }

  static func run() {
    let approve = "Allow Soltro in System Settings under General → Login Items."
    var seen = turn(true, from: .notRegistered, after: .enabled)
    check(seen == ([true], true, nil), "control: not registered, switched on", "\(seen)")
    seen = turn(true, from: .notFound, after: .enabled)
    check(seen == ([true], true, nil), "not found, switched on: Orbit registers and the switch is on", "\(seen)")
    seen = turn(true, from: .notFound, after: .requiresApproval)
    check(seen == ([true], true, approve), "not found, and macOS wants approval: the switch is on and says so", "\(seen)")
    seen = turn(true, from: .notFound, after: .notFound)
    check(seen == ([true], false, "macOS couldn’t find Soltro’s login item."), "still not found after registering: off, with a notice", "\(seen)")
    seen = turn(true, from: .notFound, after: nil)
    check(seen == ([true], false, "Soltro couldn’t enable launching at login."), "not found, and registering fails: off, with a notice", "\(seen)")
    seen = turn(false, from: .notFound, after: .notRegistered)
    check(seen == ([], false, nil), "not found, switched off: nothing to do and nothing to say", "\(seen)")
    seen = turn(false, from: .enabled, after: .notRegistered)
    check(seen == ([false], false, nil), "control: enabled, switched off", "\(seen)")
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    run()
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
