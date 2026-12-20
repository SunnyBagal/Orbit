import AppKit
import Carbon.HIToolbox
import ClipCore
import ClipCoreTestSupport

/// A link to a file that isn't there is never written to the pasteboard. Synthetic temporary files
/// and a private pasteboard; ⌘V is only counted.
/// - present, deleted, moved, mixed and unreachable files, in normal, plain-text and copy-only modes;
/// - nothing left to write: the pasteboard is unchanged, no ⌘V, and a message;
/// - a disk that doesn't answer never blocks the main thread or writes late;
/// - clips without file links finish before the call returns, with no check;
/// - Return in the panels, and Copy in the Library, show the message.
@main
@MainActor
enum MissingFileAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      let folder = try makeTemporaryStoreDirectory("missing-file")
      defer { try? FileManager.default.removeItem(at: folder) }
      let probe = try Probe(folder: folder)
      defer { probe.pasteboard.releaseGlobally() }
      try await probe.verifyPresentAndMissing()
      try await probe.verifyMixedFiles()
      try await probe.verifyMovedFile()
      try await probe.verifyImageWithDeadLink()
      try await probe.verifyUnreachableDisks()
      try await probe.verifyInterruptions()
      try probe.verifyNoDelayWithoutLinks()
      try await probe.verifyPanels()
      try await probe.verifyLibrary()
      print("Missing files: no dead link on any write path, messages, partial pastes, slow disks, and no delay for other clips passed.")
    } catch {
      print("Missing file probe failed: \(error)")
      exit(1)
    }
  }
}

@MainActor
private final class Probe {
  let pasteboard = NSPasteboard.withUniqueName()
  private let files: URL
  private let store: ClipStore
  private var ingested = 0
  private var posts = 0
  private let notFound = PasteNotice(title: "File not found.", detail: "It was moved or deleted.")

  init(folder: URL) throws {
    files = folder.appendingPathComponent("files", isDirectory: true)
    try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
    store = try ClipStore(directory: folder.appendingPathComponent("store", isDirectory: true))
  }

