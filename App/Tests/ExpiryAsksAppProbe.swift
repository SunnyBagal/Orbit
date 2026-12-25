import AppKit
import ClipCore
import ClipCoreTestSupport

/// Turning on "Expire older unpinned items" deletes nothing before the person has seen the number of
/// days, and of clips, and pressed Turn On. Synthetic text, own stores and defaults.
@main @MainActor
enum ExpiryAsksAppProbe {
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
  static func all(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(all) }

  @MainActor final class Rig {
    let suite = "orbit-expiry-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService
    let settings: AppSettings, hover = HoverInteraction(onLeave: {}), page = SettingsWindow()
    var window: NSWindow { page.window! }

    /// One clip a day, the last one now. The oldest is pinned.
    init(clips: Int, width: CGFloat = 640) throws {
      defaults = UserDefaults(suiteName: suite)!
      store = try ClipStore(directory: makeTemporaryStoreDirectory("expiry"))
      for n in 0..<clips {
        let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic \(n)"))])
        _ = try store.ingest(snapshot, context: CaptureContext(now: Date(timeIntervalSinceNow: Double(n + 1 - clips) * 86_400)))
      }
      if let oldest = try store.page(.text, limit: 200).items.last, clips > 1 { try store.pin(oldest.id) }
      settings = AppSettings(defaults: defaults)
      settings.connect(store: store, hover: hover)
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
      capture.start()
      OrbitSettingsViewController.lastSelectedTab = .history
      page.prepareWindow(settings: settings)
      window.setFrameOrigin(NSPoint(x: -5_000, y: -5_000))
      window.setContentSize(NSSize(width: width, height: 560))
      window.layoutIfNeeded()
      holdSheets()
    }
    var left: Int { (try? store.page(.text, limit: 200).items.count) ?? -1 }
    var toggle: NSSwitch? { all(window.contentView!).compactMap { $0 as? NSSwitch }.first { $0.accessibilityLabel() == "Expire older unpinned items" } }
    /// The panel that the page handed over, until the page ends it.
    private(set) var sheet: NSPanel?
    private var ended: (() -> Void)?
    /// How often a sheet was opened, and ended by the page itself.
    private(set) var opened = 0, finished = 0
    private func holdSheets() {
      ExpirySheet.begin = { [unowned self] _, panel, done in sheet = panel; ended = done; opened += 1 }
      ExpirySheet.finish = { [unowned self] _, panel in
        guard panel === sheet else { return }
        let done = ended
        (sheet, ended) = (nil, nil)
        finished += 1
        done?()
      }
    }
    var parts: [NSView] { sheet?.contentView.map(all) ?? [] }
    var field: NSTextField? { parts.compactMap { $0 as? NSTextField }.first { $0.isEditable } }
    func button(_ name: String) -> OrbitPillButton? { parts.compactMap { $0 as? OrbitPillButton }.first { $0.accessibilityLabel() == name } }
    var words: String { parts.compactMap { $0 as? NSTextField }.map(\.stringValue).first { $0.contains("older") && $0 != "Expire older unpinned items" } ?? "" }
    func press() async { toggle?.performClick(nil); await counted() }
    func counted() async { for _ in 0..<100 where button("Turn On")?.isEnabled != true { await pause(0.02) } }
    func type(_ text: String) {
      guard let sheet, let field else { return }
      sheet.makeFirstResponder(field)
      field.currentEditor()?.selectAll(nil)
      (field.currentEditor() as? NSTextView)?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }
    func key(_ code: UInt16, _ chars: String) {
      guard let sheet, let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: sheet.windowNumber,
                                                    context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { return }
      sheet.sendEvent(event)
    }
    func end() { window.close(); capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  static func run() async throws {
    // What an older or damaged preference file can hold.
    let suite = "orbit-expiry-old-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    for (saved, wanted) in [(0, nil), (-5, nil), (45, 45)] as [(Int, Int?)] {
      let data = try PropertyListSerialization.data(fromPropertyList: ["expireAfterDays": saved], format: .binary, options: 0)
      defaults.set(data, forKey: "OrbitSettings")
      let read = AppSettings(defaults: defaults).values.expireAfterDays
      check(read == wanted, "a saved \(saved) is read as \(wanted.map(String.init) ?? "off")", "\(read.map(String.init) ?? "off")")
    }
    defaults.set(try PropertyListSerialization.data(fromPropertyList: ["plainTextDefault": true], format: .binary, options: 0), forKey: "OrbitSettings")
    check(AppSettings(defaults: defaults).values.expireAfterDays == nil, "settings from before Expire leave it off")
    let typed = AppSettings(defaults: defaults)
    typed.values.expireAfterDays = 180
    typed.values.expireAfterDays = 0
    check(typed.values.expireAfterDays == 180, "0 typed later isn’t taken for 1 day", "\(typed.values.expireAfterDays ?? 0)")
    defaults.removePersistentDomain(forName: suite)

    var rig = try Rig(clips: 120)
    await rig.capture.drain()
    check(rig.left == 120, "control: 120 clips, a day apart", "\(rig.left)")
    await rig.press()
    await pause(3); await rig.capture.drain()
    check(rig.left == 120 && rig.settings.values.expireAfterDays == nil, "the switch alone deletes nothing", "\(rig.left) left")
    guard rig.sheet != nil else { check(false, "the switch asks for the days"); rig.end(); return }
    check(rig.field?.stringValue == "30" && rig.words.hasPrefix("89 clips"), "it asks, with 30 filled in and the clips that would go", rig.words)
    check(rig.toggle?.state == .off, "the switch shows off meanwhile")
    let line = rig.parts.compactMap { $0 as? NSTextField }.first { $0.stringValue == rig.words }
    // VoiceOver meets a text field as its cell.
    check(line?.cell?.accessibilityRole() == .staticText && line?.cell?.accessibilityValue() as? String == rig.words && rig.field?.accessibilityHelp() == rig.words, "VoiceOver reads the line, also from the field")

    rig.key(36, "\r"); await pause(0.2)
    check(rig.sheet != nil && rig.settings.values.expireAfterDays == nil, "Return doesn’t turn it on while clips would go")
    rig.key(36, "\r"); await pause(0.2)
    check(rig.sheet != nil && rig.settings.values.expireAfterDays == nil, "…nor does a second Return")
    rig.type("100")
    check(rig.button("Turn On")?.isEnabled == false, "Turn On waits for the new count")
    await rig.counted()
    check(rig.words.hasPrefix("19 clips"), "the count follows the number", rig.words)
    rig.type("0")
    await pause(0.2)
    check(rig.button("Turn On")?.isEnabled == false, "0 days can’t be turned on")
    rig.type("118"); await rig.counted()
    check(rig.words.hasPrefix("1 clip is"), "one clip is one clip", rig.words)
    rig.key(53, "\u{1b}"); await pause(0.6)
    check(rig.sheet == nil && rig.settings.values.expireAfterDays == nil && rig.toggle?.state == .off, "Escape leaves it off")

    await rig.press()
    rig.button("Cancel")?.onPress?(); await pause(0.6)
    check(rig.sheet == nil && rig.settings.values.expireAfterDays == nil, "Cancel leaves it off")

    await rig.press(); rig.type("180"); await rig.counted()
    check(rig.words.hasPrefix("No unpinned clips"), "180 days: nothing goes", rig.words)
    rig.key(36, "\r"); await pause(3); await rig.capture.drain()
    check(rig.settings.values.expireAfterDays == 180 && rig.left == 120 && rig.toggle?.state == .on, "then Return turns it on, and all clips stay", "\(rig.left) left")

    rig.settings.values.expireAfterDays = nil
    rig.window.close(); rig.page.prepareWindow(settings: rig.settings)
    rig.window.setFrameOrigin(NSPoint(x: -5_000, y: -5_000)); rig.window.layoutIfNeeded()
    await rig.press()
    for name in ["Cancel", "Turn On"] {
      rig.key(48, "\t")
      check(rig.sheet?.firstResponder === rig.button(name), "Tab reaches \(name)")
    }
    rig.key(49, " "); await pause(3); await rig.capture.drain()
    check(rig.settings.values.expireAfterDays == 30 && rig.left == 31, "Turn On with Space: the older clips go and the pin stays", "\(rig.left) left")
    check(rig.store.settings.ageLimit == 30 * 86_400, "the store has the limit")
    let again = AppSettings(defaults: rig.defaults)
    check(again.values.expireAfterDays == 30, "a restart keeps the number")
    check(rig.opened == 4 && rig.finished == 4, "Escape, Cancel, Return and Turn On each ended their sheet", "\(rig.opened) opened, \(rig.finished) ended")
    rig.end()

    rig = try Rig(clips: 40)
    await rig.press()
    let asked = rig.sheet
    check(asked?.preventsApplicationTerminationWhenModal == false, "the sheet doesn’t hold up Quit")
    rig.window.close(); await pause(0.6)
    check(rig.settings.values.expireAfterDays == nil && rig.sheet == nil && rig.finished == 1, "closing Settings ends the sheet and leaves it off")
    check(AppSettings(defaults: rig.defaults).values.expireAfterDays == nil && rig.store.settings.ageLimit == nil, "…also after a restart")

    // The store changes while the sheet is open: 9 clips would go, and then one of them is pinned.
    rig.page.prepareWindow(settings: rig.settings)
    rig.window.setFrameOrigin(NSPoint(x: -5_000, y: -5_000)); rig.window.layoutIfNeeded()
    await rig.press()
    check(rig.words.hasPrefix("9 clips"), "control: 9 clips would go", rig.words)
    let pinned = try rig.store.page(.text, limit: 200).items[35].id
    try rig.store.pin(pinned)
    rig.button("Turn On")?.onPress?(); await pause(3); await rig.capture.drain()
    let kept = try rig.store.page(.text, limit: 200).items
    check(rig.settings.values.expireAfterDays == 30 && kept.count == 32 && kept.filter(\.isPinned).count == 2 && kept.contains { $0.id == pinned },
          "a clip pinned while the sheet is open stays", "\(kept.count) left")
    rig.end()

    // The narrowest Settings window, both directions.
    rig = try Rig(clips: 40, width: 540)
    await rig.press()
    for rtl in [false, true] {
      guard let body = rig.sheet?.contentView else { check(false, "a sheet at 540"); break }
      body.userInterfaceLayoutDirection = rtl ? .rightToLeft : .leftToRight
      body.needsLayout = true
      body.layoutSubtreeIfNeeded()
      let shown = body.subviews.filter { !$0.isHidden && !String(describing: type(of: $0)).contains("Backdrop") }
      let inside = shown.allSatisfy { body.bounds.contains($0.frame) }
      let apart = shown.indices.allSatisfy { i in shown.indices.allSatisfy { i == $0 || !shown[i].frame.intersects(shown[$0].frame) } }
      let whole = shown.compactMap { $0 as? NSTextField }.allSatisfy {
        $0.sizeThatFits(NSSize(width: $0.frame.width, height: .greatestFiniteMagnitude)).height <= $0.frame.height + 0.5
      }
      let on = rig.button("Turn On")?.frame.midX ?? 0
      check(inside && apart && whole && (on < body.bounds.midX) == rtl && body.bounds.width <= rig.window.frame.width,
            "it fits the narrowest window, \(rtl ? "right to left" : "left to right")", "inside=\(inside) apart=\(apart) whole=\(whole)")
      if let folder = ProcessInfo.processInfo.environment["TMPDIR"], let rep = body.bitmapImageRepForCachingDisplay(in: body.bounds) {
        body.cacheDisplay(in: body.bounds, to: rep)
        let file = URL(fileURLWithPath: folder).appendingPathComponent("expiry-\(rtl ? "rtl" : "ltr").png")
        try? rep.representation(using: .png, properties: [:])?.write(to: file)
        print("picture \(file.path)")
      }
    }
    rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try await run() } catch { print("STOPPED \(type(of: error))"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
