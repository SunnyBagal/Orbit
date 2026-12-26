import AppKit
import ClipCore
import ClipCoreTestSupport

/// All checked clips join the paste queue in one step: in the order they were checked, each once, at the end.
/// One Undo takes the step back. A clip that is gone, or too many of them, adds nothing and says so.
/// Synthetic clips, a private store and off-screen windows only.
@main @MainActor
enum QueueTickedAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(ok || seen.isEmpty ? "" : " | " + seen)")
  }
  static func wait(_ what: String, _ ok: () -> Bool) async throws {
    for _ in 0..<150 { if ok() { return }; try await Task.sleep(for: .milliseconds(20)) }
    throw Failure(description: "Timed out: \(what)")
  }

  static func main() {
    var finished = false
    Task { @MainActor in
      await verify()
      finished = true
    }
    // Button tracking can stop the loop an async main runs on, which exits zero early.
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
  }

  static func verify() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do { try requireOrbitGuard(); try await run() } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }

  static func run() async throws {
    let folder = try makeTemporaryStoreDirectory("queue-ticked")
    let store = try ClipStore(directory: folder.appendingPathComponent("store"))
    for i in 1...10 {
      _ = try store.ingest(RecordingSnapshot(changeCount: i, [(PasteboardTypes.plainText, .text("Synthetic clip \(i)"))]),
                           context: CaptureContext(frontmostAppBundleID: "com.example.notes", now: Date(timeIntervalSince1970: 1_765_000_000 + Double(i))))
    }
    let suite = "orbit-queue-ticked-\(UUID())", defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let library = LibraryWindow(), hub = OrbitWorkspace.shared
    defer { library.close() }
    library.show(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, done in done(.init(result: .copiedOnly)) }, onStoreMutated: {})
    guard let window = library.activeWindow, let content = window.contentView, let model = library.activeModel,
          let controller = library.probeController else { throw Failure(description: "No Library") }
    window.setContentSize(NSSize(width: 1340, height: 820))
    try await wait("the clips") { model.items.count == 10 && model.showsCurrentView && !model.isLoadingPage }
    content.layoutSubtreeIfNeeded()

    let clips = model.items, ids = clips.map(\.id.rawValue)
    var toast: String { model.statusBanner?.message ?? "" }
    func tick(_ rows: [Int]) { model.resetMarks(); for row in rows { model.toggleMark(clips[row]) } }
    func button(_ name: String) -> NSButton? {
      func search(_ view: NSView) -> NSButton? {
        if view.isHidden { return nil }
        if let hit = view as? NSButton, hit.accessibilityLabel() == name { return hit }
        for child in view.subviews { if let hit = search(child) { return hit } }
        return nil
      }
      return search(content)
    }
    func settle() async { try? await Task.sleep(for: .milliseconds(250)) }
    func rows() -> String { hub.data.queue.map { ids.firstIndex(of: $0).map(String.init) ?? "?" }.joined(separator: ",") }

    // 1. The button, with one of the clips queued before.
    hub.update { $0.queue = [ids[9], ids[2]] }
    tick([5, 2, 8, 0])
    let all = button("Add 4 clips to queue")
    check(all?.isEnabled == true, "the button says how many it adds, and is on")
    all?.performClick(nil)
    await settle()
    check(rows() == "9,2,5,8,0", "the new ones stand at the end in the order they were checked; the queued one keeps its place", rows())
    check(toast == "Added 3 clips to the queue", "the note counts only the new ones", toast)
    check(model.marks.count == 4 && hub.pasteMode?.isOn != true, "nothing is unchecked and Paste with Command-V stays off")

    // 2. Again, then one Undo.
    model.queuePicked()
    await settle()
    check(rows() == "9,2,5,8,0" && toast == "Already in the queue", "a second press repeats nothing and says so", "\(rows()) \(toast)")
    hub.undoQueueEdit()
    check(rows() == "9,2" && !hub.canUndoQueue, "one Undo takes the whole step back", rows())

    // 3. The menu for checked clips.
    hub.update { $0.queue = [] }
    tick([7, 1])
    let entry = controller.buildSelectionMenu().items.first { $0.title == "Add 2 Clips to Queue" }
    check(entry?.isEnabled == true, "the menu offers it, with the number")
    if let entry, let action = entry.action { _ = NSApp.sendAction(action, to: entry.target, from: entry) }
    await settle()
    check(rows() == "7,1", "and it does the same", rows())

    // 4. One clip: the button is the switch it was.
    hub.update { $0.queue = [] }
    tick([3])
    button("Add to queue")?.performClick(nil)
    check(rows() == "3", "one checked clip is queued", rows())
    button("Remove from queue")?.performClick(nil)
    check(rows() == "", "and taken out again", rows())

    // 5. More than an action takes.
    tick([4, 6])
    let many = (0...ClipBundle.limit).map { ClipMark(id: $0 == 0 ? clips[6].id : ItemID("synthetic-\($0)"), form: .text) }
    model.marks.checkAll(many)
    model.selectItem(clips[6])
    await settle()
    check(button("Add to queue")?.isEnabled != true && button("Add \(many.count.formatted(.number)) clips to queue")?.isEnabled == false, "the button is off for more than \(ClipBundle.limit)")
    let head = controller.buildSelectionMenu().items.first
    check(head?.isEnabled == false && head?.title.contains("Queue") == true, "the menu's first line names the queue's limit too", head?.title ?? "none")
    model.queuePicked()
    await settle()
    check(rows() == "" && toast.hasPrefix("Choose up to"), "and they are refused with a note", "\(rows()) \(toast)")

    // 6. Two are checked and one leaves the history by itself: the button waits for a second press.
    tick([3, 5])
    model.dropMarks([clips[3].id], from: "in history")
    await settle()
    button("Add to queue")?.performClick(nil)
    check(rows() == "" && toast.contains("no longer in history"), "the selection shrank by itself: the button says so and adds nothing", "\(rows()) \(toast)")
    button("Add to queue")?.performClick(nil)
    check(rows() == "5", "…and works at the second press", rows())
    hub.update { $0.queue = [] }

    // 7. One of them was deleted behind the Library's back. Last, since the clip is gone after it.
    tick([4, 6, 1])
    try store.delete(clips[6].id)
    model.queuePicked()
    await settle()
    check(rows() == "", "a clip that is gone: nothing is added", rows())
    check(toast.contains("no longer in history"), "and that is said", toast)
  }
}
