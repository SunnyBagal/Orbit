import AppKit
import ClipCore
import ClipCoreTestSupport

/// Undo in the Library after the same text was copied again leaves one clip, with its pin and its places
/// in collections and the queue. Synthetic text, own stores.
@main @MainActor
enum CopyJoinAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func add(_ store: ClipStore, _ text: String, _ n: Int) throws -> ItemID {
    switch try store.ingest(RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic " + text))]),
                            context: CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))) {
    case .stored(let id), .merged(let id): return id
    default: throw Failure(what: "seed")
    }
  }

  static func undo() async throws {
    let store = try ClipStore(directory: try makeTemporaryStoreDirectory("join"))
    let hub = OrbitWorkspace.shared
    let first = try add(store, "twice", 1), other = try add(store, "other", 2)
    let shelfA = hub.data.shelves[0].id
    hub.update { $0.queue = [other.rawValue, first.rawValue]; $0.add(first.rawValue, to: shelfA) }
    let suite = "orbit-join-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = LibraryViewModel(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in },
                                 onStoreMutated: {}, onOpenSettings: {}, deleteUndoWindow: 60)
    guard let row = try store.page(.text, limit: 5).items.first(where: { $0.id == first }) else { throw Failure(what: "row") }
    model.delete(row)
    let again = try add(store, "twice", 3)
    try store.pin(again)
    hub.update { $0.queue.append(again.rawValue); $0.add(again.rawValue, to: shelfA) }
    check(again != first, "control: the text copied again is a clip of its own until Undo")
    check(model.undoPendingDelete(), "control: Undo works")
    let rows = try store.page(.text, limit: 10).items.filter { $0.title == "synthetic twice" }
    check(rows.count == 1, "delete, copy the same text again, Undo: one clip", "\(rows.count) clips")
    check(rows.allSatisfy(\.isPinned), "…pinned, as the newer one was")
    let ids = Set(rows.map(\.id.rawValue)), queue = hub.data.queue, shelf = hub.data.shelves[0].ids
    check(queue.first == other.rawValue && queue.count == 2 && ids.contains(queue.last ?? ""), "…once in the queue, at its old place", "\(queue.count) in the queue")
    check(shelf.count == 1 && ids.contains(shelf[0]), "…once in its collection", "\(shelf.count) in the collection")
    try check(store.missingClips(Set(queue + shelf)).isEmpty, "…and nothing points to a clip that is gone")
    _ = try add(store, "twice", 4)
    let after = try store.page(.text, limit: 10).items.filter { $0.title == "synthetic twice" }
    check(after.count == 1, "…and one after a third copy", "\(after.count) clips")
    hub.update { $0.queue = []; $0.shelves[0].ids = [] }
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try await undo() } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
