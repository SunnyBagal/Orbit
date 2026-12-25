import AppKit

/// While the Library is open Orbit is a regular app: Dock icon, its own menu bar, ⌘W and ⌘Q.
/// It stays one for as long as an app window exists, minimized, behind other apps or not key.
///
/// Closing the last window hands focus back to the app the user came from, but Orbit only goes
/// back to menu-bar only (`.accessory`) once it is no longer the active app: on resign-active
/// after the close, or straight away if it wasn't active when the window closed. Switching the
/// policy while Orbit is frontmost made it vanish from ⌘-Tab mid-switch, and the next open then
/// had to re-add it, at the end of the switcher's order until it was activated (round 7).
///
/// With Keep in Dock on (Settings, General) all of that ends in `.regular` instead: the icon stays,
/// as it does for any other app, and closing the last window only hands focus back.
///
/// The notch panels never come through here: they are non-activating and never change the policy.
@MainActor
final class AppPresence: NSObject {
  /// `apply` sets the activation policy (and the main menu that goes with it). `returnFocus` gets
  /// the most recent app in front before Orbit, once the last one has closed.
  /// `isActive` says whether Orbit is the active app (`NSApp.isActive`).
  init(
    apply: @escaping (NSApplication.ActivationPolicy) -> Void,
    returnFocus: @escaping (NSRunningApplication?) -> Void,
    isActive: @escaping () -> Bool,
    activations: NotificationCenter? = nil
  ) {
    self.apply = apply
    self.returnFocus = returnFocus
    self.isActive = isActive
    super.init()
    activations?.addObserver(self, selector: #selector(appActivated(_:)),
                             name: NSWorkspace.didActivateApplicationNotification, object: nil)
  }

  @objc private func appActivated(_ note: Notification) {
    guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
          Self.isOrdinary(app) else { return }
    latestApp = app
    if !closeObservers.isEmpty { previousApp = app }
  }

  /// Only an ordinary app counts: a launcher or menu-bar helper that reopened Orbit is not where
  /// Paste Next should go back to.
  private static func isOrdinary(_ app: NSRunningApplication) -> Bool {
    app != .current && app.activationPolicy == .regular
  }

  private let apply: (NSApplication.ActivationPolicy) -> Void
  private let returnFocus: (NSRunningApplication?) -> Void
  private let isActive: () -> Bool
  private(set) var policy: NSApplication.ActivationPolicy = .accessory
  private var closeObservers: [ObjectIdentifier: NSObjectProtocol] = [:]
  private(set) var previousApp: NSRunningApplication?
  /// The app focus was last handed back to. Reopening right after ⌘W can find Orbit still
  /// frontmost (the hand-back is asynchronous); the next close then returns there again.
  private var lastReturnedTo: NSRunningApplication?
  /// The last ordinary app in front. A click on the Dock icon makes Orbit active before it is asked
  /// to open the Library, so by then the app in front is Orbit itself.
  private var latestApp: NSRunningApplication?
  private(set) var keepsInDock = false
  /// What Orbit is with no window open.
  private var restingPolicy: NSApplication.ActivationPolicy { keepsInDock ? .regular : .accessory }
  /// From before a window opens until the last one has closed.
  private var isInUse = false
  /// The last window has closed while Orbit was active: still regular, until it resigns active.
  private(set) var awaitingResign = false

  var openWindowCount: Int { closeObservers.count }

  /// A window the user still has: on screen, or minimized to the Dock (which `isVisible` says isn't).
  static func exists(_ window: NSWindow) -> Bool { window.isVisible || window.isMiniaturized }

  /// Call at launch and when the setting changes. It never activates Orbit. Turned off, the icon goes
  /// as it does after the last close: at once, or when Orbit is no longer the active app.
  func setKeepsInDock(_ keeps: Bool, frontmost: NSRunningApplication?) {
    guard keeps != keepsInDock else { return }
    keepsInDock = keeps
    if let frontmost, Self.isOrdinary(frontmost) { latestApp = frontmost }
    if keeps {
      set(.regular)
    } else if !isInUse, isActive() {
      awaitingResign = true
    } else if !isInUse {
      set(.accessory)
    }
  }

