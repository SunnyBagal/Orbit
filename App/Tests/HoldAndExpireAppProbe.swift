import AppKit
import ClipCore
import ClipCoreTestSupport

/// While the limits are on hold, "Use These Limits" says what goes before anything does:
/// - the unpinned clips that the limits together remove now, and only after a yes;
/// - no question when nothing goes, and one without a number when it can't be counted;
/// - too-old clips aren't promised while the Mac's clock can't be trusted;
/// - Return and Escape are Cancel;
/// - a number still being typed counts first, and one that can't be read uses nothing.
/// Synthetic text, own stores and preferences. No sheet is shown.
@main
@MainActor
enum HoldAndExpireAppProbe {
  struct Failure: Error { let what: String }
  static var failed = 0

  static func check(_ ok: Bool, _ what: String, _ detail: String = "") {
    print((ok ? "ok    " : "FAULT ") + what + (detail.isEmpty ? "" : " (\(detail))"))
    if !ok { failed += 1 }
  }

  static func views(_ root: NSView) -> [NSView] { root.subviews.flatMap { [$0] + views($0) } }

  static func until(_ done: () -> Bool) async {
    for _ in 0..<150 where !done() { try? await Task.sleep(for: .milliseconds(20)) }
  }

  @MainActor final class Rig {
    let suite = "orbit-hold-" + UUID().uuidString, defaults: UserDefaults, settings: AppSettings
    let store: ClipStore, hover = HoverInteraction(onLeave: {}), owner = SettingsWindow()
    var asked = 0, yes = false, words = "", heldWhenAsked = false, alert: NSAlert?

    /// Settings on hold, and 120 clips, one a day up to now. The oldest is pinned.
    init(keep: Int, days: Int? = nil, opened: Bool = true, clockJumped: Bool = false) throws {
      defaults = UserDefaults(suiteName: suite)!
      var saved: [String: Any] = ["historyLimit": keep, "limitsOnHold": true]
      saved["expireAfterDays"] = days
      defaults.set(try PropertyListSerialization.data(fromPropertyList: saved, format: .binary, options: 0), forKey: "OrbitSettings")
      settings = AppSettings(defaults: defaults)
      let folder = try makeTemporaryStoreDirectory("hold-and-expire")
      if clockJumped {
        try "\(Date().timeIntervalSince1970 - 400 * 86_400)".write(to: folder.appendingPathComponent(".last-time"), atomically: true, encoding: .utf8)
      }
      store = try ClipStore(directory: folder, settings: settings.initialStoreSettings)
      for n in 0..<120 {
        _ = try store.ingest(RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic \(n)"))]),
                             context: CaptureContext(now: Date(timeIntervalSinceNow: Double(n - 119) * 86_400)))
      }
      if let oldest = try store.page(.text, limit: 200).items.last { try store.pin(oldest.id) }
      if opened { settings.connect(store: store, hover: hover) }
      OrbitSettingsViewController.lastSelectedTab = .history
      owner.prepareWindow(settings: settings)
      guard let page = owner.window?.contentViewController as? OrbitSettingsViewController else { throw Failure(what: "no Settings page") }
      page.askOnSheet = { [unowned self] alert, _ in
        asked += 1
        (self.alert, words, heldWhenAsked) = (alert, alert.informativeText, settings.values.limitsOnHold)
        return yes ? .alertSecondButtonReturn : .alertFirstButtonReturn
      }
      owner.window?.layoutIfNeeded()
    }

    var parts: [NSView] { owner.window?.contentView.map(views) ?? [] }
    var use: OrbitPillButton? { parts.compactMap { $0 as? OrbitPillButton }.first { $0.accessibilityLabel() == "Use These Limits" } }
    var held: Bool { settings.values.limitsOnHold }
    /// Runs the limits as a copy does, and counts what is left.
    func left() throws -> Int { _ = try store.evict(); return try store.libraryStats().totalItems }
    func press() async {
      let before = asked
      use?.onPress?()
      await until { asked > before || !held }
      try? await Task.sleep(for: .milliseconds(100))
      owner.window?.layoutIfNeeded()
    }
    func end() { owner.window?.close(); defaults.removePersistentDomain(forName: suite) }
  }

