import AppKit
import ClipCore
import ClipCoreTestSupport

/// The export of a view takes its first 5,000 texts. When there are more it says so, in every
/// order: someone may clear the history afterwards. Synthetic clips in a disposable store.
@main
@MainActor
enum ExportFirstAppProbe {
  struct Failure: Error { let what: String }
  static var failed = 0
  static let texts = 5_003, part = "the first \(5_000.formatted()) of \(5_003.formatted()) clips"

  static func check(_ ok: Bool, _ what: String, _ detail: String = "") {
    print((ok ? "ok    " : "FAULT ") + what + (detail.isEmpty ? "" : " (\(detail))"))
    if !ok { failed += 1 }
  }

  static func run() async throws {
    let folder = try makeTemporaryStoreDirectory("export-first"), suite = "orbit-export-first-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer {
      try? FileManager.default.removeItem(at: folder)
      defaults.removePersistentDomain(forName: suite)
    }
    var limits = Settings()
    limits.historyLimit = 100_000
    let store = try ClipStore(directory: folder.appendingPathComponent("store"), settings: limits)
    let settings = AppSettings(defaults: defaults)
    settings.values.secureTextExportDirectory = folder.appendingPathComponent("export").path
    for index in 1...texts {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: index, [(PasteboardTypes.plainText, .text("synthetic-row-\(index)"))]),
        context: CaptureContext(now: Date(timeIntervalSince1970: Double(index))))
    }
    let model = LibraryViewModel(store: store, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
    defer { model.teardown() }

    func export(_ what: String) async throws -> (rows: Int, says: String) {
      guard let url = await model.exportCurrentViewToSecureText() else { throw Failure(what: "\(what): no file") }
      let rows = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "synthetic-row-").count - 1
      return (rows, model.statusBanner?.message ?? "")
    }
    for order in [ClipOrder.recent, .frequency] {
      model.clipOrder = order
      let whole = try await export(order.rawValue)
      check(whole.rows == 5_000, "control: \(order.rawValue): 5,000 texts are in the file", "\(whole.rows)")
      check(whole.says.contains(part), "\(order.rawValue): the line says that it is a part", whole.says.components(separatedBy: " to ")[0])
    }
    model.clipOrder = .recent
    // Three fewer: everything fits.
    let page = try store.libraryPage(limit: 3)
    for item in page.items { try store.delete(item.id) }
    let all = try await export("all")
    check(all.rows == 5_000 && all.says.hasPrefix("Exported ") && !all.says.contains("first"), "control: exactly 5,000 texts are all of them",
          all.says.components(separatedBy: " to ")[0])
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do { try await run() } catch { check(false, "stopped", "\(error)") }
    print(failed == 0 ? "Export of a part: every check passed." : "Export of a part: \(failed) checks failed.")
    if failed > 0 { exit(1) }
  }
}