  private func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw MissingFileAppProbe.Failure(description: message) }
  }

  private func eventually(_ message: String, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while !condition() {
      try require(ContinuousClock.now < deadline, message)
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  // MARK: Fixtures

  private func makeFile(_ name: String) throws -> URL {
    let url = files.appendingPathComponent(name)
    try Data("synthetic".utf8).write(to: url)
    return url
  }

  /// A clip as Finder writes it: one pasteboard item per file, with its name as plain text.
  private func clip(_ links: [URL], text: String? = nil, extra: [(String, Provider)] = []) throws -> ItemID {
    ingested += 1
    var items = links.map { RecordingItem([(PasteboardTypes.fileURL, .bytes($0.dataRepresentation))]) }
    if text != nil || !extra.isEmpty {
      let first = links.first.map { [(PasteboardTypes.fileURL, Provider.bytes($0.dataRepresentation))] } ?? []
      let entries = first + (text.map { [(PasteboardTypes.plainText, Provider.text($0))] } ?? []) + extra
      items = [RecordingItem(entries)] + items.dropFirst()
    }
    let outcome = try store.ingest(
      RecordingSnapshot(changeCount: ingested, items: items),
      context: CaptureContext(frontmostAppBundleID: "com.example.files", now: Date().addingTimeInterval(Double(ingested))))
    guard case .stored(let id) = outcome else { throw MissingFileAppProbe.Failure(description: "Fixture was not stored: \(outcome)") }
    return id
  }

  private func reset() -> Int {
    posts = 0
    pasteboard.clearContents()
    pasteboard.setString("what was there", forType: .string)
    return pasteboard.changeCount
  }

  private func links() -> [String] {
    (pasteboard.pasteboardItems ?? []).compactMap { item in
      item.data(forType: .fileURL).flatMap { URL(dataRepresentation: $0, relativeTo: nil)?.lastPathComponent }
    }
  }

  private func paste(_ id: ItemID, _ mode: WriteMode, trusted: Bool = true, checker: FileLinkChecker = FileLinkChecker()) async throws -> Paster.Outcome {
    var outcome: Paster.Outcome?
    Paster.paste(id, mode: mode, store: store, decision: PasteDecision { trusted }, pasteboard: pasteboard, files: checker,
                 frontmostApp: { 1 }, postCommandV: { [weak self] in self?.posts += 1 }) { outcome = $0 }
    try await eventually("The paste never finished") { outcome != nil }
    return outcome!
  }

  private func requireUntouched(_ count: Int, _ what: String) throws {
    try require(pasteboard.changeCount == count && pasteboard.string(forType: .string) == "what was there", "\(what): the clipboard changed")
    try require(posts == 0, "\(what): ⌘V was posted")
  }

  // MARK: Checks

  func verifyPresentAndMissing() async throws {
    let file = try makeFile("Report one.pdf")
    let bare = try clip([file])
    let named = try clip([file], text: "Report one.pdf")
    for (id, mode) in [(bare, WriteMode.normal), (bare, .plainText), (bare, .copyOnly), (named, .normal)] {
      _ = reset()
      let outcome = try await paste(id, mode)
      try require(outcome == .init(result: mode == .copyOnly ? .copiedOnly : .pasted), "Present file, \(mode): \(outcome)")
      try require(links() == ["Report one.pdf"] && posts == (mode == .copyOnly ? 0 : 1), "Present file, \(mode): not pasted")
    }

    try FileManager.default.removeItem(at: file)
    for (id, mode) in [(bare, WriteMode.normal), (bare, .plainText), (bare, .copyOnly), (named, .normal), (named, .copyOnly)] {
      let count = reset()
      let outcome = try await paste(id, mode)
      try require(outcome == .init(result: .filesMissing, notice: notFound) && !outcome.didWrite, "Deleted file, \(mode): \(outcome)")
      try requireUntouched(count, "Deleted file, \(mode)")
    }
    // Plain text was asked for, and the clip has some.
    _ = reset()
    let text = try await paste(named, .plainText)
    try require(text == .init(result: .pasted, notice: .init(title: "File not found.", detail: "Pasted only the text.")), "Deleted file, its text: \(text)")
    try require(pasteboard.string(forType: .string) == "Report one.pdf" && links().isEmpty && posts == 1, "The text was not pasted alone")

    // The Library's Copy and Copy as Plain Text.
    let count = reset()
    var copied: Paster.Outcome?
    Paster.copy(named, plainText: false, store: store, pasteboard: pasteboard) { copied = $0 }
    try await eventually("Copy never finished") { copied != nil }
    try require(copied == .init(result: .filesMissing, notice: notFound), "Library copy of a deleted file: \(String(describing: copied))")
    try requireUntouched(count, "Library copy")
    copied = nil
    Paster.copy(named, plainText: true, store: store, pasteboard: pasteboard) { copied = $0 }
    try await eventually("Copy never finished") { copied != nil }
    try require(copied?.notice?.detail == "Copied only the text." && links().isEmpty, "Library plain copy: \(String(describing: copied))")
  }

  func verifyMixedFiles() async throws {
    let urls = try ["One.txt", "Two.txt", "Three.txt"].map(makeFile)
    let id = try clip(urls, text: "One.txt\nTwo.txt\nThree.txt")
    try FileManager.default.removeItem(at: urls[0]) // the item that carries Orbit's marker
    for mode in [WriteMode.normal, .plainText, .copyOnly] {
      _ = reset()
      let outcome = try await paste(id, mode)
      let detail = mode == .copyOnly ? "Copied the rest." : "Pasted the rest."
      try require(outcome.notice == .init(title: "1 of 3 files not found.", detail: detail) && outcome.didWrite, "Mixed, \(mode): \(outcome)")
      try require(links() == ["Two.txt", "Three.txt"], "Mixed, \(mode): wrote \(links())")
      let first = pasteboard.pasteboardItems?.first
      try require(first?.string(forType: .init(PasteboardTypes.orbitItemID)) == id.rawValue
                    && first?.string(forType: .init(PasteboardTypes.source)) == "com.example.files", "Mixed, \(mode): the own-write marker is gone")
    }
    _ = reset()
    let untrusted = try await paste(id, .normal, trusted: false)
    try require(untrusted.result == .copiedOnlyWithHint(PasteDecision.missingAccessibilityHint) && posts == 0
                  && untrusted.notice?.detail == "Copied the rest.", "Mixed without Accessibility: \(untrusted)")
    try FileManager.default.removeItem(at: urls[1])
    try FileManager.default.removeItem(at: urls[2])
    let count = reset()
    let gone = try await paste(id, .normal)
    try require(gone == .init(result: .filesMissing, notice: .init(title: "3 files not found.", detail: "They were moved or deleted.")), "All gone: \(gone)")
    try requireUntouched(count, "All gone")
  }

  /// Finder copies links that follow a file when it moves on the same disk.
  func verifyMovedFile() async throws {
    let file = try makeFile("Before.txt")
    guard let reference = (file as NSURL).perform(#selector(NSURL.fileReferenceURL))?.takeUnretainedValue() as? NSURL else {
      throw MissingFileAppProbe.Failure(description: "No file-reference link")
    }
    ingested += 1
    let outcome = try store.ingest(
      RecordingSnapshot(changeCount: ingested, [(PasteboardTypes.fileURL, .bytes(reference.dataRepresentation))]), context: CaptureContext())
    guard case .stored(let id) = outcome else { throw MissingFileAppProbe.Failure(description: "Reference was not stored") }
    let moved = files.appendingPathComponent("After.txt")
    try FileManager.default.moveItem(at: file, to: moved)
    _ = reset()
    let found = try await paste(id, .normal)
    try require(found == .init(result: .pasted) && posts == 1, "A moved file should still paste: \(found)")
    try FileManager.default.removeItem(at: moved)
    let count = reset()
    let gone = try await paste(id, .normal)
    try require(gone.result == .filesMissing, "A deleted file's reference was written: \(gone)")
    try requireUntouched(count, "Deleted reference")
  }

  /// Some apps copy an image together with a link to a temporary file. The image is the clip.
  func verifyImageWithDeadLink() async throws {
    let file = try makeFile("shot.png")
    let png = Synthetic.image(width: 12, height: 9, format: .png, seed: 2)
    let id = try clip([file], extra: [(PasteboardTypes.png, .bytes(png))])
    try FileManager.default.removeItem(at: file)
    _ = reset()
    let outcome = try await paste(id, .normal)
    try require(outcome == .init(result: .pasted) && links().isEmpty && pasteboard.data(forType: .png) != nil, "Image beside a dead link: \(outcome)")
  }

  func verifyUnreachableDisks() async throws {
    let local = try makeFile("Local.txt")
    let remote = URL(fileURLWithPath: "/Volumes/orbit-probe-\(UUID().uuidString)/Remote.txt")
    let unavailable = PasteNotice(title: "File not available.", detail: "Check that its disk is connected.")
    let count = reset()
    let ejected = try await paste(try clip([remote]), .normal)
    try require(ejected == .init(result: .filesMissing, notice: unavailable), "Disk not connected: \(ejected)")
    try requireUntouched(count, "Disk not connected")

    // A disk that hangs: the local file's answer still counts, and the main thread stays free.
    let release = DispatchSemaphore(value: 0)
    let hanging = FileLinkChecker(status: { link in
      guard String(decoding: link, as: UTF8.self).contains("/Volumes/") else { return FileLinkChecker.status(of: link) }
      release.wait()
      return .present
    }, deadline: 0.3)
    let mixed = try clip([remote, local])
    var outcome: Paster.Outcome?
    let start = ContinuousClock.now
    _ = reset()
    Paster.paste(mixed, mode: .normal, store: store, decision: PasteDecision { true }, pasteboard: pasteboard, files: hanging,
                 frontmostApp: { 1 }, postCommandV: { [weak self] in self?.posts += 1 }) { outcome = $0 }
    try require(ContinuousClock.now - start < .milliseconds(100), "The main thread waited for the disk")
    try await eventually("The deadline never came") { outcome != nil }
    try require(ContinuousClock.now - start < .seconds(1.5), "The deadline was late")
    try require(outcome == .init(result: .pasted, notice: .init(title: "1 of 2 files not available.", detail: "Pasted the rest."))
                  && links() == ["Local.txt"], "Hanging disk: \(String(describing: outcome))")
    let after = pasteboard.changeCount
    release.signal()
    try await Task.sleep(for: .milliseconds(150))
    try require(pasteboard.changeCount == after && posts == 1, "A late answer wrote again")
  }

  /// While a slow disk is checked, anything newer wins.
  func verifyInterruptions() async throws {
    let file = try clip([try makeFile("Slow.txt")])
    ingested += 1
    guard case .stored(let text) = try store.ingest(
      RecordingSnapshot(changeCount: ingested, [(PasteboardTypes.plainText, .text("Newer synthetic text"))]), context: CaptureContext())
    else { throw MissingFileAppProbe.Failure(description: "Text was not stored") }
    let slow = FileLinkChecker(status: { _ in Thread.sleep(forTimeInterval: 0.15); return .present })
    func start(frontmost: @escaping @MainActor () -> pid_t? = { 1 }, _ done: @escaping @MainActor (Paster.Outcome) -> Void) {
      Paster.paste(file, mode: .normal, store: store, decision: PasteDecision { true }, pasteboard: pasteboard, files: slow,
                   frontmostApp: frontmost, postCommandV: { [weak self] in self?.posts += 1 }, completion: done)
    }

    var first: Paster.Outcome?
    _ = reset()
    start { first = $0 }
    _ = try await paste(text, .normal)
    try await eventually("The older paste never finished") { first != nil }
    try require(first == .init(result: .failed) && pasteboard.string(forType: .string) == "Newer synthetic text" && posts == 1, "An older paste won")

    // The newer one writes nothing, so only the order of the requests can stop the older one.
    let deleted = try makeFile("Newer gone.txt")
    let newer = try clip([deleted])
    try FileManager.default.removeItem(at: deleted)
    first = nil
    let untouched = reset()
    start { first = $0 }
    _ = try await paste(newer, .normal)
    try await eventually("The older paste never finished") { first != nil }
    try require(first == .init(result: .failed), "An older paste came back after a newer one")
    try requireUntouched(untouched, "Older paste after a newer one")

    first = nil
    _ = reset()
    start { first = $0 }
    pasteboard.clearContents()
    pasteboard.setString("copied meanwhile", forType: .string)
    try await eventually("The paste never finished") { first != nil }
    try require(first == .init(result: .failed) && pasteboard.string(forType: .string) == "copied meanwhile" && posts == 0, "A new copy was overwritten")

    first = nil
    _ = reset()
    var front: pid_t = 1
    start(frontmost: { front }) { first = $0 }
    front = 2
    try await eventually("The paste never finished") { first != nil }
    try require(first == .init(result: .copiedOnly, notice: .init(title: "Copied.", detail: "Press ⌘V to paste.")) && posts == 0
                  && links() == ["Slow.txt"], "Pasted into another app: \(String(describing: first))")
  }

  func verifyNoDelayWithoutLinks() throws {
    let unused = FileLinkChecker(status: { _ in fatalError("A clip without file links was checked") })
    let clips: [[(String, Provider)]] = [
      [(PasteboardTypes.plainText, .text("Plain synthetic text"))],
      [(PasteboardTypes.plainText, .text("https://example.org/x")), ("public.url", .text("https://example.org/x"))],
      [(PasteboardTypes.png, .bytes(Synthetic.image(width: 10, height: 10, format: .png, seed: 9)))],
    ]
    for entries in clips {
      ingested += 1
      guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: ingested, entries), context: CaptureContext())
      else { throw MissingFileAppProbe.Failure(description: "Fixture was not stored") }
      _ = reset()
      var outcome: Paster.Outcome?
      Paster.paste(id, mode: .normal, store: store, decision: PasteDecision { true }, pasteboard: pasteboard, files: unused,
                   frontmostApp: { 1 }, postCommandV: { [weak self] in self?.posts += 1 }) { outcome = $0 }
      try require(outcome == .init(result: .pasted) && posts == 1, "A clip without file links didn't paste at once")
    }
  }

  /// The real panels: Return closes them, pastes nothing, and shows the hint.
  func verifyPanels() async throws {
    let file = try makeFile("Panel.txt")
    let id = try clip([file], text: "Panel.txt")
    try FileManager.default.removeItem(at: file)
    guard let screen = NSScreen.main else { throw MissingFileAppProbe.Failure(description: "No screen") }
    let geometry = NotchGeometry(screen: screen)
    var asked: [ItemID] = []
    let app = OrbitApp { [store, pasteboard] id, mode, _, completion in
      asked.append(id)
      Paster.paste(id, mode: mode, store: store, decision: PasteDecision { true }, pasteboard: pasteboard,
                   frontmostApp: { 1 }, postCommandV: { [weak self] in self?.posts += 1 }, completion: completion)
    }
    app.configureHistoryPanels(store: store, geometry: geometry)
    app.open(.keyboard, in: geometry)
    guard let right = NSApp.windows.compactMap({ $0 as? OrbitPanel }).first(where: { $0.frame == geometry.rightPanelRect && $0.isVisible }),
          let table = find(HistoryTableView.self, in: right.contentView) else { throw MissingFileAppProbe.Failure(description: "No text panel") }
    try await eventually("The text list stayed empty") { table.numberOfRows > 0 }
    let count = reset()
    guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: right.windowNumber,
                                     context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: UInt16(kVK_Return))
    else { throw MissingFileAppProbe.Failure(description: "No key event") }
    right.sendEvent(key)
    func hint() -> NSWindow? { NSApp.windows.first { $0.isVisible && $0.accessibilityLabel() == "File not found. It was moved or deleted." } }
    try await eventually("Return on a deleted file showed no hint") { hint() != nil }
    try require(asked == [id], "Return used another clip")
    try requireUntouched(count, "Return on a deleted file")
    try require(!right.isVisible && hint()?.canBecomeKey == false, "The panels stayed open, or the hint takes the keyboard")
    try require(!fields(in: hint()?.contentView).contains(AccessibilityPasteHint.explanation), "The hint offers Accessibility Settings")
    app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
  }

  /// The Library says what happened instead of "Copied".
  func verifyLibrary() async throws {
    let gone = try makeFile("Library gone.txt")
    let goneID = try clip([gone], text: "Library gone.txt")
    let keptID = try clip([try makeFile("Library kept.txt")], text: "Library kept.txt")
    try FileManager.default.removeItem(at: gone)
    let suite = "missing-file-" + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { throw MissingFileAppProbe.Failure(description: "No test defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let library = LibraryWindow()
    library.show(store: store, settings: AppSettings(defaults: defaults), onCopy: { [store, pasteboard] id, plain, completion in
      Paster.copy(id, plainText: plain, store: store, pasteboard: pasteboard, completion: completion)
    }, onStoreMutated: {})
    defer { library.close() }
    guard let model = library.activeModel, let root = library.activeWindow?.contentView else { throw MissingFileAppProbe.Failure(description: "No Library") }
    try await eventually("The Library stayed empty") { model.items.contains { $0.id == goneID } && model.items.contains { $0.id == keptID } }
    func press(_ id: ItemID) throws -> StudyButton {
      guard let item = model.items.first(where: { $0.id == id }) else { throw MissingFileAppProbe.Failure(description: "No clip") }
      model.selectItem(item)
      guard let button = buttons(in: root).first(where: { $0.look == .copy }) else { throw MissingFileAppProbe.Failure(description: "No Copy button") }
      // Deliver the actual wired action without NSButtonCell's nested tracking loop.
      guard button.isEnabled, let action = button.action,
            button.sendAction(action, to: button.target) else {
        throw MissingFileAppProbe.Failure(description: "Copy button did not send its action")
      }
      return button
    }
    let count = reset()
    let copy = try press(goneID)
    try await eventually("The Library said nothing") { model.statusBanner != nil }
    try require(model.statusBanner == .init(message: "File not found. It was moved or deleted.", revealURL: nil, isError: true)
                  && copy.title == "Copy", "The missing-file banner or Copy button was incorrect")
    try requireUntouched(count, "Library Copy button")
    // A copy that worked confirms with the button's own "Copied" flash and raises no toast on top
    // of it (a toast is for notices and failures); wait for that flash, then check the clipboard.
    let originalChange = model.onChange
    var sawSuccessBanner = false
    model.onChange = { [weak model] change in
      if case .banner = change, model?.statusBanner?.isError == false { sawSuccessBanner = true }
      originalChange?(change)
    }
    defer { model.onChange = originalChange }
    _ = try press(keptID)
    try await eventually("A present file was not copied") { copy.title == "Copied" }
    try require(links() == ["Library kept.txt"], "A present file was not copied from the Library")
    try require(!sawSuccessBanner && model.statusBanner?.isError != false
                  && model.statusBanner?.message != "Copied to clipboard", "A successful Copy raised a toast on top of the flash")
  }

  private func buttons(in view: NSView) -> [StudyButton] {
    ((view as? StudyButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons)
  }

  private func fields(in view: NSView?) -> [String] {
    guard let view else { return [] }
    return ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(fields)
  }

  private func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
    if let match = view as? T { return match }
    return view?.subviews.lazy.compactMap { self.find(type, in: $0) }.first
  }
}