  static func theQuestion() async throws {
    let rig = try Rig(keep: 100)
    defer { rig.end() }
    check(try rig.left() == 120 && rig.use != nil, "control: on hold, nothing goes")
    await rig.press()
    check(rig.asked == 1 && rig.heldWhenAsked, "it asks before the limits count", "\(rig.asked) asked")
    check(rig.words.contains("19 clips"), "it says how many go, without the pin", rig.words.components(separatedBy: ".")[0])
    let left = try rig.left()
    check(rig.held && rig.use != nil && left == 120, "Cancel: still on hold, nothing goes", "\(left) left")
    keys(rig.alert)
    rig.yes = true
    await rig.press()
    let after = try rig.left()
    check(!rig.held && rig.use == nil && after == 101, "a yes: the limits count, and as many go as it said", "\(after) left")
  }

  /// Sends both keys to the alert's own panel, which is never shown.
  static func keys(_ alert: NSAlert?) {
    guard let alert, alert.buttons.count == 2 else { return check(false, "the question has two buttons") }
    final class Hit: NSObject { var title = ""; @MainActor @objc func press(_ sender: NSButton) { title = sender.title } }
    let hit = Hit()
    alert.layout()
    for button in alert.buttons { (button.target, button.action) = (hit, #selector(Hit.press)) }
    for (name, code, text) in [("Return", 36, "\r"), ("Escape", 53, "\u{1b}")] as [(String, UInt16, String)] {
      hit.title = ""
      if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: alert.window.windowNumber,
                                      context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) {
        alert.window.sendEvent(event)
      }
      check(hit.title == "Cancel", "\(name) is Cancel", hit.title)
    }
  }

  static func otherAnswers() async throws {
    let nothing = try Rig(keep: 1_000)
    await nothing.press()
    check(nothing.asked == 0 && !nothing.held, "nothing goes: no question, the limits count")
    nothing.end()

    let both = try Rig(keep: 100, days: 30)
    await both.press()
    check(both.words.contains("89 clips"), "two limits: the clips that they remove together", both.words.components(separatedBy: ".")[0])
    both.end()

    let jumped = try Rig(keep: 100, days: 30, clockJumped: true)
    jumped.yes = true
    await jumped.press()
    check(jumped.words.contains("19 clips") && !jumped.words.contains("89") && jumped.words.contains("clock"),
          "the clock jumped: too-old clips aren't promised", jumped.words)
    let left = try jumped.left()
    check(left == 101, "…and stay for now", "\(left) left")
    jumped.end()

    let closed = try Rig(keep: 100, opened: false)
    await closed.press()
    check(closed.asked == 1 && closed.held && closed.words.contains("couldn’t count"), "the history isn't open: it asks without a number",
          closed.words.components(separatedBy: ".")[0])
    closed.end()
  }

  /// A number that is typed but not entered counts with the press itself, however the button is pressed.
  static func typedNumber() async throws {
    for way in ["mouse", "VoiceOver"] {
      for (typed, wanted) in [("5000", 5_000), ("abc", 100)] {
        let rig = try Rig(keep: 100)
        defer { rig.end() }
        guard let window = rig.owner.window,
              let field = rig.parts.compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable && $0.stringValue == "100" })
        else { check(false, "\(way): the field is there"); continue }
        rig.yes = true
        window.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        (field.currentEditor() as? NSTextView)?.insertText(typed, replacementRange: NSRange(location: NSNotFound, length: 0))
        guard let use = rig.use, field.currentEditor()?.string == typed else { check(false, "\(way): the number is typed"); continue }
        if way == "mouse" {
          let landed = click(use, in: window)
          check(landed.isEmpty, "control: the click lands on the button", landed)
        } else { _ = use.accessibilityPerformPress() }
        try? await Task.sleep(for: .milliseconds(800))
        window.layoutIfNeeded()
        let left = try rig.left(), keeps = rig.settings.values.historyLimit
        if typed == "abc" {
          check(rig.held && rig.asked == 0 && keeps == wanted && left == 120, "\(way), not a number: nothing is used, nothing goes", "\(left) left")
        } else {
          check(!rig.held && rig.asked == 0 && keeps == wanted && left == 120, "\(way), 5000 typed: the press counts, with 5000",
                "keeps \(keeps), \(left) left, \(rig.held ? "on hold" : "in use")")
        }
      }
    }
  }

  /// A window that was never shown drops mouse events, so this does what a shown one does: it finds the view at the
  /// place, gives it the focus if it takes it, and sends it both events. A button that is gone by then gets no second one.
  /// The events come from the app's own queue, so that `currentEvent` is right. Returns why the click missed, or nothing.
  static func click(_ button: NSView, in window: NSWindow) -> String {
    button.scrollToVisible(button.bounds)
    let place = button.convert(NSPoint(x: 3, y: button.bounds.midY), to: nil) // beside the label, which never takes the focus
    guard let content = window.contentView, let frame = content.superview,
          let hit = content.hitTest(frame.convert(place, from: nil)), hit === button else { return "another view is at \(place)" }
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      guard let event = NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return "no event" }
      NSApp.postEvent(event, atStart: true)
      guard let taken = NSApp.nextEvent(matching: type == .leftMouseDown ? .leftMouseDown : .leftMouseUp, until: Date(), inMode: .default, dequeue: true),
            NSApp.currentEvent?.type == type else { return "the event didn't come back" }
      if type == .leftMouseDown {
        if hit.acceptsFirstResponder { window.makeFirstResponder(hit) }
        hit.mouseDown(with: taken)
      } else if hit.window === window {
        hit.mouseUp(with: taken)
      }
    }
    return ""
  }

  /// Turning Expire on while on hold deletes nothing yet, so its sheet promises nothing for now.
  static func expireOnHold() async throws {
    let rig = try Rig(keep: 1_000)
    let (begin, finish) = (ExpirySheet.begin, ExpirySheet.finish)
    var panel: NSPanel?, ended: (() -> Void)?
    ExpirySheet.begin = { (panel, ended) = ($1, $2) }
    ExpirySheet.finish = { _, _ in ended?(); ended = nil }
    defer { (ExpirySheet.begin, ExpirySheet.finish) = (begin, finish); rig.end() }
    rig.parts.compactMap { $0 as? NSSwitch }.first { $0.accessibilityLabel() == ExpirySheet.title }?.performClick(nil)
    func turnOn() -> OrbitPillButton? { panel?.contentView.map(views)?.compactMap { $0 as? OrbitPillButton }.first { $0.accessibilityLabel() == "Turn On" } }
    await until { turnOn()?.isEnabled == true }
    guard let content = panel?.contentView, let button = turnOn() else { return check(false, "the switch asks for the days") }
    let words = views(content).compactMap { ($0 as? NSTextField)?.stringValue }
    check(words.contains { $0.contains("until you choose Use These Limits") } && !words.contains { $0.contains("when you turn this on") },
          "Expire's sheet says that it starts with Use These Limits")
    button.onPress?()
    await until { rig.settings.values.expireAfterDays != nil }
    let left = try rig.left()
    check(rig.settings.values.expireAfterDays == 30 && rig.held && left == 120, "turned on: still on hold, nothing goes", "\(left) left")
  }

  static func runAll() async {
    for (name, run) in [("The question", theQuestion), ("Other answers", otherAnswers), ("A typed number", typedNumber),("Expire on hold", expireOnHold)] as [(String, @MainActor () async throws -> Void)] {
      do { try await run() } catch { check(false, "\(name) stopped", "\(error)") }
    }
  }

  /// Not an async main: a posted event stops its run loop, and the probe would end there without a word.
  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    var done = false
    Task { await runAll(); done = true }
    while !done { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02)) }
    print(failed == 0 ? "Hold and expire: every check passed." : "Hold and expire: \(failed) checks failed.")
    if failed > 0 { exit(1) }
  }
}
