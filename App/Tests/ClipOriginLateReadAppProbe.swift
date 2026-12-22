import AppKit
import ClipCore
import ClipCoreTestSupport
import os

/// A source read that began before a copy ends after it. The row may show the old app meanwhile, but
/// must be read again. The probe holds the read open, so nothing depends on timing.
@main @MainActor
enum ClipOriginLateReadAppProbe {
  static var failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if !ok { failures += 1 }
    print((ok ? "ok " : "FAIL ") + what)
  }

  static func main() async {
    do {
      try requireOrbitGuard()
      _ = NSApplication.shared
      NSApp.setActivationPolicy(.prohibited)
      LibraryWindow.benchOffscreen = true
      try await verify()
    } catch {
      print("FAIL setup: \(error)")
      exit(1)
    }
    if failures > 0 { exit(1) }
    print("A read that began before a copy is never taken as fresh")
  }

  /// Waits up to five seconds. Only a failure uses all of it.
  static func wait(_ done: () -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while !done() {
      guard ContinuousClock.now < deadline else { return false }
      try await Task.sleep(for: .milliseconds(10))
    }
    return true
  }

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("clip-origin-late")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    func copy(_ count: Int, from app: String) throws -> ItemID {
      switch try store.ingest(
        RecordingSnapshot(changeCount: count, [(PasteboardTypes.plainText, .text("Synthetic repeat"))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.\(app)", now: Date())) {
      case .stored(let id), .merged(let id): return id
      default: throw CocoaError(.fileWriteUnknown)
      }
    }
    let reads = OSAllocatedUnfairLock(initialState: 0), hold = DispatchSemaphore(value: 0)
    let origins = ClipOrigins(store: store) { id in
      let found = try? store.summary(id)
      // Only the first read is held, after it has the old app.
      if reads.withLock({ $0 += 1; return $0 }) == 1 { hold.wait() }
      return found
    }
    var resolved = 0
    origins.onResolve = { _ in resolved += 1 }

    let id = try copy(1, from: "probealpha")
    check(origins.origin(id) == nil, "nothing is known at first")
    guard try await wait({ reads.withLock { $0 } == 1 }) else { hold.signal(); throw CocoaError(.fileReadUnknown) }
    check(try copy(2, from: "probebravo") == id, "the second copy keeps its row")
    origins.recheck()
    check(resolved == 0, "the first read is still open")
    hold.signal()
    check(try await wait { resolved == 1 }, "the late read ends")
    check(origins.origin(id)?.app == "Probealpha", "the row shows what is known")
    check(try await wait { resolved == 2 }, "and is read again")
    check(origins.origin(id)?.app == "Probebravo", "then names the latest app")
    check(reads.withLock { $0 } == 2, "a fresh source isn't read a third time")
    origins.clear()
  }
}
