import AppKit
import ClipCore
import ClipCoreTestSupport

/// ⌘ keys in the Library and in Settings, also with Caps Lock on. Caps Lock, Fn, the keypad and ⌦ put
/// flags of their own on a key press, and Caps Lock can make its letter a capital.
/// Synthetic clips, own store and defaults, offscreen. The key presses go to the window only.
@main @MainActor
enum LibraryCapsLockAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0, copied = 0
  static let library = LibraryWindow()

  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func wait(_ what: String, _ ok: () -> Bool) async throws {
    for _ in 0..<500 { if ok() { return }; try await Task.sleep(for: .milliseconds(10)) }
    throw Failure(what: what)
  }
  @discardableResult
  static func press(_ code: UInt16, _ letter: String, _ flags: NSEvent.ModifierFlags) -> Bool {
    let window = library.activeWindow!
    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                 context: nil, characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code)!
    return window.contentView!.performKeyEquivalent(with: event)
  }

  static func run() async throws {
    let suite = "orbit-caps-lock-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("caps-lock")), settings = AppSettings(defaults: defaults)
    for i in 1...4 {
      _ = try store.ingest(RecordingSnapshot(changeCount: i, [(PasteboardTypes.plainText, .text("synthetic \(i)"))]),
                           context: CaptureContext(now: Date(timeIntervalSince1970: 1_800_000_000 + Double(i))))
    }
    settings.connect(store: store, hover: HoverInteraction(onLeave: {}))
    library.show(store: store, settings: settings, onCopy: { _, _, done in copied += 1; done(.init(result: .copiedOnly)) }, onStoreMutated: {})
    defer { library.close() }
    guard let window = library.activeWindow, let model = library.activeModel, let list = library.probeController?.probeFeedTable else { throw Failure(what: "no Library") }
    try await wait("the clips") { model.items.count == 4 && !model.isLoadingPage && model.selectedID != nil }

    let caps: NSEvent.ModifierFlags = [.command, .capsLock]
    // The last one is what macOS's Russian - PC gives with Caps Lock on, also under ⌘. This needs a Latin layout on the Mac.
    let russian = ["c": "С", "a": "Ф", "f": "А", "z": "Я", ",": "Б"]
    for (name, flags, capital) in [("⌘", NSEvent.ModifierFlags.command, false), ("⌘ with Caps Lock", caps, false), ("⌘ with Caps Lock, as a capital", caps, true),
                                   ("⌘ with Caps Lock, Russian - PC", caps, nil)] as [(String, NSEvent.ModifierFlags, Bool?)] {
      func letter(_ text: String) -> String { capital.map { $0 ? text.uppercased() : text } ?? russian[text]! }
      window.makeFirstResponder(list)
      let before = copied
      press(8, letter("c"), flags)
      check(copied == before + 1, "\(name): C copies", "\(copied - before) copies")
      press(0, letter("a"), flags)
      check(model.marks.marks.count == 4, "\(name): A checks every clip", "\(model.marks.marks.count) of 4")
      model.resetMarks()
      press(3, letter("f"), flags)
      check(window.firstResponder is NSTextView, "\(name): F goes to the search field")
      window.makeFirstResponder(list)
      press(51, "\u{7F}", flags)
      check(model.items.count == 3 && model.canUndoDelete, "\(name): Delete deletes the clip", "\(model.items.count) of 4 left")
      if !model.canUndoDelete, let first = model.items.first { model.delete(first) } // Z is checked by itself
      press(6, letter("z"), flags)
      check(!model.canUndoDelete, "\(name): Z takes the delete back")
      if model.canUndoDelete { model.undoPendingDelete() }
      try await wait("the clip is back") { model.items.count == 4 && !model.isLoadingPage && model.selectedID != nil }
      press(43, letter(","), flags)
      check(model.activeSection == .settings, "\(name): comma opens Settings")
      model.selectSection(.library)
      try await wait("Clipboard") { model.items.count == 4 && !model.isLoadingPage }
    }

    window.makeFirstResponder(list)
    press(117, "\u{F728}", [.command, .function])
    check(model.items.count == 3 && model.canUndoDelete, "⌘⌦, which always carries Fn, deletes the clip", "\(model.items.count) of 4 left")
    if model.canUndoDelete { model.undoPendingDelete() }
    try await wait("the clip is back") { model.items.count == 4 && !model.isLoadingPage && model.selectedID != nil }

    // Another modifier makes it another shortcut.
    window.makeFirstResponder(list)
    let before = copied
    for extra in [NSEvent.ModifierFlags.shift, .option, .control] {
      press(8, "c", [.command, extra]); press(0, "a", [.command, extra]); press(51, "\u{7F}", [.command, extra]); press(43, ",", [.command, extra])
    }
    check(copied == before && model.marks.marks.isEmpty && model.items.count == 4 && model.activeSection == .library, "control: with ⇧, ⌥ or ⌃ as well they do nothing")

    model.openSettingsSection()
    try await Task.sleep(for: .milliseconds(300))
    for (name, code, flags, n) in [("⌘3", UInt16(20), NSEvent.ModifierFlags.command, 3), ("⌘4 with Caps Lock", 21, caps, 4), ("⌘2 on the keypad", 84, [.command, .numericPad], 2)] {
      press(code, "\(n)", flags)
      check(OrbitSettingsViewController.lastSelectedTab.rawValue == n - 1, "Settings: \(name) opens section \(n)", "section \(OrbitSettingsViewController.lastSelectedTab.rawValue + 1)")
    }
    press(23, "5", [.command, .shift])
    check(OrbitSettingsViewController.lastSelectedTab.rawValue != 4, "control: ⇧⌘5 doesn't")
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do { try requireOrbitGuard(); try await run() } catch { check(false, "stopped", "\(error)") }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
