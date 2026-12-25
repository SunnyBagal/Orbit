import AppKit
import ClipCore
import ClipCoreTestSupport

/// Clipboard's rows are kept while Collections or the queue is open. A clip that gets the rest of its
/// copy meanwhile must show it the moment Clipboard is back, before anything is read again.
/// Synthetic clips, a private pasteboard, own stores and defaults.
@main @MainActor
enum LibraryKeptRowsAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func wait(_ what: String, _ ok: () -> Bool) async throws {
    for _ in 0..<200 { if ok() { return }; try await Task.sleep(for: .milliseconds(10)) }
    throw Failure(what: what)
  }

  static func completedElsewhere(_ tool: WorkspaceTool, _ name: String) async throws {
    let suite = "orbit-kept-rows-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let board = NSPasteboard.withUniqueName(), store = try ClipStore(directory: makeTemporaryStoreDirectory("kept-rows"))
    let capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
    capture.start()
    defer { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
    func look() async { capture.captureNow(); await capture.drain(); try? await Task.sleep(for: .milliseconds(20)); await capture.drain() }
    let first = RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic another"))])
    guard case .stored(let other) = try store.ingest(first, context: CaptureContext(now: Date(timeIntervalSince1970: 1_800_000_000))) else { throw Failure(what: "seed") }
    board.clearContents()
    board.setData(Data("<b>synthetic first</b>".utf8), forType: .html)
    await look()
    guard let half = try store.page(.text, limit: 5).items.first(where: { $0.id != other }) else { throw Failure(what: "no half") }
    let model = LibraryViewModel(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
    defer { model.teardown() }
    func title(_ id: ItemID) -> String? { model.items.first { $0.id == id }?.title }
    model.reloadAll()
    try await wait("Clipboard's rows") { model.containsItem(half.id) && model.containsItem(other) && model.showsCurrentView }
    model.selectItem(half)
    try await wait("the half's preview") { model.selectedTextPreview != nil }
    let row = title(half.id), beside = title(other)
    check(row == half.title, "control: Clipboard shows the half")

    model.selectSection(.tool(tool))
    check(!model.containsItem(half.id), "control: \(name) has rows of its own")
    board.setString("synthetic whole", forType: .string)
    await look()
    try await Task.sleep(for: .milliseconds(300))
    check(try store.summary(half.id).title == "synthetic whole", "control: the same clip now has another title")

    // No await from here to the last row check: nothing can be read again in between.
    model.selectSection(.library)
    check(title(half.id) == "synthetic whole", "back from \(name), the row shows the whole copy at once", title(half.id) == row ? "still the half" : "another text or no row")
    check(title(other) == beside && model.items.count == 2, "…and the other row is as it was")
    check(model.selectedID == half.id, "…and the choice is kept")
    try await wait("the whole copy's preview") { model.selectedTextPreview == "synthetic whole" }
    check(title(half.id) == "synthetic whole", "…and after the reload")
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    for (tool, name) in [(WorkspaceTool.shelves, "Collections"), (.queue, "Pins & queue")] {
      do { try requireOrbitGuard(); try await completedElsewhere(tool, name) } catch { check(false, "\(name) stopped", "\(error)") }
    }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
