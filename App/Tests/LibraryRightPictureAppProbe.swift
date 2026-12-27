import AppKit
@testable import ClipCore
import ClipCoreTestSupport
import IOSurface
import os
import SQLite3

/// The Library shows the picture or text of the clip that is selected, never another clip's: after Undo with
/// and without a new selection, after a delete the store refused, and while the selection changes fast. A row
/// whose small picture is made late gets it, and a row that is gone waits for nothing.
/// Every picture has one colour of its own, so the probe reads WHICH clip is drawn from the layers on show.
/// Synthetic clips, own stores and defaults, offscreen.
@main @MainActor
enum LibraryRightPictureAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0

  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }

  static let colours: [(name: String, rgb: [Int])] = [
    ("red", [230, 20, 20]), ("green", [20, 200, 20]), ("blue", [20, 20, 230]),
    ("yellow", [230, 220, 20]), ("magenta", [220, 20, 220]), ("cyan", [20, 210, 220]), ("grey", [128, 128, 128]),
  ]

  static func picture(_ name: String, width: Int = 900) throws -> Data {
    guard let rgb = colours.first(where: { $0.name == name })?.rgb.map({ CGFloat($0) / 255 }),
          let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: width, height: 600, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
          let fill = CGColor(colorSpace: space, components: rgb + [1]) else { throw Failure(what: "picture") }
    context.setFillColor(fill)
    context.fill(CGRect(x: 0, y: 0, width: width, height: 600))
    let output = NSMutableData()
    guard let image = context.makeImage(),
          let file = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else { throw Failure(what: "picture") }
    CGImageDestinationAddImage(file, image, nil)
    guard CGImageDestinationFinalize(file) else { throw Failure(what: "picture") }
    return output as Data
  }

  /// The colour in the middle of what a layer shows, by name. Nil if it shows no picture.
  static func colour(of contents: Any?) -> String? {
    guard let contents else { return nil }
    let value = contents as CFTypeRef
    var rgb: [Int]
    if CFGetTypeID(value) == CGImage.typeID {
      let image = value as! CGImage
      guard image.width > 32 else { return nil } // an app's icon
      var pixel = [UInt8](repeating: 0, count: 4)
      pixel.withUnsafeMutableBytes { raw in
        let context = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: -image.width / 2, y: -image.height / 2, width: image.width, height: image.height))
      }
      rgb = pixel.prefix(3).map(Int.init)
    } else if let surface = contents as? IOSurface {
      surface.lock(options: .readOnly, seed: nil)
      let at = surface.baseAddress.assumingMemoryBound(to: UInt8.self) + surface.height / 2 * surface.bytesPerRow + surface.width / 2 * 4
      rgb = [Int(at[2]), Int(at[1]), Int(at[0])]
      surface.unlock(options: .readOnly, seed: nil)
    } else {
      return nil
    }
    let near = colours.min { a, b in distance(a.rgb, rgb) < distance(b.rgb, rgb) }!
    return distance(near.rgb, rgb) < 60 ? near.name : "an unknown picture"
  }
  static func distance(_ a: [Int], _ b: [Int]) -> Int { zip(a, b).reduce(0) { $0 + abs($1.0 - $1.1) } }

  static func drawn(in layer: CALayer?) -> String? {
    guard let layer, !layer.isHidden else { return nil }
    if let found = colour(of: layer.contents) { return found }
    return (layer.sublayers ?? []).lazy.compactMap { drawn(in: $0) }.first
  }

  /// Makes the store's small pictures, but only while it is open.
  final class Gate: Sendable {
    private let isOpen = OSAllocatedUnfairLock(initialState: true)
    func set(open: Bool) { isOpen.withLock { $0 = open } }
    func make(_ file: URL) -> Data? {
      while !isOpen.withLock({ $0 }) { Thread.sleep(forTimeInterval: 0.005) }
      return ImageProcessor.thumbnail(from: file)
    }
  }

  @MainActor final class Rig {
    let folder: URL, store: ClipStore, gate = Gate(), library = LibraryWindow(), model: LibraryViewModel
    let suite = "orbit-right-picture-" + UUID().uuidString, defaults: UserDefaults
    var names: [ItemID: String] = [:], ids: [String: ItemID] = [:], copies = 0
    /// Times the inspector drew a clip that isn't the selected one.
    var wrong: [String] = []

    /// `clips`: colours are pictures, everything else is a text. The last one is the newest.
    init(_ clips: [String]) async throws {
      folder = try makeTemporaryStoreDirectory("right-picture")
      let gate = gate
      store = try ClipStore(directory: folder, thumbnailGenerator: { gate.make($0) })
      defaults = UserDefaults(suiteName: suite)!
      var made: [(String, ItemID)] = []
      for (index, name) in clips.enumerated() { made.append((name, try Self.save(name, in: store, at: index + 1))) }
      try await store.drainBackgroundWork()
      library.show(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in }, onStoreMutated: {})
      guard let model = library.activeModel, let window = library.activeWindow else { throw Failure(what: "library") }
      self.model = model
      window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
      window.setContentSize(NSSize(width: 1340, height: 820))
      copies = clips.count
      for (name, id) in made { names[id] = name; ids[name] = id }
      guard try await until(3, { !model.isLoadingPage && model.items.count == min(50, clips.count) && self.isSettled }) else { throw Failure(what: "loading") }
    }

    static func save(_ name: String, in store: ClipStore, at index: Int) throws -> ItemID {
      let isPicture = colours.contains { $0.name == name }
      let clip: (String, Provider) = isPicture ? (PasteboardTypes.png, .bytes(try picture(name))) : (PasteboardTypes.plainText, .text(name))
      let outcome = try store.ingest(RecordingSnapshot(changeCount: index, [clip]),
                                     context: CaptureContext(now: Date(timeIntervalSince1970: 1_765_600_000 + Double(index))))
      guard case .stored(let id) = outcome else { throw Failure(what: "store") }
      return id
    }
    /// A copy while the Library is open, as the app tells it.
    func copy(_ name: String) throws {
      copies += 1
      let id = try Self.save(name, in: store, at: copies)
      names[id] = name
      ids[name] = id
      library.refreshIfOpen()
    }

    func item(_ name: String) throws -> ItemSummary {
      guard let item = model.items.first(where: { $0.id == ids[name] }) else { throw Failure(what: "no row for " + name) }
      return item
    }

    func view<T>(_ name: String, _ type: T.Type) -> T {
      Mirror(reflecting: library.probeController!).children.first { $0.label == name }!.value as! T
    }
    /// What the inspector draws, by the clip's name. Nil while it is empty or loading.
    var shown: String? {
      let zoom = view("previewImageView", ZoomableImageView.self), scroll = view("previewTextScroll", NSScrollView.self)
      if !zoom.isHidden { return drawn(in: zoom.layer) }
      let text = view("previewTextView", NSTextView.self).string
      return scroll.isHidden || text.isEmpty ? nil : text
    }
    var selected: String? { model.selectedID.flatMap { names[$0] } }
    var isSettled: Bool { !model.isLoadingPage && !model.isLoadingDetail && selected != nil && shown == selected }

    /// One look: a drawn clip must be the selected one.
    func look() {
      if let shown, shown != selected { wrong.append("\(shown) under \(selected ?? "nothing")") }
    }
    func until(_ seconds: Double = 3, _ ok: () -> Bool) async throws -> Bool {
      let end = ContinuousClock.now + .seconds(seconds)
      while !ok(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(3)) }
      return ok()
    }
    func watch(_ seconds: Double) async throws {
      let end = ContinuousClock.now + .seconds(seconds)
      while ContinuousClock.now < end { look(); try await Task.sleep(for: .milliseconds(3)) }
    }
    func select(_ name: String, waits: Bool = true) async throws {
      model.selectItem(try item(name))
      look()
      guard waits else { return }
      guard try await until(3, { self.isSettled && self.selected == name }) else { throw Failure(what: "preview of " + name) }
    }
    /// The clip that must be selected and drawn in the end, and nothing else's picture on the way.
    func expect(_ name: String, _ what: String) async throws {
      look()
      try await watch(0.6)
      check(selected == name, "\(what): \(name) is selected", selected ?? "nothing")
      check(shown == name, "\(what): \(name) is drawn", shown ?? "nothing")
      check(wrong.isEmpty, "\(what): never another clip's content", wrong.isEmpty ? "" : "\(wrong.count) looks, first \(wrong[0])")
      wrong = []
    }

    // Rows
    var table: NSTableView { library.probeController!.probeFeedTable! }
    func row(_ name: String) -> String? {
      guard let id = ids[name], let row = library.probeRow(of: id) else { return nil }
      return drawn(in: table.view(atColumn: 0, row: row, makeIfNecessary: false)?.layer)
    }
    /// Rows that wait in the store for a small picture.
    var waits: Int {
      func part(_ name: String) -> Any? { Mirror(reflecting: store).children.first { $0.label == name }?.value }
      guard let lock = part("lock") as? NSLock else { return -1 }
      return lock.withLock { part("thumbnailWaiters").map { Mirror(reflecting: $0).children.count } ?? -1 }
    }
    func sql(_ text: String) throws {
      var db: OpaquePointer?
      defer { sqlite3_close(db) }
      guard sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK else { throw Failure(what: "open") }
      sqlite3_busy_timeout(db, 3_000)
      guard sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK else { throw Failure(what: "sql") }
    }
    func end() async throws {
      gate.set(open: true)
      library.close()
      try await store.drainBackgroundWork()
      defaults.removePersistentDomain(forName: suite)
    }
  }

  static let clips = ["text one", "red", "text two", "green", "blue", "text three", "yellow"]

  /// Deletes `gone` with `first` selected, selects `then` if there is one, and undoes the delete.
  static func undo(_ what: String, gone: [String], first: String, then: String?, waits: Bool = true) async throws {
    let rig = try await Rig(clips)
    try await rig.select(first)
    rig.model.delete(try gone.map(rig.item))
    rig.look()
    check(rig.model.canUndoDelete && rig.model.items.count == clips.count - gone.count, "control: \(what): the delete can be undone")
    if let then { try await rig.select(then, waits: waits) }
    check(rig.model.undoPendingDelete(), "control: \(what): Undo works")
    try await rig.expect(first, what)
    check(rig.model.items.count == clips.count, "control: \(what): every clip is back")
    try await rig.end()
  }

  static func undoInAnotherView() async throws {
    let what = "a picture is deleted, Undo among the texts", rig = try await Rig(clips)
    try await rig.select("red")
    rig.model.delete(try rig.item("red"))
    rig.model.selectScope(.texts)
    _ = try await rig.until { rig.isSettled }
    try await rig.select("text one")
    check(rig.model.undoPendingDelete(), "control: \(what): Undo works")
    rig.look()
    try await rig.watch(0.6)
    check(rig.isSettled && rig.selected?.hasPrefix("text") == true, "\(what): the selected text is drawn", "\(rig.selected ?? "nothing") selected, \(rig.shown ?? "nothing") drawn")
    check(rig.wrong.isEmpty, "\(what): never another clip's content", rig.wrong.first ?? "")
    try await rig.end()
  }

  /// The store refuses the delete when its time is over, and the clip comes back by itself.
  static func refused() async throws {
    let what = "the store refuses the delete", rig = try await Rig(clips)
    try await rig.select("red")
    try rig.sql("CREATE TRIGGER refuse BEFORE DELETE ON item BEGIN SELECT RAISE(ABORT, 'refused'); END")
    rig.model.delete(try rig.item("red"))
    try await rig.select("green")
    let end = ContinuousClock.now + .seconds(LibraryWindow.deleteUndoWindow + 5)
    while !rig.model.items.contains(where: { $0.id == rig.ids["red"] }), ContinuousClock.now < end { try await rig.watch(0.01) }
    check(rig.model.items.count == clips.count, "control: \(what): the clip is back")
    try await rig.expect("red", what)
    try await rig.end()
  }

  static func fast() async throws {
    let rig = try await Rig(clips)
    for round in 0..<60 {
      try await rig.select(clips[(round * 5 + round / 7) % clips.count], waits: false)
      if round % 3 != 0 { try await Task.sleep(for: .milliseconds(round % 5)) }
      rig.look()
    }
    try await rig.select("blue", waits: false)
    try await rig.expect("blue", "fast changes of the selection")

    // The person chooses another clip in the moment after Undo: the choice stays.
    try await rig.select("red")
    rig.model.delete(try rig.item("red"))
    try await rig.select("green")
    check(rig.model.undoPendingDelete(), "control: a choice right after Undo: Undo works")
    try await rig.select("blue", waits: false)
    try await rig.expect("blue", "a choice right after Undo")
    try await rig.end()
  }

  // MARK: Rows

  static func late() async throws {
    let rig = try await Rig(clips)
    check(try await rig.until { rig.row("red") == "red" && rig.row("green") == "green" }, "control: rows draw their own pictures")
    rig.gate.set(open: false)
    try rig.copy("cyan")
    try rig.copy("magenta")
    check(try await rig.until { rig.model.items.count == clips.count + 2 && rig.library.probeRow(of: rig.ids["cyan"]!) != nil }, "control: the new rows are there")
    try await rig.watch(0.3)
    check(rig.row("cyan") == nil && rig.row("magenta") == nil, "control: their small pictures aren't made yet", "\(rig.row("cyan") ?? "none"), \(rig.row("magenta") ?? "none")")
    rig.gate.set(open: true)
    try await rig.store.drainBackgroundWork()
    _ = try await rig.until { rig.row("cyan") != nil && rig.row("magenta") != nil }
    for name in ["cyan", "magenta", "red", "green", "blue", "yellow"] {
      check(rig.row(name) == name, "late small pictures: the row of \(name)", rig.row(name) ?? "a placeholder")
    }
    check(rig.waits == 0, "late small pictures: nothing waits afterwards", "\(rig.waits)")
    try await rig.end()
  }

  static func leaving() async throws {
    let rig = try await Rig((1...49).map { "text \($0)" })
    rig.gate.set(open: false)
    try rig.copy("cyan")
    _ = try await rig.until { rig.library.probeRow(of: rig.ids["cyan"]!) == 0 }
    check(try await rig.until { rig.waits == 1 }, "scrolling: the row waits for its small picture", "\(rig.waits) wait")
    rig.library.probeScrollFeed(toRow: 49)
    rig.library.activeWindow?.displayIfNeeded()
    check(try await rig.until { rig.table.view(atColumn: 0, row: 0, makeIfNecessary: false) == nil }, "control: the row has left the list")
    check(try await rig.until { rig.waits == 0 }, "scrolling: a row that is gone waits for nothing", "\(rig.waits) wait")
    rig.library.probeScrollFeed(toRow: 0)
    rig.library.activeWindow?.displayIfNeeded()
    check(try await rig.until { rig.waits == 1 }, "scrolling: back in the list, it waits again", "\(rig.waits) wait")
    rig.gate.set(open: true)
    _ = try await rig.until { rig.row("cyan") != nil }
    check(rig.row("cyan") == "cyan", "scrolling: then it gets its picture", rig.row("cyan") ?? "a placeholder")

    rig.gate.set(open: false)
    try rig.copy("magenta")
    check(try await rig.until { rig.waits == 1 }, "closing: the row waits for its small picture", "\(rig.waits) wait")
    rig.library.close()
    check(try await rig.until { rig.waits == 0 }, "closing: nothing waits any more", "\(rig.waits) wait")
    try await rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    do {
      try requireOrbitGuard()
      _ = NSApplication.shared
      NSApp.setActivationPolicy(.accessory)
      try await undo("a picture, then another picture", gone: ["red"], first: "red", then: "green")
      try await undo("a picture, nothing else chosen", gone: ["red"], first: "red", then: nil)
      try await undo("a picture, while another one loads", gone: ["red"], first: "red", then: "green", waits: false)
      try await undo("a text, then another text", gone: ["text one"], first: "text one", then: "text two")
      try await undo("a text, nothing else chosen", gone: ["text one"], first: "text one", then: nil)
      try await undo("a text, then a picture", gone: ["text one"], first: "text one", then: "green")
      try await undo("a picture, then a text", gone: ["red"], first: "red", then: "text two")
      try await undo("several clips, then a picture", gone: ["red", "text one", "blue"], first: "red", then: "green")
      try await undo("several clips, nothing else chosen", gone: ["red", "text one", "blue"], first: "red", then: nil)
      try await undo("a clip that isn't the selected one", gone: ["blue"], first: "red", then: "green")
      try await undoInAnotherView()
      try await refused()
      try await fast()
      try await late()
      try await leaving()
    } catch {
      check(false, "the probe ran to its end", "\(error)")
    }
    print("Library right picture: \(good) passed, \(bad) failed")
    if bad > 0 { exit(1) }
  }
}
