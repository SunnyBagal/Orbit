import AppKit

/// While the Library is open Orbit is a regular app: Dock icon, its own menu bar, ⌘W and ⌘Q.
/// When the last such window closes it goes back to menu-bar only (`.accessory`) and hands focus
/// back to the app the user came from.
///
/// The notch panels never come through here: they are non-activating and never change the policy.
@MainActor
final class AppPresence {
  /// `apply` sets the activation policy (and the main menu that goes with it). `returnFocus` gets
  /// the app that was frontmost when the first window opened, once the last one has closed.
  init(
    apply: @escaping (NSApplication.ActivationPolicy) -> Void,
    returnFocus: @escaping (NSRunningApplication?) -> Void
  ) {
    self.apply = apply
    self.returnFocus = returnFocus
  }

  private let apply: (NSApplication.ActivationPolicy) -> Void
  private let returnFocus: (NSRunningApplication?) -> Void
  private(set) var policy: NSApplication.ActivationPolicy = .accessory
  private var closeObservers: [ObjectIdentifier: NSObjectProtocol] = [:]
  private var previousApp: NSRunningApplication?

  var openWindowCount: Int { closeObservers.count }

  /// Call before showing an app window, so it opens frontmost with Orbit's menu bar.
  /// `frontmost` is the app the user is in now; focus goes back to it when Orbit is done.
  func willOpenWindow(frontmost: NSRunningApplication?) {
    if policy != .regular, closeObservers.isEmpty {
      previousApp = frontmost?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : frontmost
    }
    set(.regular)
  }

  /// Call after showing it. A window that didn't open (`nil` or not visible) leaves Orbit as it was.
  func didOpenWindow(_ window: NSWindow?) {
    guard let window, window.isVisible else {
      settle()
      return
    }
    let key = ObjectIdentifier(window)
    guard closeObservers[key] == nil else { return }
    closeObservers[key] = NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification, object: window, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.windowWillClose(key) }
    }
  }

  private func windowWillClose(_ key: ObjectIdentifier) {
    if let observer = closeObservers.removeValue(forKey: key) {
      NotificationCenter.default.removeObserver(observer)
    }
    // Let the close finish (key window, ordering) before the menu bar and Dock icon go away.
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated { self?.settle() }
    }
  }

  private func settle() {
    guard closeObservers.isEmpty, policy != .accessory else { return }
    set(.accessory)
    let previous = previousApp
    previousApp = nil
    returnFocus(previous)
  }

  private func set(_ newPolicy: NSApplication.ActivationPolicy) {
    guard newPolicy != policy else { return }
    policy = newPolicy
    apply(newPolicy)
  }

  /// The real effects, for the app delegate.
  static func applyToApp(_ policy: NSApplication.ActivationPolicy, menu: NSMenu) {
    if policy == .regular {
      NSApp.mainMenu = menu
      NSApp.windowsMenu = menu.item(withTitle: "Window")?.submenu
    }
    NSApp.setActivationPolicy(policy)
    // Menu-bar only again: no main menu, exactly as before the Library opened. The notch panels'
    // own key handling (⌘1–9, ⌘P, ⌘Y, ⌘⌫) then never meets a menu key equivalent.
    if policy == .accessory { NSApp.mainMenu = nil }
  }

  static func returnFocusToApp(_ previous: NSRunningApplication?) {
    // Only hand focus back if Orbit still has it: the user may already have clicked elsewhere.
    guard NSApp.isActive, let previous, !previous.isTerminated else { return }
    NSApp.yieldActivation(to: previous)
    previous.activate(from: .current, options: [])
  }
}

/// Orbit's menu bar while the Library is open. Items that act on the app (About, Settings, Quit)
/// are disabled while a notch panel is key, so a stray ⌘Q or ⌘, in the history panel does nothing.
@MainActor
final class OrbitMainMenu: NSObject, NSMenuItemValidation {
  let menu = NSMenu(title: "Main Menu")
  private let openSettings: () -> Void

  init(openSettings: @escaping () -> Void) {
    self.openSettings = openSettings
    super.init()
    build()
  }

  private func build() {
    let appMenu = submenu("Orbit")
    add(appMenu, "About Orbit", #selector(about(_:)), "")
    appMenu.addItem(.separator())
    add(appMenu, "Settings…", #selector(settings(_:)), ",")
    appMenu.addItem(.separator())
    add(appMenu, "Quit Orbit", #selector(quit(_:)), "q")

    let file = submenu("File")
    add(file, "Close", #selector(closeWindow(_:)), "w")

    let edit = submenu("Edit")
    add(edit, "Undo", Selector(("undo:")), "z", chain: true)
    add(edit, "Redo", Selector(("redo:")), "Z", chain: true)
    edit.addItem(.separator())
    add(edit, "Cut", #selector(NSText.cut(_:)), "x", chain: true)
    add(edit, "Copy", #selector(NSText.copy(_:)), "c", chain: true)
    add(edit, "Paste", #selector(NSText.paste(_:)), "v", chain: true)
    add(edit, "Select All", #selector(NSText.selectAll(_:)), "a", chain: true)

    let window = submenu("Window")
    add(window, "Minimize", #selector(minimizeWindow(_:)), "m")
    add(window, "Zoom", #selector(zoomWindow(_:)), "")
  }

  private func submenu(_ title: String) -> NSMenu {
    let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
    let sub = NSMenu(title: title)
    item.submenu = sub
    return sub
  }

  /// Orbit's own items target this object; Edit items (`chain: true`) go down the responder chain.
  private func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String, chain: Bool = false) {
    let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
    item.target = chain ? nil : self
  }

  /// A non-activating panel (the notch panels) is key: leave its keys alone.
  private var panelIsKey: Bool {
    guard let panel = NSApp.keyWindow as? NSPanel else { return false }
    return panel.styleMask.contains(.nonactivatingPanel)
  }

  /// The window ⌘W and ⌘M act on: a titled window the user can close or minimize.
  private var documentWindow: NSWindow? {
    guard !panelIsKey, let window = NSApp.keyWindow ?? NSApp.mainWindow else { return nil }
    return window.styleMask.contains(.titled) ? window : nil
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    switch item.action {
    case #selector(closeWindow(_:))?: return documentWindow?.styleMask.contains(.closable) == true
    case #selector(minimizeWindow(_:))?: return documentWindow?.styleMask.contains(.miniaturizable) == true
    case #selector(zoomWindow(_:))?: return documentWindow?.styleMask.contains(.resizable) == true
    default: return !panelIsKey
    }
  }

  @objc func about(_ sender: Any?) {
    NSApp.orderFrontStandardAboutPanel(nil)
  }

  @objc func settings(_ sender: Any?) { openSettings() }
  @objc func quit(_ sender: Any?) { NSApp.terminate(sender) }
  @objc func closeWindow(_ sender: Any?) { documentWindow?.performClose(sender) }
  @objc func minimizeWindow(_ sender: Any?) { documentWindow?.performMiniaturize(sender) }
  @objc func zoomWindow(_ sender: Any?) { documentWindow?.performZoom(sender) }
}
