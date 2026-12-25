import AppKit
import ClipCore
import ClipCoreTestSupport
import CryptoKit

/// Saving a file or a ZIP removes what a killed Orbit left in that same folder, and nothing else there.
/// The names are written out as they are on disk. The core tests cover the other kinds of save and the
/// names that must stay. Synthetic files in a disposable folder.
@main
@MainActor
enum UnfinishedExportAppProbe {
  struct Failure: Error { let what: String }
  static var failed = 0

  static func check(_ ok: Bool, _ what: String, _ detail: String = "") {
    print((ok ? "ok    " : "FAULT ") + what + (detail.isEmpty ? "" : " (\(detail))"))
    if !ok { failed += 1 }
  }

  /// The names of an owner on this Mac that has ended: no process has the number 99,999 or above.
  static func leftovers() -> [String] {
    var id = [UInt8](repeating: 0, count: 16), wait = timespec(tv_sec: 5, tv_nsec: 0)
    _ = gethostuuid(&id, &wait)
    let mac = SHA256.hash(data: Data(id)).prefix(4).map { String(format: "%02x", $0) }.joined()
    let owner = "\(mac)-9999999-1700000000000000-\(UUID().uuidString)"
    return [".orbit-export-\(owner).tmp", ".\(owner).orbit-partial"]
  }

  static func run() throws {
    let root = try makeTemporaryStoreDirectory("unfinished-export"), files = FileManager.default
    defer { try? files.removeItem(at: root) }
    let store = try ClipStore(directory: root.appendingPathComponent("store"))
    _ = try store.ingest(RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic clip"))]), context: CaptureContext())
    let items = try store.libraryPage(limit: 10).items
    let source = root.appendingPathComponent("source.txt")
    try Data("synthetic file".utf8).write(to: source)

    for (what, saved, save) in [
      ("a file", "copy.txt", { try ClipBundle.copyFile(source, to: $0) }),
      ("a ZIP", "clips.zip", { try ClipBundle.writeArchive(items, from: store, to: $0, replacing: false) }),
    ] as [(String, String, (URL) throws -> Void)] {
      let folder = root.appendingPathComponent(UUID().uuidString)
      try files.createDirectory(at: folder, withIntermediateDirectories: true)
      let other = ".\(UUID().uuidString).orbit-partial"
      for name in leftovers() + [other] { try Data("synthetic leftover".utf8).write(to: folder.appendingPathComponent(name)) }
      try save(folder.appendingPathComponent(saved))
      let left = Set(try files.contentsOfDirectory(atPath: folder.path))
      check(left.contains(saved), "control: \(what) is saved")
      check(left == [saved, other], "saving \(what) removes the leftovers of an ended Orbit, and only those", "\(left.count - 1) hidden files left")
    }
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do { try run() } catch { check(false, "stopped", "\(error)") }
    print(failed == 0 ? "Unfinished exports: every check passed." : "Unfinished exports: \(failed) checks failed.")
    exit(failed == 0 ? 0 : 1)
  }
}
