import AppKit
import ClipCore
import ClipCoreTestSupport

/// The public "skipped" notice names the reason only, never an app bundle ID, while the app rules
/// still filter (synthetic store and bundle IDs, through the same polled ingest CaptureService uses):
/// - an ignored source app copying while another app is frontmost: skipped, notice names neither;
/// - an ignored frontmost app with no source marker: skipped, notice doesn't name it;
/// - an allowed source app while an ignored app is frontmost: stored (the source marker wins), no notice.
@main
@MainActor
enum CaptureSkipNoticeAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static let ignoredSource = "com.example.ignored-source"
  static let ignoredForeground = "com.example.ignored-foreground"
  static let allowedSource = "com.example.allowed-source"
  static let allowedForeground = "com.example.allowed-foreground"

  static func verify() throws {
    let folder = try makeTemporaryStoreDirectory("capture-skip-notice-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    var settings = Settings()
    settings.ignoredApps = [ignoredSource, ignoredForeground]
    let store = try ClipStore(directory: folder, settings: settings)
    var changeCount = 0

    func copy(source: String?, foreground: String?) throws -> IngestOutcome? {
      changeCount += 1
      var entries: [(String, Provider)] = [(PasteboardTypes.plainText, .text("synthetic copy \(changeCount)"))]
      if let source { entries.append((PasteboardTypes.source, .text(source))) }
      let polled = PolledCapture(
        changeCount: changeCount,
        context: CaptureContext(frontmostAppBundleID: foreground,
                                now: Date(timeIntervalSince1970: 1_765_300_000 + Double(changeCount))))
      return try store.ingest(RecordingSnapshot(changeCount: changeCount, entries), polled: polled)
    }

    func requireQuietNotice(_ outcome: IngestOutcome?, _ what: String) throws {
      let notice = try requireValue(CaptureService.skipNotice(for: outcome), "\(what): no notice for a skipped copy")
      try require(notice == "skipped reason=ignoredApp", "\(what): notice is \(notice.count) characters, not the reason alone")
      for id in [ignoredSource, ignoredForeground, allowedSource, allowedForeground, "com.example"] {
        try require(!notice.contains(id), "\(what): the notice names a bundle ID")
      }
    }

    // Source and foreground differ; the source is the ignored one.
    let bySource = try copy(source: ignoredSource, foreground: allowedForeground)
    try require(bySource == .skipped(.ignoredApp), "an ignored source app was not filtered: \(String(describing: bySource))")
    try requireQuietNotice(bySource, "ignored source, other app frontmost")

    // No source marker: the ignored frontmost app is filtered.
    let byForeground = try copy(source: nil, foreground: ignoredForeground)
    try require(byForeground == .skipped(.ignoredApp), "an ignored frontmost app was not filtered: \(String(describing: byForeground))")
    try requireQuietNotice(byForeground, "ignored frontmost app")

    // Source and foreground differ the other way: the allowed source wins, the copy is stored.
    let allowed = try copy(source: allowedSource, foreground: ignoredForeground)
    guard case .stored? = allowed else {
      throw Failure(description: "an allowed source app was filtered: \(String(describing: allowed))")
    }
    try require(CaptureService.skipNotice(for: allowed) == nil, "a stored copy produced a skipped notice")
    try require(CaptureService.skipNotice(for: nil) == nil, "no outcome produced a skipped notice")

    // Other reasons keep their plain reason notice.
    try require(CaptureService.skipNotice(for: .skipped(.concealed)) == "skipped reason=concealed",
                "the concealed notice changed")
  }

  static func requireValue<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw Failure(description: message) }
    return value
  }

  static func main() {
    do {
      try verify()
      print("PASS CaptureSkipNoticeAppProbe: app rules filter by source and foreground; the notice names no bundle ID")
      exit(EXIT_SUCCESS)
    } catch {
      print("FAIL CaptureSkipNoticeAppProbe: \(error)")
      exit(EXIT_FAILURE)
    }
  }
}
