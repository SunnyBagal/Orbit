import AppKit
import Carbon.HIToolbox
import ClipCore
import ClipCoreTestSupport

/// ⌘ shortcuts on other keyboard layouts, pressed as macOS's own layout tables give them: the letter that the
/// key types under ⌘, and the one it types without. No layout is chosen or turned on.
/// Synthetic clips, own store and defaults, offscreen.
@main @MainActor
enum KeyboardLayoutsAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0, copied = 0
  static let library = LibraryWindow(), hub = OrbitWorkspace.shared

  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func wait(_ what: String, _ ok: () -> Bool) async throws {
    for _ in 0..<500 { if ok() { return }; try await Task.sleep(for: .milliseconds(10)) }
    throw Failure(what: what)
  }

  struct Layout {
    let name: String, table: Data
    func text(_ code: UInt16, _ mods: Int) -> String {
      var dead: UInt32 = 0, count = 0, out = [UniChar](repeating: 0, count: 4)
      table.withUnsafeBytes {
        _ = UCKeyTranslate($0.bindMemory(to: UCKeyboardLayout.self).baseAddress!, code, UInt16(kUCKeyActionDown), UInt32(mods >> 8 & 0xFF), UInt32(LMGetKbdType()),
                           OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &count, &out)
      }
      return String(utf16CodeUnits: out, count: count)
    }
    /// The key a person presses for that ⌘ shortcut.
    func code(_ letter: String) throws -> UInt16 {
      guard let code = (UInt16(0)..<128).first(where: { text($0, cmdKey) == letter }) else { throw Failure(what: "\(name): no key gives \(letter) under Command") }
      return code
    }
    @MainActor func event(_ code: UInt16) -> NSEvent {
      NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: library.activeWindow?.windowNumber ?? 0, context: nil,
                       characters: text(code, cmdKey), charactersIgnoringModifiers: text(code, 0), isARepeat: false, keyCode: code)!
    }
  }
  static func layouts() throws -> [Layout] {
    let all = TISCreateInputSourceList([kTISPropertyInputSourceType: kTISTypeKeyboardLayout!] as CFDictionary, true).takeRetainedValue() as! [TISInputSource]
    return try ["US", "Russian", "Devanagari", "French", "German", "Dvorak", "DVORAK-QWERTYCMD"].map { name in
      guard let source = all.first(where: { (Unmanaged<CFString>.fromOpaque(TISGetInputSourceProperty($0, kTISPropertyInputSourceID)).takeUnretainedValue() as String) == "com.apple.keylayout." + name }),
            let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { throw Failure(what: "no layout \(name)") }
      return Layout(name: name, table: Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data)
    }
  }

  static func library(_ layout: Layout, _ model: LibraryViewModel, _ list: NSTableView) async throws {
    let window = library.activeWindow!, root = window.contentView!, name = layout.name
    func press(_ letter: String) throws { _ = root.performKeyEquivalent(with: layout.event(try layout.code(letter))) }
    window.makeFirstResponder(list)
    let before = copied
    try press("c")
    check(copied == before + 1, "\(name), Library: ⌘C copies", "\(copied - before)")
    try press("a")
    check(model.marks.count == 3, "\(name), Library: ⌘A checks every clip", "\(model.marks.count) of 3")
    model.resetMarks()
    try press("f")
    check(window.firstResponder is NSTextView, "\(name), Library: ⌘F goes to the search field")
    window.makeFirstResponder(list)
    if let first = model.items.first { model.delete(first) }
    try press("z")
    check(!model.canUndoDelete, "\(name), Library: ⌘Z takes a delete back")
    if model.canUndoDelete { model.undoPendingDelete() }
    try await wait("the clip is back") { model.items.count == 3 && !model.isLoadingPage && model.selectedID != nil }
    try press(",")
    check(model.activeSection == .settings, "\(name), Library: ⌘, opens Settings")
    model.openSettingsSection()
    var opened: [Int] = []
    for code in [18, 19, 20, 21, 23, 83, 84, 85, 86, 87] as [UInt16] {
      OrbitSettingsViewController.lastSelectedTab = .general
      _ = root.performKeyEquivalent(with: layout.event(code))
      opened.append(OrbitSettingsViewController.lastSelectedTab.rawValue + 1)
    }
    check(opened == [1, 2, 3, 4, 5, 1, 2, 3, 4, 5], "\(name), Settings: ⌘1 to ⌘5, in the top row and on the keypad", "\(opened)")
    model.selectSection(.library)
    try await wait("Clipboard") { model.items.count == 3 && !model.isLoadingPage && model.selectedID != nil }
  }

  static func others(_ layout: Layout, _ page: NotchShelfPage) throws {
    let name = layout.name
    func action(_ letter: String) throws -> SearchBar.Action? { SearchBar.action(for: layout.event(try layout.code(letter)), query: "") }
    var right = 0
    if case .preview = try action("y") { right += 1 }
    if case .pins(.toggle) = try action("p") { right += 1 }
    if case .pins(.queue) = try action("e") { right += 1 }
    check(right == 3, "\(name), panels: ⌘Y, ⌘P and ⌘E", "\(right) of 3")
    let zooms = try [PreviewKey(layout.event(layout.code("-"))) == .zoomOut, PreviewKey(layout.event(29)) == .fit, PreviewKey(layout.event(82)) == .fit]
    check(zooms == [true, true, true], "\(name), preview: ⌘- and ⌘0, also on the keypad", "\(zooms)")
    hub.update { $0.queue = ["a", "b"] }
    hub.editQueue { $0.reverse() }
    page.keyDown(with: layout.event(try layout.code("z")))
    check(hub.data.queue == ["a", "b"], "\(name), notch: ⌘Z takes a change to the queue back")
  }

  static func run() async throws {
    let suite = "orbit-layouts-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite); hub.update { $0.queue = [] } }
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("layouts")), settings = AppSettings(defaults: defaults)
    for i in 1...3 {
      _ = try store.ingest(RecordingSnapshot(changeCount: i, [(PasteboardTypes.plainText, .text("synthetic \(i)"))]),
                           context: CaptureContext(now: Date(timeIntervalSince1970: 1_800_000_000 + Double(i))))
    }
    settings.connect(store: store, hover: HoverInteraction(onLeave: {}))
    library.show(store: store, settings: settings, onCopy: { _, _, done in copied += 1; done(.init(result: .copiedOnly)) }, onStoreMutated: {})
    defer { library.close() }
    guard let model = library.activeModel, let list = library.probeController?.probeFeedTable else { throw Failure(what: "no Library") }
    try await wait("the clips") { model.items.count == 3 && !model.isLoadingPage && model.selectedID != nil }
    let page = NotchShelfPage(store: store, queue: true)
    for layout in try layouts() {
      try others(layout, page)
      try await library(layout, model, list)
    }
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
