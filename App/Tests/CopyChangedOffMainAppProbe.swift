import AppKit
import ClipCore
import ClipCoreTestSupport
import SQLite3

/// "Copy Changed" reads and asks the store off the main thread. Measured in the main thread's own processor
/// time, which a busy Mac doesn't stretch as it does a clock: one question about a clip of very many parts
/// costs a lot, and between the press and the write the main thread may spend only a small part of that.
/// A made-up text, a private store and a private pasteboard only; no window.
@main @MainActor
enum CopyChangedOffMainAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static let parts = 1_000_000
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String) {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name) | \(seen)")
  }
  /// Milliseconds of processor time that the calling thread has used.
  static func used() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000 }

  static func main() {
    var finished = false
    Task { @MainActor in
      await verify()
      finished = true
    }
    // An event that AppKit posts stops the loop an async main runs on, which exits zero early.
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
  }

  static func verify() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try requireOrbitGuard(); try await run() } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }

  static func run() async throws {
    let folder = try makeTemporaryStoreDirectory("copy-changed-off-main")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    let suite = "orbit-copy-changed-off-main-\(UUID())", defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    guard case .stored(let id) = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("made up text"))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.notes", now: Date(timeIntervalSince1970: 1_765_000_000))) else {
      throw Failure(description: "A synthetic clip was not stored")
    }
    try await store.drainBackgroundWork()

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    var atWrite: Double?
    // Without its window: nothing is drawn, so the main thread has nothing else to do.
    let model = LibraryViewModel(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in },
                                 onStoreMutated: {}, onOpenSettings: {}, onCopyText: {
      let write = Paster.textCopy(to: board)
      return { text in
        if text != nil { atWrite = used() }
        return write(text)
      }
    })
    let item = try store.summary(id)

    // Only now, so that `item` doesn't hold these parts.
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK,
          sqlite3_busy_timeout(db, 5000) == SQLITE_OK,
          sqlite3_exec(db, """
            INSERT INTO representation (itemId, ord, pasteboardItem, type, data)
            WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < \(parts))
            SELECT item.id, 1000 + x, 0, 'com.example.made-up.' || x, x'' FROM item, n
            """, nil, nil, nil) == SQLITE_OK else { throw Failure(description: "The parts were not added") }

    // What one question costs on this thread. The cheapest of three, so the limit is the strictest one.
    var cost = Double.infinity
    for _ in 0..<3 {
      let start = used()
      let count = try store.summary(id).representationTypes.count
      guard count == parts + 1 else { throw Failure(description: "The clip has \(count) parts") }
      cost = min(cost, used() - start)
    }
    check(cost > 100, "control: a question on the main thread costs it a lot", "\(Int(cost)) ms of processor time")

    let start = used()
    model.copyChanged(item, .capitals)
    for _ in 0..<1500 where atWrite == nil && model.statusBanner == nil { try await Task.sleep(for: .milliseconds(20)) }
    check(board.string(forType: .string) == "MADE UP TEXT", "control: the changed text is copied", "\(model.statusBanner?.message ?? "no note")")
    guard let atWrite else { throw Failure(description: "Nothing was written") }
    check(atWrite - start < cost / 4, "the store is asked off the main thread",
          "the main thread used \(Int(atWrite - start)) ms from the press to the write, one question costs \(Int(cost))")
  }
}