  /// Call before showing an app window, so it opens frontmost with Orbit's menu bar.
  /// `frontmost` is the app the user is in now; focus goes back to it when Orbit is done.
  func willOpenWindow(frontmost: NSRunningApplication?) {
    if closeObservers.isEmpty, !isInUse {
      let isOrbit = frontmost?.processIdentifier == ProcessInfo.processInfo.processIdentifier
      previousApp = isOrbit || frontmost == nil ? latestApp ?? lastReturnedTo : frontmost
    }
    isInUse = true
    // Reopened before Orbit resigned active: it never left ⌘-Tab, so there is nothing to undo.
    awaitingResign = false
    set(.regular)
  }

  /// Call after showing it. A window that didn't open (`nil` or gone) leaves Orbit as it was.
  func didOpenWindow(_ window: NSWindow?) {
    guard let window, Self.exists(window) else {
      lastWindowClosed()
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

  /// The order every app-window entry point uses: policy first, then show, then track the window
  /// and bring it forward. `activation` is nil in a bench off-screen run, which never fronts anything.
  func openWindow(
    frontmost: NSRunningApplication?,
    activation: AppActivation?,
    show: () -> NSWindow?
  ) {
    willOpenWindow(frontmost: frontmost)
    let window = show()
    didOpenWindow(window)
    activation?.bringForward(window)
  }

  /// Closes a window to go back to the app the user came from. When another window of Orbit stays
  /// open, that one keeps the Dock icon and the focus still goes back.
  func goBack(closing close: () -> Void) {
    close()
    // After `windowWillClose` has done its part, which hands focus back itself after the last window.
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self, !self.closeObservers.isEmpty, self.isActive() else { return }
        self.returnFocus(self.previousApp)
      }
    }
  }

  /// Call on `applicationDidResignActive`: the user is in another app now. If the last window has
  /// closed, Orbit goes back to menu-bar only, unless it stays in the Dock; this can't take focus
  /// from anyone.
  func appDidResignActive() {
    guard awaitingResign, closeObservers.isEmpty else { return }
    awaitingResign = false
    set(restingPolicy)
  }

  private func windowWillClose(_ key: ObjectIdentifier) {
    if let observer = closeObservers.removeValue(forKey: key) {
      NotificationCenter.default.removeObserver(observer)
    }
    // Let the close finish (key window, ordering) before handing focus back.
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated { self?.lastWindowClosed() }
    }
  }

  private func lastWindowClosed() {
    guard closeObservers.isEmpty, isInUse else { return }
    isInUse = false
    let previous = previousApp
    previousApp = nil
    lastReturnedTo = previous
    guard isActive() else {
      // Not frontmost (closed from behind another app): leaving ⌘-Tab now takes nothing away.
      set(restingPolicy)
      return
    }
    // Frontmost: hand focus back and stay regular until Orbit has resigned active.
    awaitingResign = true
    returnFocus(previous)
  }

  private func set(_ newPolicy: NSApplication.ActivationPolicy) {
    guard newPolicy != policy else { return }
    policy = newPolicy
    apply(newPolicy)
  }

  /// The real effects, for the app delegate.
  /// Returns whether AppKit accepted the policy.
  @discardableResult
  static func applyToApp(_ policy: NSApplication.ActivationPolicy, menu: NSMenu) -> Bool {
    if policy == .regular {
      NSApp.mainMenu = menu
      NSApp.windowsMenu = menu.item(withTitle: "Window")?.submenu
    }
    let accepted = NSApp.setActivationPolicy(policy)
    // Menu-bar only again: no main menu, exactly as before the Library opened. The notch panels'
    // own key handling (⌘1–9, ⌘P, ⌘Y, ⌘⌫) then never meets a menu key equivalent.
    if policy == .accessory { NSApp.mainMenu = nil }
    return accepted
  }

  static func returnFocusToApp(_ previous: NSRunningApplication?) {
    // Only hand focus back if Orbit still has it: the user may already have clicked elsewhere.
    guard NSApp.isActive, let previous, !previous.isTerminated else { return }
    NSApp.yieldActivation(to: previous)
    previous.activate(from: .current, options: [])
  }
}

