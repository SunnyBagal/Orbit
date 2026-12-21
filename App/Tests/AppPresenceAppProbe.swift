import AppKit

/// App-level behaviour, checked without touching the real menu bar, Dock or activation:
/// - the status item has a fixed autosave name, and a bench off-screen run creates none at all;
/// - the activation policy goes regular when the Library opens; closing the last app window hands
///   focus back, and the policy goes back to accessory only once Orbit has resigned active
///   (round 7: it never leaves ⌘-Tab while frontmost, or while a window exists, even minimized);
/// - the main menu has ⌘Q, ⌘W, ⌘M, ⌘, and Edit, and none of the notch panels' own shortcuts.
/// The policy and focus effects are recorded by fakes; the test window sits off-screen.
@main
@MainActor
enum AppPresenceAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func spin(_ seconds: TimeInterval = 0.1) {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
  }

  static func makeWindow() -> NSWindow {
    let window = NSWindow(
      contentRect: NSRect(x: -5000, y: -5000, width: 300, height: 200),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    window.orderFront(nil)
    return window
  }

  static func statusItem() throws {
    try require(OrbitStatusItem.autosaveName == "OrbitStatusItem",
                "status item autosave name is \(OrbitStatusItem.autosaveName), not OrbitStatusItem")
    let suite = "orbit.probe.status.\(ProcessInfo.processInfo.processIdentifier)"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "no scratch defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }

    try require(!OrbitStatusItem.isBenchOffscreen(defaults), "plain launch counted as a bench off-screen run")
    defaults.set(true, forKey: "OrbitBenchHooks")
    try require(!OrbitStatusItem.isBenchOffscreen(defaults), "bench hooks alone counted as off-screen")
    defaults.set(true, forKey: "OrbitBenchOffscreen")
    try require(OrbitStatusItem.isBenchOffscreen(defaults), "bench off-screen run not recognised")
    var created = 0
    // Never builds a real item: a failure stops here instead of touching the menu bar.
    let item = OrbitStatusItem.make(defaults: defaults, create: {
      created += 1
      preconditionFailure("a bench off-screen run asked for a status item")
    })
    try require(item == nil && created == 0, "a bench off-screen run created a status item")
  }

  /// Records what `AppPresence` asks for; `active` stands in for `NSApp.isActive`.
  @MainActor
  final class FakePresence {
    var applied: [NSApplication.ActivationPolicy] = []
    var focused: [NSRunningApplication?] = []
    var active = true
    lazy var presence = AppPresence(apply: { [unowned self] in applied.append($0) },
                                    returnFocus: { [unowned self] in focused.append($0) },
                                    isActive: { [unowned self] in active })
    func reset() { applied = []; focused = [] }
  }

  static var otherApp: NSRunningApplication? {
    NSWorkspace.shared.runningApplications.first { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
  }

  /// A window that reports itself minimized, without animating anything into the real Dock.
  final class MinimizedWindow: NSWindow {
    override var isMiniaturized: Bool { true }
  }

  // Q1: remembering only the first opener would send Paste Next back to A after B → Orbit.
  static func latestPasteTarget() throws {
    let running = NSWorkspace.shared.runningApplications.filter { $0 != .current && !$0.isTerminated }
    let apps = running.filter { $0.activationPolicy == .regular }
    let helper = running.first { $0.activationPolicy != .regular }
    try require(apps.count >= 2 && helper != nil, "Q1 needs two ordinary apps and one helper identity")
    let center = NotificationCenter()
    var returned: NSRunningApplication?
    let presence = AppPresence(apply: { _ in }, returnFocus: { returned = $0 }, isActive: { true },
                               activations: center)
    presence.willOpenWindow(frontmost: apps[0])
    let window = makeWindow()
    presence.didOpenWindow(window)
    for app in [apps[1], helper!, .current] {
      center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil,
                  userInfo: [NSWorkspace.applicationUserInfoKey: app])
    }
    try require(presence.previousApp == apps[1], "Q1 Paste Next kept the Library opener or followed a launcher")
    window.close()
    spin()
    try require(returned == apps[1], "Q1 closing the Library activated a different paste target")
  }

  static func activationPolicy() throws {
    let fake = FakePresence()
    let presence = fake.presence
    let other = otherApp
    try require(presence.policy == .accessory, "starts as \(presence.policy.rawValue), not accessory")

    // Open, then ⌘W while Orbit is active: regular, focus handed back, and still regular (in
    // ⌘-Tab, in place) until Orbit resigns active. Then accessory, and nothing else.
    presence.willOpenWindow(frontmost: other)
    try require(fake.applied == [.regular], "opening the Library applied \(fake.applied.map(\.rawValue))")
    let first = makeWindow()
    presence.didOpenWindow(first)
    presence.didOpenWindow(first)
    try require(presence.openWindowCount == 1, "the same window was tracked \(presence.openWindowCount) times")
    first.close()
    spin()
    try require(fake.focused.count == 1 && fake.focused[0] === other, "focus did not go back to the previous app")
    try require(fake.applied == [.regular] && presence.awaitingResign,
                "closing while active left ⌘-Tab before Orbit resigned: \(fake.applied.map(\.rawValue))")
    presence.appDidResignActive()
    try require(fake.applied == [.regular, .accessory], "resigning after the close applied \(fake.applied.map(\.rawValue))")
    presence.appDidResignActive()
    try require(fake.applied == [.regular, .accessory] && fake.focused.count == 1 && !presence.awaitingResign,
                "a second resign changed something: \(fake.applied.map(\.rawValue)), \(fake.focused)")

    // Reopen while open (a Dock click, Settings): no extra switches, and still regular until the
    // last window is gone.
    fake.reset()
    let second = makeWindow()
    presence.willOpenWindow(frontmost: other)
    presence.didOpenWindow(second)
    let third = makeWindow()
    presence.willOpenWindow(frontmost: NSRunningApplication.current)
    presence.didOpenWindow(third)
    try require(fake.applied == [.regular], "a second window re-applied \(fake.applied.map(\.rawValue))")
    second.close()
    spin()
    presence.appDidResignActive()
    try require(fake.applied == [.regular] && fake.focused.isEmpty,
                "closing one of two windows changed \(fake.applied.map(\.rawValue)), \(fake.focused)")
    third.close()
    spin()
    presence.appDidResignActive()
    try require(fake.applied == [.regular, .accessory], "closing the last window applied \(fake.applied.map(\.rawValue))")
    try require(fake.focused.count == 1 && fake.focused[0] === other,
                "focus went to \(String(describing: fake.focused)), not the app the user first came from")

    // Closed from behind another app (Orbit isn't active): accessory at once, no hand-back.
    fake.reset()
    presence.willOpenWindow(frontmost: other)
    let behind = makeWindow()
    presence.didOpenWindow(behind)
    fake.active = false
    behind.close()
    spin()
    try require(fake.applied == [.regular, .accessory] && fake.focused.isEmpty && !presence.awaitingResign,
                "closing while inactive applied \(fake.applied.map(\.rawValue)), focus \(fake.focused)")

    // A window that never opened (no store) must not leave a Dock icon behind.
    fake.reset()
    presence.willOpenWindow(frontmost: NSRunningApplication.current)
    presence.didOpenWindow(nil)
    try require(fake.applied == [.regular, .accessory], "a failed open while inactive left \(fake.applied.map(\.rawValue))")
    fake.reset()
    fake.active = true
    presence.willOpenWindow(frontmost: NSRunningApplication.current)
    presence.didOpenWindow(nil)
    presence.appDidResignActive()
    try require(fake.applied == [.regular, .accessory], "a failed open while active left \(fake.applied.map(\.rawValue))")
    // Orbit was frontmost, so it isn't remembered; the app focus last went back to is.
    try require(fake.focused.count == 1 && fake.focused[0] === other,
                "a failed open from Orbit itself handed focus to \(String(describing: fake.focused))")
  }

  /// While a window exists Orbit never leaves `.regular`, however inactive: behind other apps,
  /// not key, occluded or minimized. Resign-active only matters after the last close.
  static func staysRegularWhileWindowExists() throws {
    let fake = FakePresence()
    let presence = fake.presence
    presence.willOpenWindow(frontmost: otherApp)
    let window = makeWindow()
    presence.didOpenWindow(window)
    for active in [false, true, false] {
      fake.active = active
      presence.appDidResignActive()
    }
    try require(fake.applied == [.regular] && fake.focused.isEmpty,
                "an inactive Library changed \(fake.applied.map(\.rawValue)), focus \(fake.focused)")

    // Minimized: not visible, but still the user's window. Reopening it (Dock click, menu) is
    // tracked, not taken for a failed open, and it is brought forward.
    let minimized = MinimizedWindow(contentRect: NSRect(x: -5000, y: -5000, width: 300, height: 200),
                                    styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    minimized.isReleasedWhenClosed = false
    try require(!minimized.isVisible && AppPresence.exists(minimized), "the minimized stand-in is not minimized")
    window.close()
    presence.willOpenWindow(frontmost: otherApp)
    presence.didOpenWindow(minimized)
    spin()
    fake.active = false
    presence.appDidResignActive()
    try require(fake.applied == [.regular] && fake.focused.isEmpty && presence.openWindowCount == 1,
                "a minimized Library changed \(fake.applied.map(\.rawValue)), focus \(fake.focused)")
    let activationFake = FakeActivation()
    let activation = AppActivation(effects: activationFake.effects())
    activation.bringForward(minimized)
    activationFake.step()
    try require(activationFake.events == ["front", "activate", "key"],
                "reopening a minimized Library ran \(activationFake.events), not a full activation")
    minimized.close()
    spin()
    try require(fake.applied == [.regular, .accessory], "closing the minimized Library applied \(fake.applied.map(\.rawValue))")
  }

  /// ⌘Q with the Library open: the app quits; presence neither switches the policy nor hands focus
  /// away on the way out (the resign-active that quitting sends finds a window still open).
  static func quitWhileOpen() throws {
    let fake = FakePresence()
    let presence = fake.presence
    presence.willOpenWindow(frontmost: otherApp)
    let window = makeWindow()
    presence.didOpenWindow(window)
    presence.appDidResignActive()
    spin()
    try require(fake.applied == [.regular] && fake.focused.isEmpty,
                "⌘Q with the Library open applied \(fake.applied.map(\.rawValue)), focus \(fake.focused)")
    window.close()
    spin()
  }

  /// Fake activation effects with a manual clock: records each step and runs scheduled steps on demand.
  final class FakeActivation {
    var events: [String] = []
    var logs: [String] = []
    var active = false
    var queue: [(TimeInterval, @MainActor () -> Void)] = []

    func effects() -> AppActivation.Effects {
      AppActivation.Effects(
        isActive: { [unowned self] in active },
        activate: { [unowned self] in events.append("activate") },
        forceActivate: { [unowned self] in events.append("force") },
        front: { [unowned self] _, key in events.append(key ? "key" : "front") },
        after: { [unowned self] delay, block in queue.append((delay, block)) },
        log: { [unowned self] in logs.append($0) }
      )
    }

    /// Runs the next scheduled step; returns its delay.
    @MainActor @discardableResult
    func step() -> TimeInterval? {
      guard !queue.isEmpty else { return nil }
      let (delay, block) = queue.removeFirst()
      block()
      return delay
    }
  }

  static func activationSequence() throws {
    // Accepted on the first try: front now, activate + key on the next turn, no retry.
    var fake = FakeActivation()
    var activation = AppActivation(effects: fake.effects())
    let window = makeWindow()
    activation.bringForward(window)
    try require(fake.events == ["front"], "opening fronted \(fake.events) before the policy switch landed")
    try require(fake.step() == 0, "activation was not deferred to the next run-loop turn")
    try require(fake.events == ["front", "activate", "key"], "deferred step ran \(fake.events)")
    fake.active = true
    try require(fake.step() == AppActivation.retryDelay, "no activation check after the retry delay")
    try require(fake.events == ["front", "activate", "key"] && fake.queue.isEmpty,
                "an accepted activation was retried: \(fake.events)")

    // Refused (opened from the status-item menu while another app is active): one forced retry.
    fake = FakeActivation()
    activation = AppActivation(effects: fake.effects())
    activation.bringForward(window)
    while fake.step() != nil {}
    try require(fake.events == ["front", "activate", "key", "force", "key"],
                "a refused activation ran \(fake.events), not one forced retry")
    try require(fake.logs.last == "library activation: still inactive", "no log for a failed retry: \(fake.logs)")

    // A second request (reopen, ⌘, while opening) supersedes the first: one activation, not two.
    fake = FakeActivation()
    activation = AppActivation(effects: fake.effects())
    activation.bringForward(window)
    activation.bringForward(window)
    fake.active = true
    while fake.step() != nil {}
    try require(fake.events.filter { $0 == "activate" }.count == 1, "two quick requests activated \(fake.events)")

    // Closed before the deferred step (⌘W straight away): nothing activates a closed window.
    fake = FakeActivation()
    activation = AppActivation(effects: fake.effects())
    activation.bringForward(window)
    window.close()
    while fake.step() != nil {}
    try require(fake.events == ["front"], "a closed window was still activated: \(fake.events)")
    activation.bringForward(nil)
    activation.bringForward(window)
    try require(fake.queue.isEmpty, "a missing or closed window scheduled activation")
  }

  /// The entry points' shared order: policy, then show, then front; the deferred activation after.
  static func openOrder() throws {
    var events: [String] = []
    let fake = FakeActivation()
    let activation = AppActivation(effects: fake.effects())
    let presence = AppPresence(apply: { events.append("policy \($0 == .regular ? "regular" : "accessory")") },
                               returnFocus: { _ in }, isActive: { false })
    var window: NSWindow?
    presence.openWindow(frontmost: nil, activation: activation) {
      events.append("show")
      window = makeWindow()
      return window
    }
    events += fake.events
    try require(events == ["policy regular", "show", "front"], "opening ran \(events)")
    fake.step()
    try require(fake.events == ["front", "activate", "key"], "the next turn ran \(fake.events)")
    window?.close()
    spin()

    // A bench off-screen run passes no activation: tracked, but nothing fronted or activated.
    events = []
    presence.openWindow(frontmost: nil, activation: nil) {
      events.append("show")
      return makeWindow()
    }
    try require(events == ["policy regular", "show"] && fake.events == ["front", "activate", "key"] && presence.openWindowCount == 1,
                "a bench open ran \(events)")
  }

  /// Reopening around ⌘W: before the deferred close has run, and after it but before Orbit has
  /// resigned active (still in ⌘-Tab).
  static func reopenRace() throws {
    let fake = FakePresence()
    let presence = fake.presence
    let other = otherApp

    presence.willOpenWindow(frontmost: other)
    let first = makeWindow()
    presence.didOpenWindow(first)
    // ⌘W, then reopen before the deferred close has run.
    first.close()
    presence.willOpenWindow(frontmost: NSRunningApplication.current)
    let second = makeWindow()
    presence.didOpenWindow(second)
    spin()
    try require(fake.applied == [.regular], "reopening during the close applied \(fake.applied.map(\.rawValue))")
    try require(fake.focused.isEmpty, "reopening during the close handed focus away")

    // Close, then reopen before resigning (Orbit is still frontmost: the hand-back is
    // asynchronous): no flip at all, and the next close returns to the same app.
    second.close()
    spin()
    try require(fake.applied == [.regular] && presence.awaitingResign && fake.focused.count == 1 && fake.focused[0] === other,
                "closing after a reopen applied \(fake.applied.map(\.rawValue)), focus \(fake.focused)")
    presence.willOpenWindow(frontmost: NSRunningApplication.current)
    try require(!presence.awaitingResign, "a reopen before resigning left the switch to accessory pending")
    let third = makeWindow()
    presence.didOpenWindow(third)
    presence.appDidResignActive()
    try require(fake.applied == [.regular], "reopening before resigning flipped the policy: \(fake.applied.map(\.rawValue))")
    third.close()
    spin()
    try require(fake.focused.count == 2 && fake.focused[1] === other,
                "reopening right after ⌘W lost the app to return to: \(fake.focused)")
    presence.appDidResignActive()
    try require(fake.applied == [.regular, .accessory], "the final close and resign applied \(fake.applied.map(\.rawValue))")

    // Resign before the deferred close has run (⌘W, then ⌘-Tab at once): accessory, no hand-back.
    fake.reset()
    presence.willOpenWindow(frontmost: other)
    let fourth = makeWindow()
    presence.didOpenWindow(fourth)
    fourth.close()
    fake.active = false
    presence.appDidResignActive()
    spin()
    try require(fake.applied == [.regular, .accessory] && fake.focused.isEmpty && !presence.awaitingResign,
                "⌘W then an immediate switch applied \(fake.applied.map(\.rawValue)), focus \(fake.focused)")
  }

  static func mainMenu() throws {
    let main = OrbitMainMenu(openSettings: {})
    let titles = main.menu.items.map(\.title)
    try require(titles == ["Orbit", "File", "Edit", "Window"], "menu bar is \(titles)")
    var keys: [String: NSMenuItem] = [:]
    for top in main.menu.items {
      for item in top.submenu?.items ?? [] where !item.keyEquivalent.isEmpty {
        let mods = item.keyEquivalentModifierMask.intersection([.command, .shift, .option, .control])
        try require(mods == .command, "\(item.title) uses modifiers \(mods.rawValue)")
        try require(keys[item.keyEquivalent] == nil, "⌘\(item.keyEquivalent) is used twice")
        keys[item.keyEquivalent] = item
      }
    }
    let expected = ["q": "Quit Orbit", "w": "Close", "m": "Minimize", ",": "Settings…",
                    "c": "Copy", "v": "Paste", "x": "Cut", "a": "Select All", "z": "Undo"]
    for (key, title) in expected {
      try require(keys[key]?.title == title, "⌘\(key) is \(keys[key]?.title ?? "missing"), not \(title)")
    }
    // The notch panels handle ⌘1–9, ⌘P, ⌘Y and ⌘⌫ themselves; a menu item would take them first.
    for key in ["p", "y", "\u{8}", "\u{7f}"] + (1...9).map(String.init) {
      try require(keys[key] == nil, "the main menu takes ⌘\(key), a notch panel shortcut")
    }
    // With no window to act on, ⌘W and ⌘M are disabled; Quit and Settings are not.
    for (key, enabled) in [("w", false), ("m", false), ("q", true), (",", true)] {
      guard let item = keys[key] else { continue }
      try require(main.validateMenuItem(item) == enabled, "⌘\(key) enabled = \(!enabled) with no window")
    }
  }

  static func main() {
    do {
      try statusItem()
      try activationPolicy()
      try latestPasteTarget()
      try activationSequence()
      try openOrder()
      try staysRegularWhileWindowExists()
      try quitWhileOpen()
      try reopenRace()
      try mainMenu()
      print("PASS AppPresenceAppProbe: status item, activation policy (close → resign → accessory), stays regular while a window exists (inactive, minimized), ⌘Q, activation sequence, open order, reopen races, main menu")
      exit(EXIT_SUCCESS)
    } catch {
      print("FAIL AppPresenceAppProbe: \(error)")
      exit(EXIT_FAILURE)
    }
  }
}
