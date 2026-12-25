import AppKit
import ClipCore
import ClipCoreTestSupport

/// macOS 27.3 can stop an app that draws in a monospaced system font which was let go and made again. The places of Orbit
/// that draw code are drawn here over and over, each time as if nothing else were on screen. The words are made up.
@main
@MainActor
enum CodeFontAppProbe {
  private static var passed = 0, failures = 0
  nonisolated(unsafe) private static var place = "", drawn = 0
  private static func check(_ ok: Bool, _ what: String) { if ok { passed += 1 } else { failures += 1; print("MISS " + what) } }
  private static let words = ["let a = 1", "git status --short", "func tidy() { }", "npm run lint", "+11", "1m", "for i in 0..<3 { print(i) }"]

  private static func draw(_ view: NSView, _ size: NSSize) {
    view.frame = NSRect(origin: .zero, size: size)
    view.layoutSubtreeIfNeeded()
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return check(false, "\(place): no picture") }
    view.cacheDisplay(in: view.bounds, to: rep)
  }
  /// The font has to be let go between two drawings, as it is between two turns of the run loop.
  private static func often(_ name: String, _ count: Int = 400, _ one: (String) -> Void) {
    (place, drawn) = (name, 0)
    for i in 0..<count { autoreleasepool { one(words[i % words.count]) }; drawn += 1 }
    print("DREW \(name) \(drawn) times")
    check(drawn == count, name)
  }

  static func main() async throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    NSSetUncaughtExceptionHandler { fault in print("FAULT \(CodeFontAppProbe.place), after \(CodeFontAppProbe.drawn) drawings: \(fault.name.rawValue)"); exit(1) }

    let now = Date()
    often("finished commands") { text in
      let list = AgentCommandList()
      list.show([AgentCommand(id: "1", text: text, started: now, ended: now), AgentCommand(id: "2", text: text + " again", started: now, ended: now)], at: now, activity: 0)
      draw(list, NSSize(width: 300, height: 50))
    }
    let folder = try makeTemporaryStoreDirectory("code-font-app-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    for (i, text) in words.enumerated() {
      let snap = RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text("func made\(i)() {\n  " + text + ";\n  return \(i);\n}"))])
      _ = try store.ingest(snap, context: CaptureContext(now: now.addingTimeInterval(Double(i) - 60)))
    }
    let clips = try store.page(.text).items.filter { LibraryCategory.classify($0) == .code }
    check(!clips.isEmpty, "code clips to draw")
    guard !clips.isEmpty else { exit(1) }
    var next = 0
    often("code pages in the Library's list") { _ in
      check(DocumentIcon.make(for: clips[next % clips.count]) != nil, "a page")
      next += 1
    }
    let hub = OrbitWorkspace(usage: nil)
    often("request card") { text in
      let card = AgentRequestCard(hub: hub)
      card.isHidden = false
      card.text.string = text
      draw(card, NSSize(width: 420, height: 220))
    }
    // The Library's code preview and Settings' paths are labels and texts like these.
    often("labels and texts") { text in
      let box = NSView(), path = NSTextField(labelWithString: text), view = NSTextView(frame: NSRect(x: 0, y: 30, width: 280, height: 60))
      path.font = .code(12, .regular)
      path.frame = NSRect(x: 0, y: 0, width: 280, height: 17)
      view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [.font: NSFont.code(LibraryTokens.type.code + 0.5, .regular)]))
      box.addSubview(path)
      box.addSubview(view)
      draw(box, NSSize(width: 300, height: 100))
    }
    // Quick Look reads its text first.
    (place, drawn) = ("Quick Look", 0)
    for i in 0..<40 {
      let look = QuickLookOverlay(item: clips[i % clips.count], store: store, palette: .current(history: true), hint: nil)
      let end = Date(timeIntervalSinceNow: 5)
      func filled(_ view: NSView) -> Bool { (view as? NSTextView)?.string.isEmpty == false || view.subviews.contains(where: filled) }
      while !filled(look), Date() < end { try await Task.sleep(for: .milliseconds(2)) }
      check(filled(look), "Quick Look has its text")
      for _ in 0..<5 { autoreleasepool { draw(look, NSSize(width: 700, height: 480)) } }
      drawn += 1
    }
    print("DREW Quick Look \(drawn) times")
    check(NSFont.code(12, .regular) === NSFont.code(12, .regular) && NSFont.code(12, .medium) != NSFont.code(12, .regular), "one font for each size and weight, for good")
    print("CHECKS \(passed) passed, \(failures) missed")
    guard failures == 0 else { exit(1) }
    print("PASS code text draws again and again")
  }
}
