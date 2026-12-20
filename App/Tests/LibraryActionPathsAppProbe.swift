import AppKit
import ClipCore
import ClipCoreTestSupport

/// Nothing the Library could do may disappear: Copy, Save, Save As, Plain Text, Export .txt, Reveal,
/// Change and Pin are each reached by mouse, by keyboard and by VoiceOver, as a control or in the row's
/// menu. Also: Return copies, Control-Return opens that menu, Escape clears the search first.
/// Synthetic clips, a private store and off-screen windows only.
@main
@MainActor
enum LibraryActionPathsAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static func require(_ ok: Bool, _ what: String) throws { if !ok { throw Failure(description: what) } }
  static func wait(_ what: String, _ ok: () -> Bool) async throws {
    for _ in 0..<100 { if ok() { return }; try await Task.sleep(for: .milliseconds(30)) }
    throw Failure(description: "Timed out: \(what)")
  }
  static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try await run()
      print("Library action paths: eight actions by mouse, keyboard and VoiceOver, Return, Control-Return and Escape passed.")
    } catch {
      print("Library action paths probe failed: \(error)")
      exit(1)
    }
  }

  /// Runs `body` as if the system's keyboard navigation setting were on, in this process only.
  static func withKeyboardNavigation<T>(_ body: () -> T) -> T? {
    guard let method = class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.isFullKeyboardAccessEnabled)) else { return nil }
    let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
    let original = method_setImplementation(method, imp_implementationWithBlock(yes))
    defer { method_setImplementation(method, original) }
    return body()
  }

  static func run() async throws {
    let folder = try makeTemporaryStoreDirectory("library-action-paths")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store"))
    for i in 1...4 {
      _ = try store.ingest(RecordingSnapshot(changeCount: i, [(PasteboardTypes.plainText, .text("Synthetic secret \(i)"))]),
                           context: CaptureContext(frontmostAppBundleID: "com.example.notes", now: Date(timeIntervalSince1970: 1_765_000_000 + Double(i))))
    }
    let suite = "orbit-action-paths-\(UUID())", defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    settings.values.secureTextExportDirectory = folder.path
    settings.values.imageExportDirectory = folder.path
    var copies: [(ItemID, Bool)] = [], menus: [ItemID] = []
    LibraryWindow.probeMoreMenu = { menus.append($0) }
    defer { LibraryWindow.probeMoreMenu = nil }
    let library = LibraryWindow()
    defer { library.close() }
    library.show(store: store, settings: settings, onCopy: { id, plain, done in copies.append((id, plain)); done(.init(result: .copiedOnly)) }, onStoreMutated: {})
    guard let window = library.activeWindow, let content = window.contentView, let model = library.activeModel,
          let feed = library.probeController?.probeFeedTable else { throw Failure(description: "No Library") }
    window.setContentSize(NSSize(width: 1340, height: 820))
    try await wait("the clips") { model.items.count == 4 && model.selectedTextPreview != nil }
    content.layoutSubtreeIfNeeded()
    let item = model.items[1]
    model.selectItem(item)
    try await wait("the clip") { model.selectedID == item.id && !model.isLoadingDetail }
    content.layoutSubtreeIfNeeded()

    // The row's menu, as a right-click on it builds it.
    let row = feed.rect(ofRow: 1), at = feed.convert(NSPoint(x: row.midX, y: row.midY), to: nil)
    func menu() throws -> NSMenu {
      let event = NSEvent.mouseEvent(with: .rightMouseDown, location: at, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                     context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
      guard let menu = feed.menu(for: event) else { throw Failure(description: "A right-click on a row opens no menu") }
      return menu
    }
    _ = try menu()

    // The keyboard's and VoiceOver's way to that menu.
    func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
      window.makeFirstResponder(feed)
      feed.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                          context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: code)!)
    }
    press(36, .control)
    try require(menus == [item.id] && copies.isEmpty, "Control-Return did not open the row's menu")
    press(36)
    try require(copies.map(\.0) == [item.id] && menus.count == 1, "Return did not copy the clip")
    guard let cell = feed.view(atColumn: 0, row: 1, makeIfNecessary: false),
          let stop = (cell.accessibilityChildren() ?? []).compactMap({ $0 as? NSAccessibilityElement }).first(where: { $0.accessibilityRole() == .cell }),
          let more = stop.accessibilityCustomActions()?.first(where: { $0.name.hasPrefix("More actions") }) else { throw Failure(description: "VoiceOver has no More action") }
    _ = more.handler?()
    try require(menus == [item.id, item.id], "VoiceOver's More did not open the row's menu")

    // Each action: its control, if it has one, and its place in the menu, if it has one.
    let actions: [(String, String?, String?)] = [
      ("Copy", "Copy", "Copy"), ("Save", "Save .txt", "Save to Secure .txt Folder"), ("Save As", "Save As…", "Save Text As…"),
      ("Plain Text", nil, "Copy as Plain Text"), ("Export .txt", "Export text clips", nil), ("Reveal", "Reveal", nil),
      ("Change", "Change", nil), ("Pin", "Pin", "Pin")]
    for (name, control, entry) in actions {
      var mouse = false, keyboard = false, voice = false
      if let control, let button = all(content).compactMap({ $0 as? NSButton }).first(where: {
        ($0.accessibilityLabel() == control || $0.title == control) && !$0.isHiddenOrHasHiddenAncestor }) {
        let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        let hit = content.superview.flatMap { $0.hitTest($0.convert(center, from: nil)) }
        mouse = button.isEnabled && hit === button && button.action != nil
        keyboard = withKeyboardNavigation { button.canBecomeKeyView && button.acceptsFirstResponder } ?? false
        voice = button.isAccessibilityElement() && button.accessibilityRole() == .button && !(button.accessibilityLabel() ?? "").isEmpty
      }
      if let entry, try menu().items.contains(where: { $0.title == entry && $0.isEnabled && !$0.isHidden && $0.action != nil }) {
        mouse = true; keyboard = true; voice = true // the menu is reached all three ways, above
      }
      try require(mouse && keyboard && voice, "\(name) is out of reach: mouse \(mouse), keyboard \(keyboard), VoiceOver \(voice)")
    }
    // Every Library button keeps what OrbitButton promised: a name and the button role for VoiceOver, a
    // ring the size of the button, and no action at all while it is disabled.
    let buttons = all(content).compactMap { $0 as? StudyButton }.filter { !$0.isHiddenOrHasHiddenAncestor }
    try require(buttons.count >= 8, "Only \(buttons.count) Library buttons")
    for button in buttons {
      try require(button.isAccessibilityElement() && button.accessibilityRole() == .button && !(button.accessibilityLabel() ?? "").isEmpty,
                  "A button is unnamed for VoiceOver: \(button.title)")
      try require(button.focusRingMaskBounds == button.bounds, "\(button.accessibilityLabel() ?? ""): its ring is not the button")
      let wasEnabled = button.isEnabled, run = button.run
      var ran = false
      button.run = { ran = true }
      button.isEnabled = false
      let pressed = button.accessibilityPerformPress()
      let taken = withKeyboardNavigation { button.canBecomeKeyView } ?? true
      button.isEnabled = wasEnabled
      button.run = run
      try require(!pressed && !ran && !taken, "\(button.accessibilityLabel() ?? ""): a disabled button acted or took focus")
    }
    // Increase Contrast: secondary text and separators move toward full ink, as main's tokens do.
    func contrast(_ a: NSColor, _ b: NSColor) -> Double {
      func lum(_ c: NSColor) -> Double {
        let c = c.usingColorSpace(.sRGB)!
        func f(_ v: CGFloat) -> Double { let v = Double(v); return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * f(c.redComponent) + 0.7152 * f(c.greenComponent) + 0.0722 * f(c.blueComponent)
      }
      let x = lum(a), y = lum(b)
      return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
    for base in [StudyPalette.light, .night, .historyNight] {
      let strong = base.strengthened()
      for (name, weak, firm) in [("muted", base.muted, strong.muted), ("dim", base.dim, strong.dim), ("danger", base.danger, strong.danger),
                                 ("date red", base.dateRed, strong.dateRed), ("sidebar", base.sideMuted, strong.sideMuted)] {
        try require(contrast(firm, base.paper) > contrast(weak, base.paper) || (name == "sidebar" && contrast(firm, base.paper) >= 4.5),
                    "Increase Contrast does not strengthen \(name) in the Classic palette")
      }
    }

    // The ones that open no panel really act.
    func choose(_ title: String) throws {
      guard let entry = try menu().items.first(where: { $0.title == title }), let action = entry.action else { throw Failure(description: "No \(title) in the menu") }
      _ = NSApp.sendAction(action, to: entry.target, from: entry)
    }
    copies = []
    try choose("Copy as Plain Text")
    try require(copies.count == 1 && copies[0] == (item.id, true), "Copy as Plain Text did not copy plain text")
    try choose("Pin")
    try await wait("the pin") { (try? store.summary(item.id).isPinned) == true }
    let secure = ClipboardExporter.ownedSecureDirectory(for: folder)
    func saved() -> Int { ((try? FileManager.default.contentsOfDirectory(atPath: secure.path)) ?? []).filter { $0.hasSuffix(".txt") }.count }
    try choose("Save to Secure .txt Folder")
    try await wait("the saved text") { saved() == 1 }
    guard let export = all(content).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityLabel() == "Export text clips" }) else { throw Failure(description: "No Export") }
    _ = export.sendAction(export.action, to: export.target)
    try await wait("the export") { saved() == 2 }

    // Escape clears a search first, and only then is free to do anything else.
    guard let field = all(content).compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable && $0.accessibilityLabel() == "Search clips" }),
          window.makeFirstResponder(field), let editor = window.firstResponder as? NSTextView else { throw Failure(description: "No search field") }
    editor.insertText("secret 2", replacementRange: NSRange(location: NSNotFound, length: 0))
    try await wait("the search") { model.query == "secret 2" }
    editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
    try await wait("Escape to clear the search") { model.query.isEmpty && field.stringValue.isEmpty }
    try require(library.activeWindow === window, "Escape closed the Library")
    try require(!all(content).contains { ($0.accessibilityLabel() ?? "").contains("secret") && !($0 is NSTextField) }, "A label carries clip text")
  }
}
