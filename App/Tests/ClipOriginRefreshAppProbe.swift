import AppKit
import ClipCore
import ClipCoreTestSupport

/// P3: the same text copied from a second app keeps its row but changes its source. The panel row
/// must name the latest app after the next reload. Synthetic text and bundle IDs only.
@main
@MainActor
enum ClipOriginRefreshAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func main() async {
    do {
      try requireOrbitGuard()
      _ = NSApplication.shared
      NSApp.setActivationPolicy(.prohibited)
      try await verify()
    } catch {
      print("ClipOriginRefreshAppProbe: \(error)")
      exit(1)
    }
  }

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("clip-origin-refresh")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    let list = TextListController(store: store)
    let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 440, height: 400),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = list.scrollView
    window.orderFront(nil)
    defer { window.close() }

    var count = 0
    func copy(from app: String) throws -> ItemID {
      count += 1
      let outcome = try store.ingest(
        RecordingSnapshot(changeCount: count, [(PasteboardTypes.plainText, .text("Synthetic repeat"))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.\(app)", now: Date()))
      switch outcome {
      case .stored(let id), .merged(let id): return id
      default: throw Failure(description: "The fixture was not stored")
      }
    }
    func labels() -> [String] {
      list.table.layoutSubtreeIfNeeded()
      guard let cell = list.table.view(atColumn: 0, row: 0, makeIfNecessary: true) else { return [] }
      return cell.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden }.map(\.stringValue)
    }
    func settles(on app: String, _ message: String) async throws {
      let deadline = ContinuousClock.now + .seconds(3)
      while !labels().contains(app) {
        guard ContinuousClock.now < deadline else { throw Failure(description: message) }
        try await Task.sleep(for: .milliseconds(10))
      }
    }

    let id = try copy(from: "probealpha")
    list.reload()
    try await settles(on: "Probealpha", "The first source never appeared")

    // Closed and reopened.
    try require(try copy(from: "probebravo") == id, "The second copy did not keep its row")
    list.releaseWindow()
    list.reload()
    try require(labels().contains("Probealpha"), "The row went blank while its source was read again")
    try await settles(on: "Probebravo", "P3 the reopened panel still names the first app")

    // Copied while the panel is open.
    try require(try copy(from: "probecharlie") == id, "The third copy did not keep its row")
    list.reloadAfterCapture()
    try await settles(on: "Probecharlie", "P3 the open panel still names an earlier app")

    // A copy that lands while the previous source is still being read.
    _ = try copy(from: "probedelta")
    list.reloadAfterCapture()
    _ = labels()
    await Task.yield()
    _ = try copy(from: "probeecho")
    list.reloadAfterCapture()
    try await settles(on: "Probeecho", "P3 a read already under way kept the older app")
    try await Task.sleep(for: .milliseconds(150))
    try require(labels().contains("Probeecho"), "P3 a late read brought the older app back")
    print("Panel source badge follows the latest app, reopened, open and mid-read.")
  }
}