/// Brings a just-opened app window to the front and makes sure Orbit really became the active app.
///
/// Switching an accessory app to `.regular` and activating it in the same turn is unreliable: the
/// cooperative `NSApp.activate()` can be refused (the request comes from the status-item menu while
/// another app is active), which leaves the window behind the current app and Orbit missing from
/// ⌘-Tab until the user clicks into it. So, in order:
/// 1. now: order the window front regardless of activation, so it never opens behind;
/// 2. next run-loop turn, once the policy switch has landed: activate, then make the window key;
/// 3. after `retryDelay`: if Orbit still isn't active, activate forcibly and front the window again (once).
@MainActor
final class AppActivation {
  struct Effects {
    var isActive: () -> Bool
    /// Cooperative activation (`NSApp.activate()`).
    var activate: () -> Void
    /// The fallback when the cooperative request was refused.
    var forceActivate: () -> Void
    /// `makeKeyAndOrderFront` (`key: true`) or `orderFrontRegardless` (`key: false`).
    var front: (NSWindow, _ key: Bool) -> Void
    var after: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    var log: (String) -> Void = { _ in }
  }

  static let retryDelay: TimeInterval = 0.25
  private let effects: Effects
  /// Bumped on every request, so an older request's pending steps stand down.
  private var generation = 0

  init(effects: Effects) { self.effects = effects }

  func bringForward(_ window: NSWindow?) {
    guard let window, AppPresence.exists(window) else { return }
    generation += 1
    let request = generation
    effects.front(window, false)
    effects.after(0) { [weak self, weak window] in
      guard let self, let window, request == generation, AppPresence.exists(window) else { return }
      effects.activate()
      effects.front(window, true)
      effects.after(Self.retryDelay) { [weak self, weak window] in
        guard let self, let window, request == generation, AppPresence.exists(window) else { return }
        guard !effects.isActive() else {
          effects.log("library activation: active")
          return
        }
        effects.log("library activation: refused, retrying")
        effects.forceActivate()
        effects.front(window, true)
        effects.after(Self.retryDelay) { [weak self] in
          guard let self, request == generation else { return }
          effects.log(effects.isActive() ? "library activation: active after retry" : "library activation: still inactive")
        }
      }
    }
  }

  static func live(log: @escaping (String) -> Void) -> AppActivation {
    AppActivation(effects: Effects(
      isActive: { NSApp.isActive },
      activate: { NSApp.activate() },
      forceActivate: {
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        // Deprecated since macOS 14, but still honoured when the cooperative request is refused.
        NSApp.activate(ignoringOtherApps: true)
      },
      front: { window, key in
        if window.isMiniaturized { window.deminiaturize(nil) }
        if key { window.makeKeyAndOrderFront(nil) } else { window.orderFrontRegardless() }
      },
      after: { delay, block in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { block() } }
      },
      log: log
    ))
  }
}

/// Orbit's menu bar while it is in the Dock. Items that act on the app (About, Settings, Quit)
/// are disabled while a notch panel is key, so a stray ⌘Q or ⌘, in the history panel does nothing.
/// Open Library is for ⌘-Tab to Orbit with no window open: macOS shows only the menu bar then.
@MainActor
final class OrbitMainMenu: NSObject, NSMenuItemValidation {
  let menu = NSMenu(title: "Main Menu")
  private let openSettings: () -> Void
  private let openLibrary: () -> Void

  init(openSettings: @escaping () -> Void, openLibrary: @escaping () -> Void = {}) {
    self.openSettings = openSettings
    self.openLibrary = openLibrary
    super.init()
    build()
  }

  private func build() {
    let appMenu = submenu("Soltro")
    add(appMenu, "About Soltro", #selector(about(_:)), "")
    appMenu.addItem(.separator())
    add(appMenu, "Settings…", #selector(settings(_:)), ",")
    appMenu.addItem(.separator())
    add(appMenu, "Quit Soltro", #selector(quit(_:)), "q")

    let file = submenu("File")
    add(file, "Open Library", #selector(library(_:)), "o")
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
    AboutPanel.show()
  }

  @objc func settings(_ sender: Any?) { openSettings() }
  @objc func library(_ sender: Any?) { openLibrary() }
  @objc func quit(_ sender: Any?) { NSApp.terminate(sender) }
  @objc func closeWindow(_ sender: Any?) { documentWindow?.performClose(sender) }
  @objc func minimizeWindow(_ sender: Any?) { documentWindow?.performMiniaturize(sender) }
  @objc func zoomWindow(_ sender: Any?) { documentWindow?.performZoom(sender) }
}
