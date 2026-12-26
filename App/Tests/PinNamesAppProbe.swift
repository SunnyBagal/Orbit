import AppKit
import ClipCore
import ClipCoreTestSupport

/// A pin tile is named after the app its clip came from. When macOS answers with that name after the
/// tile was made, the tile that stands gets it, with the page open and with the page left. The page asks
/// for the names itself, once for each change of its pins. The probe holds back the news of an answer.
/// Synthetic clips and three apps every Mac has, own store and defaults, offscreen.
@main @MainActor
enum PinNamesAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0, copies = 0
  static let library = LibraryWindow()
  static let meter = "com.apple.DigitalColorMeter", monitor = "com.apple.ActivityMonitor", editor = "com.apple.ScriptEditor2"
  static var holds = true, held = 0

  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
  static func tile(_ app: String) -> PinTile? {
    all(library.activeWindow!.contentView!).lazy.compactMap { $0 as? PinTile }.first { $0.item.sourceApp == app }
  }
  /// The name as it is read, and as it is spoken by the tile and its pin.
  static func names(_ tile: PinTile) -> [String] {
    let read = all(tile).compactMap { ($0 as? NSTextField)?.stringValue }.first ?? ""
    return [read] + zip(tile.parts, ["Preview ", "Unpin "]).map { String(($0.accessibilityLabel() ?? "").dropFirst($1.count)) }
  }
  static func until(_ ok: () -> Bool) async throws -> Bool {
    for _ in 0..<500 where !ok() { try await Task.sleep(for: .milliseconds(10)) }
    return ok()
  }
  static func copy(_ store: ClipStore, from app: String) throws -> ItemID {
    copies += 1
    let outcome = try store.ingest(RecordingSnapshot(changeCount: copies, [(PasteboardTypes.plainText, .text("synthetic clip \(copies)"))]),
                                   context: CaptureContext(frontmostAppBundleID: app, now: Date(timeIntervalSince1970: 1_765_500_000 + Double(copies))))
    guard case .stored(let id) = outcome else { throw Failure(what: "A clip was not stored") }
    return id
  }

  static func run() async throws {
    let folder = try makeTemporaryStoreDirectory("pin-names")
    let suite = "orbit-pin-names-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = try ClipStore(directory: folder)
    // The sidebar asks for the names of the 20 busiest apps. The pinned ones aren't among them.
    for i in 0..<40 { _ = try copy(store, from: "com.example.app\(i % 20)") }
    for app in [meter, monitor] { try store.pin(try copy(store, from: app)) }

    library.show(store: store, settings: AppSettings(defaults: defaults), section: .tool(.queue), onCopy: { _, _, done in done(.init(result: .copiedOnly)) }, onStoreMutated: {})
    defer { library.close() }
    guard let window = library.activeWindow, let model = library.activeModel, let tell = model.onChange else { throw Failure(what: "No Library") }
    model.onChange = { kind in
      if case .feedAppMetadata = kind, holds { held += 1 } else { tell(kind) }
    }
    func release() { holds = false; if held > 0 { held = 0; tell(.feedAppMetadata) } }
    func raw(_ app: String) -> [String] { Array(repeating: String(app.split(separator: ".").last!), count: 3) }
    func right(_ app: String) -> [String] { Array(repeating: model.appInfos[app]?.name ?? "no answer", count: 3) }
    window.setContentSize(NSSize(width: 1160, height: 700))

    // The Library opens on this page, and no other section is ever shown.
    guard try await until({ tile(meter) != nil && tile(monitor) != nil }), let first = tile(meter), let second = tile(monitor) else { throw Failure(what: "No pin tiles") }
    check(names(first) == raw(meter) && names(second) == raw(monitor), "control: before the answer a tile has the end of the bundle ID", "\(names(first) + names(second))")
    check(try await until { model.appInfos[meter] != nil && model.appInfos[monitor] != nil && held > 0 }, "the page itself asks for the names of its pins' apps")
    check(right(meter) != raw(meter) && right(monitor) != raw(monitor), "control: macOS has other names for them", "\(right(meter)[0]), \(right(monitor)[0])")
    window.makeFirstResponder(first.parts[0])
    release()
    check(names(first) == right(meter) && names(second) == right(monitor), "the open page: read and spoken, the tiles have the names", "\(names(first) + names(second))")
    check(tile(meter) === first && tile(monitor) === second && window.firstResponder === first.parts[0], "…they are the same tiles, and the keyboard is still where it was")

    // One more pin. The page is left before the answer to it comes.
    model.selectSection(.library)
    try await Task.sleep(for: .milliseconds(100))
    // Clipboard's list would ask for a new clip's app too, so the clip comes after it was read.
    holds = true
    held = 0
    try store.pin(try copy(store, from: editor))
    check(model.appInfos[editor] == nil, "control: nobody asked for the new pin's app yet")
    model.selectSection(.tool(.queue))
    guard try await until({ tile(editor) != nil }), let third = tile(editor), let kept = tile(meter) else { throw Failure(what: "No tile for the new pin") }
    check(names(third) == raw(editor) && names(kept) == right(meter), "control: the new tile has no name yet, the others have theirs", "\(names(third))")
    check(try await until { model.appInfos[editor] != nil && held > 0 }, "the page asks for the new pin's app")
    model.selectSection(.library)
    try await Task.sleep(for: .milliseconds(100))
    release()
    model.selectSection(.tool(.queue))
    try await Task.sleep(for: .milliseconds(400))
    check(tile(editor) === third && tile(meter) === kept, "answered while the page was away: the tiles are the ones that were built")
    check(names(third) == right(editor) && right(editor) != raw(editor), "…and read and spoken, the name is right", "\(names(third))")

    // The same pins again: nothing to ask. A name that is gone from memory meanwhile stays on its tile.
    model.selectSection(.library)
    try await Task.sleep(for: .milliseconds(400))
    let name = names(kept)
    model.appInfos[meter] = nil
    model.selectSection(.tool(.queue))
    try await Task.sleep(for: .milliseconds(600))
    check(model.appInfos[meter] == nil, "a visit without a change of the pins doesn't ask again")
    tell(.feedAppMetadata)
    check(tile(meter) === kept && names(kept) == name && name != raw(meter), "…and the tile keeps its name", "\(names(kept))")
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do { try requireOrbitGuard(); try await run() } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
