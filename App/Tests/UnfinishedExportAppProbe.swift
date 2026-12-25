import AppKit
import ClipCore
import ClipCoreTestSupport

/// The start of Orbit removes the hidden files that a killed Orbit noted, in the background, and nothing
/// else beside them. After that, saving a file or a ZIP leaves neither a hidden file nor a note. The
/// notes are written out here as they are on disk; the core tests cover which files must stay.
/// Synthetic files in disposable folders, a private pasteboard, and nothing that listens or shows.
@main
@MainActor
enum UnfinishedExportAppProbe {
  static var failed = 0
  static let files = FileManager.default

  static func check(_ ok: Bool, _ what: String, _ detail: String = "") {
    print((ok ? "ok    " : "FAULT ") + what + (detail.isEmpty ? "" : " (\(detail))"))
    if !ok { failed += 1 }
  }

  static func names(_ folder: URL) -> Set<String> { Set((try? files.contentsOfDirectory(atPath: folder.path)) ?? []) }

  static func run() async throws {
    let root = try makeTemporaryStoreDirectory("unfinished-export"), suite = "orbit-unfinished-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!, pasteboard = NSPasteboard.withUniqueName()
    defer {
      try? files.removeItem(at: root)
      defaults.removePersistentDomain(forName: suite)
      pasteboard.releaseGlobally()
    }
    HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: true)
    let data = root.appendingPathComponent("store"), folder = root.appendingPathComponent("folder")
    let notes = data.appendingPathComponent("unfinished-exports")
    for directory in [folder, notes] { try files.createDirectory(at: directory, withIntermediateDirectories: true) }

    // Both kinds of file, left by a process that has ended: no process has a number this high.
    let ids = [UUID().uuidString, UUID().uuidString]
    let left = [".orbit-export-\(ids[0]).tmp", ".\(ids[1]).orbit-partial"]
    for (id, name) in zip(ids, left) {
      let path = folder.appendingPathComponent(name)
      try Data("synthetic leftover".utf8).write(to: path)
      try JSONEncoder().encode(["path": path.path]).write(to: notes.appendingPathComponent("9999999-1700000000000000-\(id)"))
    }
    // The same kind of name, but nobody noted it.
    let unnoted = ".orbit-export-\(UUID().uuidString).tmp"
    try Data("synthetic".utf8).write(to: folder.appendingPathComponent(unnoted))

    var environment = LaunchEnvironment()
    environment.makeStatusItem = { nil }
    environment.makeSettings = { AppSettings(defaults: defaults, loginStatus: { .notRegistered }) }
    environment.ordinaryStore = data
    environment.openBenchStore = { nil }
    environment.isBenchLaunch = { false }
    environment.makeCapture = { CaptureService(store: $0, captureCurrentOnStart: $1, defaults: defaults, pasteboard: pasteboard) }
    environment.startCapture = { _ in }
    environment.startDrops = { _ in }
    environment.registerHotkey = { _ in }
    environment.requestAccessibility = {}
    environment.explainUnavailable = { _ in false }
    let app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
    app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    let end = Date() + 10
    while Date() < end, !names(folder).isDisjoint(with: left) || !names(notes).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    check(names(folder) == [unnoted], "a start removes the noted files, and only those", "\(names(folder).count - 1) of 2 left")
    check(names(notes).isEmpty, "…and their notes", "\(names(notes).count) of 2 left")

    let store = try ClipStore(directory: root.appendingPathComponent("clips"))
    _ = try store.ingest(RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic clip"))]), context: CaptureContext())
    let items = try store.libraryPage(limit: 10).items, source = root.appendingPathComponent("source.txt")
    try Data("synthetic file".utf8).write(to: source)
    try ClipBundle.copyFile(source, to: folder.appendingPathComponent("copy.txt"))
    try ClipBundle.writeArchive(items, from: store, to: folder.appendingPathComponent("clips.zip"), replacing: false)
    check(names(folder).subtracting(left) == [unnoted, "copy.txt", "clips.zip"] && names(notes).filter { !$0.hasPrefix("9999999-") }.isEmpty,
          "control: a file and a ZIP are saved, without a hidden file or a note")
    withExtendedLifetime(app) {}
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do { try await run() } catch { check(false, "stopped", "\(error)") }
    print(failed == 0 ? "Unfinished exports: every check passed." : "Unfinished exports: \(failed) checks failed.")
    if failed > 0 { exit(1) }
  }
}
