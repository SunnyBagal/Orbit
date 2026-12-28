import AppKit
import ClipCore
import ClipCoreTestSupport

/// Several clips are copied as one text. While that is read, the app of the newest copy marks it as secret. What was
/// read before must not come back as a new copy.
/// Synthetic content, private pasteboards, own stores and defaults; no window.
@main @MainActor
enum SelectionTakenBackAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String) {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name) | \(seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

  @MainActor final class Rig {
    let suite = "orbit-selection-taken-back-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService, model: LibraryViewModel
    let other: ItemID
    private(set) var copy = ItemID("")
    /// `older`: a clip with the same text, so the copy joins it.
    init(older: Bool) throws {
      defaults = UserDefaults(suiteName: suite)!
      let store = try ClipStore(directory: makeTemporaryStoreDirectory("selection-taken-back")), board = board
      self.store = store
      func ingest(_ count: Int, _ type: String, _ text: String) throws -> ItemID {
        guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: count, [(type, .text(text))]), context: CaptureContext()) else { throw Failure(what: "not stored") }
        return id
      }
      other = try ingest(1_000_000, PasteboardTypes.plainText, "synthetic other")
      if older { copy = try ingest(1_000_001, PasteboardTypes.plainText, "synthetic late") }
      capture = CaptureService(store: store, captureCurrentOnStart: false, defaults: defaults, pasteboard: board)
      model = LibraryViewModel(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, done in done(.init(result: .copiedOnly)) },
                               onStoreMutated: {}, onOpenSettings: {}, onCopyText: { Paster.textCopy(to: board) })
      capture.start()
    }
    func settle() async { await capture.drain(); await SelectionTakenBackAppProbe.pause(20); await capture.drain() }
    /// The newest copy, saved, with its timed looks over.
    func take(older: Bool) async throws {
      board.clearContents()
      board.setString("synthetic late", forType: .string)
      capture.captureNow(); await settle()
      await SelectionTakenBackAppProbe.pause(130)
      capture.captureNow(); await settle()
      guard let found = try store.page(.text, limit: 50).items.first(where: { $0.id != other }) else { throw Failure(what: "the copy isn’t saved") }
      guard try store.exportableText(for: found.id).contains("late") else { throw Failure(what: "the clip has no late text") }
      if older, found.id != copy { throw Failure(what: "the copy didn’t join the older clip") }
      copy = found.id
    }
    func mark() { board.setData(Data(), forType: .init(PasteboardTypes.concealed)) }
    func note() async throws -> String {
      for _ in 0..<300 { if let text = model.statusBanner?.message { return text }; await SelectionTakenBackAppProbe.pause(10) }
      throw Failure(what: "no note")
    }
    /// Whether the text is on the clipboard as Orbit wrote it, or in a clip.
    func hasLate() async throws -> (board: Bool, store: Bool) {
      capture.captureNow(); await settle()
      let isWritten = board.types?.contains(.init(PasteboardTypes.concealed)) != true && board.string(forType: .string)?.lowercased().contains("late") == true
      let isKept = try store.page(.text, limit: 50).items.contains { try store.exportableText(for: $0.id).lowercased().contains("late") }
      return (isWritten, isKept)
    }
    func end() async { await settle(); capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  static func selection(marked: Bool, older: Bool) async throws {
    let rig = try Rig(older: older)
    try await rig.take(older: older)
    // Without a list on screen nothing is loaded, so the checks are set directly.
    rig.model.marks.checkAll(try [rig.other, rig.copy].map { ClipMark(id: $0, form: ClipForm(try rig.store.summary($0))) })
    rig.model.copyPicked()
    if marked { rig.mark() } // before the texts are read, and nobody looks until they are
    let note = try await rig.note(), late = try await rig.hasLate()
    if marked, !older {
      check(!late.board && !late.store && note == "Couldn’t copy this selection.", "a copy that is a clip of its own, marked while it is read: its text isn’t copied",
            "clipboard \(late.board), history \(late.store), \(note)")
    } else {
      // An older clip had this text before the secret copy, and keeps it.
      check(late.board && note == "Copied 2 clips", "control: \(older ? "the copy had joined an older clip with the same text, marked" : "not marked"): copied", "clipboard \(late.board), \(note)")
    }
    await rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try requireOrbitGuard() } catch { print("STOPPED \(error)"); exit(2) }
    for (marked, older) in [(true, false), (false, false), (true, true)] {
      do { try await selection(marked: marked, older: older) } catch { check(false, "marked \(marked), older \(older): didn’t get to its check", "\(error)") }
    }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
