import AppKit
import ClipCore
import ClipCoreTestSupport

/// A pin tile is named after the app its clip came from. When macOS answers with that name after the
/// tile was made, the tile that stands gets it, with the page open and with the page left.
/// Synthetic clips and two apps every Mac has, own store and defaults, offscreen.
@main @MainActor
enum PinNamesAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0, copies = 0
  static let library = LibraryWindow()
  static let meter = "com.apple.DigitalColorMeter", monitor = "com.apple.ActivityMonitor"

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
    // The sidebar asks for the names of the 20 busiest apps. The two that are pinned aren't among them.
    for i in 0..<40 { _ = try copy(store, from: "com.example.app\(i % 20)") }
    for app in [meter, monitor] { try store.pin(try copy(store, from: app)) }

    library.show(store: store, settings: AppSettings(defaults: defaults), section: .tool(.queue), onCopy: { _, _, done in done(.init(result: .copiedOnly)) }, onStoreMutated: {})
    defer { library.close() }
    guard let window = library.activeWindow, let model = library.activeModel else { throw Failure(what: "No Library") }
    window.setContentSize(NSSize(width: 1160, height: 700))
    guard try await until({ tile(meter) != nil && tile(monitor) != nil && model.appInfos["com.example.app0"] != nil }),
          let first = tile(meter), let second = tile(monitor) else { throw Failure(what: "No pin tiles") }
    check(model.appInfos[meter] == nil && model.appInfos[monitor] == nil, "control: nobody asked for these two names yet")
    check(names(first) == Array(repeating: "DigitalColorMeter", count: 3) && names(second) == Array(repeating: "ActivityMonitor", count: 3),
          "control: until then a tile has the end of the bundle ID", "\(names(first) + names(second))")

    // The page is open, with the keyboard on the tile, when the answer comes.
    window.makeFirstResponder(first.parts[0])
    for _ in 0..<3 { _ = try copy(store, from: meter) }
    model.loadStats()
    guard try await until({ model.appInfos[meter] != nil }), let name = model.appInfos[meter]?.name else { throw Failure(what: "No answer for the first app") }
    check(name != "DigitalColorMeter", "control: macOS has another name for it", name)
    check(names(first) == Array(repeating: name, count: 3), "the open page: read and spoken, the tile has the name", "\(names(first))")
    check(tile(meter) === first && window.firstResponder === first.parts[0], "…it is the same tile, and the keyboard is still on it")
    check(model.appInfos[monitor] == nil && names(second) == Array(repeating: "ActivityMonitor", count: 3), "…and a tile without an answer stays as it was", "\(names(second))")

    // The page is left, and Clipboard's list asks.
    model.selectSection(.library)
    guard try await until({ model.appInfos[monitor] != nil }), let other = model.appInfos[monitor]?.name else { throw Failure(what: "No answer for the second app") }
    check(other != "ActivityMonitor", "control: macOS has another name for this one too", other)
    model.selectSection(.tool(.queue))
    try await Task.sleep(for: .milliseconds(400))
    check(tile(monitor) === second && tile(meter) === first, "back on the page: the tiles are the ones that were built")
    check(names(second) == Array(repeating: other, count: 3), "…and read and spoken, the name is right", "\(names(second))")
    check(names(first) == Array(repeating: name, count: 3), "…the other one's too", "\(names(first))")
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
