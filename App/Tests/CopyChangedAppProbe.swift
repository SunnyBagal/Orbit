import AppKit
import ClipCore
import ClipCoreTestSupport
import SQLite3
import os

/// "Copy Changed" in the Library's menu for one text: what the menu offers, that the changed text is an
/// ordinary new copy and the stored clip stays as it was, and that nothing comes back that is deleted or
/// turned out to be secret. Every case runs and is reported before the probe fails.
/// Made-up texts, a private store, private pasteboards and off-screen windows only.
@main @MainActor
enum CopyChangedAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(ok || seen.isEmpty ? "" : " | " + seen)")
  }
  static func wait(_ what: String, _ ok: () -> Bool) async throws {
    for _ in 0..<150 { if ok() { return }; try await Task.sleep(for: .milliseconds(20)) }
    throw Failure(description: "Timed out: \(what)")
  }
  /// Holds the queue that saves copies, as a long index write does.
  final class Hold: @unchecked Sendable {
    private let lock = NSLock()
    private var isOn = false
    func set(_ on: Bool) { lock.withLock { isOn = on } }
    func pause() { if lock.withLock({ isOn }) { Thread.sleep(forTimeInterval: 0.4) } }
  }

  static func main() {
    var finished = false
    Task { @MainActor in
      await verify()
      finished = true
    }
    // Button tracking can stop the loop an async main runs on, which exits zero early.
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
  }

  static func verify() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do { try await run() } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }

  static func run() async throws {
    let folder = try makeTemporaryStoreDirectory("copy-changed")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store"))
    let suite = "orbit-copy-changed-\(UUID())", defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    settings.values.secureTextExportDirectory = folder.path
    settings.values.imageExportDirectory = folder.path

    var change = 0
    func ingest(_ parts: [(String, Provider)]) throws -> ItemID {
      change += 1
      guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: change, parts), context: CaptureContext(
        frontmostAppBundleID: "com.example.notes", now: Date(timeIntervalSince1970: 1_765_000_000 + Double(change)))) else {
        throw Failure(description: "A synthetic clip was not stored")
      }
      return id
    }
    func text(_ s: String) throws -> ItemID { try ingest([(PasteboardTypes.plainText, .text(s))]) }
    let rich = try ingest([(PasteboardTypes.plainText, .text("made up  straße")),
                           (PasteboardTypes.rtf, .bytes(Data(#"{\rtf1 made up  stra\'dfe}"#.utf8)))])
    let link = try text("https://example.com/a?id=7&utm_source=mail#part")
    let long = try text("https://example.com/?q=" + String(repeating: "x", count: 1_200) + " and more")
    let staged = try text("made up staged"), slow = try text("made up slow")
    // Without formatting a text of spaces alone isn't kept.
    let blank = try ingest([(PasteboardTypes.plainText, .text(" \n  ")), (PasteboardTypes.rtf, .bytes(Data(#"{\rtf1  \par  }"#.utf8)))])
    let going = try text("going away"), ruled = try text("made up rule")
    let paper = folder.appendingPathComponent("paper.txt")
    try Data("paper".utf8).write(to: paper)
    let file = try ingest([(PasteboardTypes.fileURL, .bytes(paper.dataRepresentation)), (PasteboardTypes.plainText, .text("paper.txt"))])
    let picture = try ingest([(PasteboardTypes.png, .bytes(Synthetic.image(width: 60, height: 40, format: .png, seed: 4)))])
    try await store.drainBackgroundWork()

    let board = NSPasteboard.withUniqueName(), hold = Hold()
    board.clearContents()
    let capture = CaptureService(store: store, captureCurrentOnStart: false, defaults: defaults, pasteboard: board,
                                 beforeIngest: { hold.pause() })
    capture.start()
    defer { capture.stop(); board.releaseGlobally() }
    // Called when the copy asks whether something newer came, and when it writes.
    var onAsk: (() -> Void)?, onWrite: (() -> Void)?
    let library = LibraryWindow()
    defer { library.close() }
    library.show(store: store, settings: settings, onCopy: { _, _, done in done(.init(result: .copiedOnly)) },
                 onStoreMutated: {}, onCopyText: {
      let write = Paster.textCopy(to: board)
      return { text in
        if text == nil { onAsk?() } else { onWrite?() }
        return write(text)
      }
    })
    guard let window = library.activeWindow, let content = window.contentView, let model = library.activeModel,
          let feed = library.probeController?.probeFeedTable else { throw Failure(description: "No Library") }
    window.setContentSize(NSSize(width: 1340, height: 1400))
    try await wait("the clips") { model.items.count == 10 && model.showsCurrentView && !model.isLoadingPage }
    content.layoutSubtreeIfNeeded()

    func menu(_ id: ItemID) throws -> NSMenu {
      guard let row = library.probeController?.probeRow(of: id) else { throw Failure(description: "No row") }
      let rect = feed.rect(ofRow: row), at = feed.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
      let event = NSEvent.mouseEvent(with: .rightMouseDown, location: at, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                     context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
      guard let menu = feed.menu(for: event) else { throw Failure(description: "A right-click on a row opens no menu") }
      return menu
    }
    func changes(_ id: ItemID) throws -> [NSMenuItem]? { try menu(id).items.first { $0.title == "Copy Changed" }?.submenu?.items }
    func press(_ item: NSMenuItem) throws {
      guard item.isEnabled, let action = item.action else { throw Failure(description: "\(item.title) is off") }
      _ = NSApp.sendAction(action, to: item.target, from: item)
    }
    func choose(_ title: String, _ id: ItemID) throws {
      guard let item = try changes(id)?.first(where: { $0.title == title }) else { throw Failure(description: "No \(title)") }
      model.statusBanner = nil
      try press(item)
    }
    func note() async throws -> String {
      try await wait("a note") { model.statusBanner != nil }
      return model.statusBanner?.message ?? ""
    }
    func save() async { capture.captureNow(); await capture.drain() }
    var titles: [String] { ((try? store.page(.text, limit: 50).items) ?? []).map(\.title) }

    // The menu.
    let names = ["CAPITALS", "small letters", "Title Letters", "Remove Extra Spaces", "Clean Link"]
    let offered = try changes(rich) ?? []
    check(offered.map(\.title) == names, "a text offers the five changes", "\(offered.map(\.title))")
    check(offered.map(\.isEnabled) == [true, true, true, true, false], "Clean Link is grey for a text that is no link")
    check(try changes(link)?.last?.isEnabled == true, "…and live for a link")
    check(try changes(file) == nil && changes(picture) == nil, "a file and a picture don't offer it")
    let entries = try menu(rich).items.filter { !$0.isSeparatorItem }.count
    print("     entries in a text's menu: \(entries), under Copy Changed: \(offered.count)")

    // Each change is one new clip, and the stored one stays.
    let before = try store.summary(rich), parts = try store.representations(rich)
    for (title, id, wanted, said) in [
      ("CAPITALS", rich, "MADE UP  STRASSE", "Copied in capitals"),
      ("small letters", ruled, "made up rule", "Nothing to change. Copied as plain text"),
      ("Title Letters", rich, "Made Up  Straße", "Copied in title letters"),
      ("Remove Extra Spaces", rich, "made up straße", "Copied without extra spaces"),
      ("Clean Link", link, "https://example.com/a?id=7#part", "Copied without tracking codes"),
    ] {
      let count = titles.count
      try choose(title, id)
      let note = try await note()
      check(note == said, "\(title): the note", note)
      check(board.string(forType: .string) == wanted && board.data(forType: .rtf) == nil, "\(title): plain text on the clipboard")
      await save()
      let isNew = id != ruled
      check(titles.count == count + (isNew ? 1 : 0) && titles.first == wanted, "\(title): \(isNew ? "one new clip" : "no second clip")",
            "\(titles.count - count) more")
    }
    check(try store.summary(rich) == before && store.representations(rich) == parts, "the stored clip is as it was, with its formatting")

    // Nothing to copy: the clipboard keeps what it has.
    var count = board.changeCount
    try choose("Remove Extra Spaces", blank)
    var said = try await note()
    check(said.hasPrefix("Only spaces") && board.changeCount == count, "a text of spaces alone: nothing written", said)
    try choose("Clean Link", long)
    said = try await note()
    check(said.hasPrefix("This text isn’t one web link") && board.changeCount == count, "a long text that only starts as a link: nothing written", said)

    // A newer copy wins.
    try choose("CAPITALS", going)
    board.clearContents()
    board.setString("made up newer", forType: .string)
    try await Task.sleep(for: .milliseconds(500))
    check(board.string(forType: .string) == "made up newer" && model.statusBanner == nil, "a newer copy stays, and nothing is claimed")
    await save()

    // Rules about what is saved.
    try store.update { $0.regexRules = ["MADE UP RULE"] }
    try choose("CAPITALS", ruled)
    _ = try await note()
    await save()
    check(board.string(forType: .string) == "MADE UP RULE" && !titles.contains("MADE UP RULE"), "a changed text that a rule skips isn't saved")
    try store.update { $0.regexRules = []; $0.paused = true }
    try choose("Title Letters", ruled)
    _ = try await note()
    await save()
    check(board.string(forType: .string) == "Made Up Rule" && !titles.contains("Made Up Rule"), "…nor is one while Orbit is paused")
    try store.update { $0.paused = false }

    // Deleted while its menu is open.
    count = board.changeCount
    guard let held = try changes(going)?.first else { throw Failure(description: "No menu to hold") }
    let token = try store.stageDelete([going])
    model.statusBanner = nil
    try press(held)
    said = try await note()
    check(said == "This clip is no longer in history." && board.changeCount == count, "a clip deleted a moment ago doesn't come back", said)
    try store.commitStagedDelete(token: token)
    model.statusBanner = nil
    try press(held)
    said = try await note()
    check(said == "This clip is no longer in history." && board.changeCount == count, "…nor does one deleted for good", said)

    // Deleted at the last moment, after the store was asked.
    var last: Int?
    onAsk = { last = last ?? (try? store.stageDelete([staged])) }
    try choose("CAPITALS", staged)
    said = try await note()
    onAsk = nil
    check(last != nil && said == "This clip is no longer in history." && board.changeCount == count, "…nor one deleted right before the write", said)

    // A delete that takes seconds, as one of very many clips can, begins before the write.
    func execute(_ sql: String) throws {
      var db: OpaquePointer?
      defer { sqlite3_close(db) }
      guard sqlite3_open(folder.appendingPathComponent("store/orbit.sqlite").path, &db) == SQLITE_OK,
            sqlite3_busy_timeout(db, 2000) == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure(description: "sql") }
    }
    try execute("""
      CREATE VIEW slow AS WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < 20000000) SELECT count(*) AS c FROM n;
      CREATE TRIGGER slow_delete BEFORE DELETE ON item BEGIN SELECT c FROM slow; END
      """)
    let isDone = OSAllocatedUnfairLock(initialState: false)
    var job: Task<Bool, Never>?, isBusyAtWrite: Bool?
    onAsk = {
      guard job == nil else { return }
      job = Task.detached {
        defer { isDone.withLock { $0 = true } }
        return (try? store.delete(slow)) != nil
      }
      Thread.sleep(forTimeInterval: 0.15) // until the delete holds the store
    }
    onWrite = { isBusyAtWrite = !isDone.withLock { $0 } }
    try choose("CAPITALS", ruled)
    said = try await note()
    (onAsk, onWrite) = (nil, nil)
    check(isBusyAtWrite == true && said == "Copied in capitals", "a long delete doesn't hold the window up before the write", said)
    check(await job?.value == true, "control: that delete goes through")
    try execute("DROP TRIGGER slow_delete; DROP VIEW slow")

    // Saved, then marked as secret by its app, and Copy Changed before Orbit has judged the mark.
    await save()
    board.clearContents()
    board.setString("made up password", forType: .string)
    await save()
    guard let secret = try store.page(.text, limit: 1).items.first, secret.title == "made up password" else { throw Failure(description: "The copy wasn't saved") }
    board.setString("", forType: NSPasteboard.PasteboardType(PasteboardTypes.concealed))
    count = board.changeCount
    hold.set(true)
    model.statusBanner = nil
    model.copyChanged(secret, .capitals)
    said = try await note()
    hold.set(false)
    await save()
    check(said == "This clip is no longer in history." && board.changeCount == count, "a clip that turns out to be secret isn't copied changed", said)
    check(!titles.contains { $0.lowercased() == "made up password" }, "…and is nowhere in history")
  }
}
