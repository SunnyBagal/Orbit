import AppKit
import ClipCore
#if canImport(ClipCoreTestSupport)
import ClipCoreTestSupport
#endif

/// The paste queue where it is made and managed: clip rows, the notch's queue page, the closed notch,
/// the menu-bar item and the Library. Synthetic clips, off screen. Pictures go to the temporary folder.
@main @MainActor
struct PasteQueueNotchAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() {
    var finished = false
    Task { @MainActor in
      do {
        try await verify()
        print("Paste queue pages: \(checks) checks passed")
      } catch {
        FileHandle.standardError.write(Data("Paste queue pages check failed: \(error)\n".utf8))
        exit(1)
      }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
  }

  static var checks = 0
  static func require(_ ok: Bool, _ message: String) throws {
    checks += 1
    if !ok { throw Failure(description: message) }
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  static func all(_ v: NSView) -> [NSView] { v.isHidden ? [] : [v] + v.subviews.flatMap(all) }
  static func button(_ label: String, in v: NSView?) -> NSButton? {
    v.map(all)?.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == label || $0.title == label }
  }
  static func press(_ label: String, in v: NSView?) throws {
    guard let b = button(label, in: v), b.isEnabled else { throw Failure(description: "No \(label) button") }
    _ = b.sendAction(b.action, to: b.target)
  }

  static let pictures = FileManager.default.temporaryDirectory.appendingPathComponent("T310-pictures")
  static func picture(_ name: String, _ view: NSView?) throws {
    guard let view else { throw Failure(description: "Nothing to picture: \(name)") }
    view.layoutSubtreeIfNeeded()
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])?.write(to: pictures.appendingPathComponent(name + ".png"))
  }

  static func verify() async throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
    let store = try ClipStore(directory: makeTemporaryStoreDirectory())
    let hub = OrbitWorkspace.shared
    var ids: [String] = []
    for (i, s) in ["Meeting notes for Thursday", "https://example.com/design", "let total = items.count", "Order 1042, two boxes"].enumerated() {
      if case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text(s))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) { ids.append(id.rawValue) }
    }
    let png = Synthetic.image(width: 360, height: 240, format: .png, seed: 7)
    if case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: 9, [(PasteboardTypes.png, .bytes(png))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) { ids.append(id.rawValue) }
    try require(ids.count == 5, "Setup: \(ids.count) clips")
    var environment = PasteQueueMode.Environment()
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    environment.pasteboard = board
    environment.isTrusted = { true }
    environment.pasteKey = { 9 }
    environment.ownsKeyboard = { false }
    environment.startTap = { _ in true }
    let mode = PasteQueueMode(hub: hub, store: store, environment: environment)
    hub.pasteMode = mode

    try rows(store, hub, ids)
    try tiles(store, hub, ids[4])
    print("Pictures: \(pictures.lastPathComponent)")
  }

  // MARK: Adding from the notch's lists

  static func rows(_ store: ClipStore, _ hub: OrbitWorkspace, _ ids: [String]) throws {
    let list = TextListController(store: store)
    let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 420, height: 320), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let backing = NotchDrawing { rect in NSColor.black.setFill(); rect.fill() }
    backing.frame = window.contentView!.bounds
    window.contentView!.addSubview(backing)
    window.appearance = NSAppearance(named: .darkAqua)
    list.scrollView.frame = window.contentView!.bounds
    window.contentView!.addSubview(list.scrollView)
    list.reload()
    window.contentView!.layoutSubtreeIfNeeded()
    func cells() -> [HistoryCell] { all(list.table).compactMap { $0 as? HistoryCell } }
    func offers() -> Int { cells().filter { button("Add to queue", in: $0) != nil }.count }
    try require(cells().count >= 4 && offers() == 1, "Only the selected row offers the queue: \(offers()) of \(cells().count)")
    try press("Add to queue", in: list.table)
    list.showQueue()
    try require(hub.data.queue.count == 1 && button("Remove from queue", in: list.table) != nil, "The row's button didn't queue its clip")
    try require(cells().first { button("Remove from queue", in: $0) != nil }?.itemID?.rawValue == hub.data.queue[0], "Another row's clip was queued")
    list.table.selectRowIndexes(IndexSet(integer: list.table.selectedRow + 1), byExtendingSelection: false)
    try require(offers() == 1 && button("Remove from queue", in: list.table) != nil, "A queued row lost its mark")
    try picture("panel-rows", window.contentView)
    try press("Remove from queue", in: list.table)
    list.showQueue()
    try require(hub.data.queue.isEmpty && button("Remove from queue", in: list.table) == nil, "The row's button didn't take the clip out")
    // The button sits on a reused row, so VoiceOver must not hold it: ⌘E is its way.
    list.showQueue()
    try require(all(list.table).compactMap { $0 as? StudyButton }.allSatisfy { !$0.isAccessibilityElement() }, "VoiceOver can hold a reused row's button")
    try require(PinShortcuts.action(14, "e", .command) == .queue, "⌘E doesn't queue")
    window.contentView = nil
  }

  static func tiles(_ store: ClipStore, _ hub: OrbitWorkspace, _ id: String) throws {
    let tile = ImageGridItem()
    tile.view.frame = NSRect(x: 0, y: 0, width: 160, height: 110)
    tile.show(id: ItemID(id), title: "Image")
    tile.isSelected = true
    try press("Add to queue", in: tile.view)
    try require(hub.data.queue == [id], "The tile's button didn't queue its picture")
    tile.isSelected = false
    tile.showQueue()
    try require(button("Remove from queue", in: tile.view) != nil, "A queued picture lost its mark")
    try press("Remove from queue", in: tile.view)
    tile.showQueue()
    try require(hub.data.queue.isEmpty && button("Add to queue", in: tile.view) == nil, "An idle picture shows the button")
  }
}
