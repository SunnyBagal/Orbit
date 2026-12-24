import AppKit
import ApplicationServices

/// Brings another app to the front, by its process, and says whether it came.
///
/// Orbit is rarely the active app when its notch is clicked, so it has no activation to hand on, and macOS may leave a
/// request unanswered without an error. So this looks at what is really in front, and asks a second time through
/// Accessibility when Orbit has that permission. It never starts an app: opening one by its path can start another copy.
@MainActor
struct AppFront {
  /// False when there is no such app.
  var ask: @MainActor (pid_t) -> Bool = Self.activate
  var insist: @MainActor (pid_t) async -> Void = Self.press
  var isFront: @MainActor (pid_t) -> Bool = { NSWorkspace.shared.frontmostApplication?.processIdentifier == $0 }
  var runs: @MainActor (pid_t) -> Bool = { $0 > 0 && NSRunningApplication(processIdentifier: $0)?.isTerminated == false }
  /// How long each request has, looked at every `step`.
  var patience: Duration = .milliseconds(600)
  static let step: Duration = .milliseconds(40)
  /// For a second try, when the first one has waited already.
  static var again: AppFront { AppFront(patience: .milliseconds(120)) }

  func bring(_ pid: pid_t) async -> Bool {
    guard ask(pid) else { return false }
    if await arrives(pid) { return true }
    guard !Task.isCancelled else { return false } // the person opened something else since
    await insist(pid)
    return await arrives(pid)
  }

  private func arrives(_ pid: pid_t) async -> Bool {
    let end = ContinuousClock.now + patience
    while !isFront(pid) {
      guard ContinuousClock.now < end, (try? await Task.sleep(for: Self.step)) != nil else { return false }
    }
    return true
  }

  private static func activate(_ pid: pid_t) -> Bool {
    guard pid > 0, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated, app.activationPolicy != .prohibited else { return false }
    if app.isHidden { app.unhide() }
    if NSApp.isActive {
      NSApp.yieldActivation(to: app)
      app.activate(from: .current, options: [])
    } else {
      app.activate(options: [])
    }
    return true
  }

  private static func press(_ pid: pid_t) async {
    guard AXIsProcessTrusted() else { return }
    // Off the main thread: an app that hangs answers late or never.
    await Task.detached {
      let app = AXUIElementCreateApplication(pid)
      AXUIElementSetMessagingTimeout(app, 1)
      AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }.value
  }
}

extension NSRunningApplication {
  /// Its name and bundle ID. An app started through a link has neither of its own, only its bundle does.
  var identity: (name: String, bundle: String)? { Self.identity(name: localizedName, id: bundleIdentifier, at: bundleURL) }

  nonisolated static func identity(name: String?, id: String?, at url: URL?) -> (name: String, bundle: String)? {
    if let id { return name.map { ($0, id) } }
    guard let url, let bundle = Bundle(url: url), let id = bundle.bundleIdentifier else { return nil }
    let own = ["CFBundleDisplayName", "CFBundleName"].lazy.compactMap { bundle.object(forInfoDictionaryKey: $0) as? String }.first { !$0.isEmpty }
    return (own ?? url.deletingPathExtension().lastPathComponent, id)
  }
}

extension PasteNotice {
  static func quit(_ app: String) -> PasteNotice {
    PasteNotice(title: "\(app) isn’t running any more.", detail: "Open \(app) again to go on.")
  }
  /// The app runs, and macOS didn't let it come forward.
  static func stayedBehind(_ app: String) -> PasteNotice {
    PasteNotice(title: "\(app) didn’t come forward.", detail: "Click it in the Dock to see it.")
  }
}
