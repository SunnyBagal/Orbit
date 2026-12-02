import AppKit
import Carbon.HIToolbox
import ClipCore
import ClipCoreTestSupport

@main
@MainActor
enum SearchAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await verifySession()
      print("Search decisions: stale results, unpinned priority, Escape, and safe Return passed.")
      try verifyKeyRouting()
      try await verifyStoreAndViews()
      print("Search app: keyboard routes, folded text, image metadata, paging, both views, and preview sizing passed.")
    } catch {
      print("Search probe failed: \(error)")
      exit(1)
    }
  }

  static func verifySession() async throws {
    let pin = SearchMatch(id: ItemID("pin"), title: "Pinned", copiedAt: Date(timeIntervalSince1970: 3))
    let match = SearchMatch(id: ItemID("image"), title: "Image", copiedAt: Date(timeIntervalSince1970: 2))
    let old = SearchMatch(id: ItemID("old"), title: "Old", copiedAt: Date(timeIntervalSince1970: 1))
    let began = DispatchSemaphore(value: 0)
    let finishOld = DispatchSemaphore(value: 0)
    let session = SearchInteraction { query, panel, _ in
      guard !Thread.isMainThread else { throw Failure(description: "Query ran on the main thread") }
      if query == "old", panel == .text {
        began.signal()
        _ = finishOld.wait(timeout: .now() + 2)
        return SearchResultPage(unpinned: [old])
      }
      if query == "match" {
        return panel == .images ? SearchResultPage(unpinned: [match]) : SearchResultPage(pins: [pin])
      }
      if query == "pin", panel == .text { return SearchResultPage(pins: [pin]) }
      return SearchResultPage()
    }

    var updates: [String] = []
    session.onUpdate = { _ in
      if !session.isLoading { updates.append(session.query) }
    }
    defer { session.onUpdate = nil }
    session.setQuery("old")
    try await eventually("The first query failed to start") { began.wait(timeout: .now()) == .success }
    session.setQuery("match")
    defer { finishOld.signal() }
    try require(session.returnAction(selected: old.id) == .ignore, "Return accepted stale history while a query waited")
    finishOld.signal()
    try await eventually("Search did not publish the latest query") { !session.isLoading }
    try require(updates == ["match"], "A superseded result reached the UI")
    try require(session.preferredPanel == .images, "The newer pin took priority over an unpinned match")
    try require(session.returnAction(selected: match.id) == .paste(match.id), "A visible result could not be pasted")
    try require(session.returnAction(selected: old.id) == .ignore, "A stale item ID was accepted after search")

    session.setQuery("pin")
    try await eventually("The pin-only query did not finish") { !session.isLoading }
    try require(session.preferredPanel == .text && session.page(in: .text).preferred?.id == pin.id,
                "The only matching pin was not selected")
    session.setQuery("missing")
    try await eventually("The no-match query did not finish") { !session.isLoading }
    try require(session.returnAction(selected: nil) == .ignore, "Return with no results could act on the clipboard")
    try require(session.clearQuery() && !session.clearQuery(), "Escape did not clear before allowing close")
    try require(session.returnAction(selected: old.id) == .history, "Clearing search did not restore history Return")
  }

  static func verifyKeyRouting() throws {
    let space = try keyEvent(kVK_Space, character: " ")
    guard case .preview = SearchPillPanel.action(for: space, query: "") else {
      throw Failure(description: "Space with an empty query did not offer a preview")
    }
    try require(SearchPillPanel.action(for: space, query: "word") == nil, "Space interrupted a multi-word query")
    let commandY = try keyEvent(kVK_ANSI_Y, character: "y", flags: .command)
    guard case .preview = SearchPillPanel.action(for: commandY, query: "word") else {
      throw Failure(description: "Command-Y with a query did not offer a preview")
    }
    let enter = try keyEvent(kVK_Return, character: "\r", flags: .shift)
    guard case .paste(let flags) = SearchPillPanel.action(for: enter, query: "word"), flags == .shift else {
      throw Failure(description: "Shift-Return lost the paste mode")
    }
    try require(SearchPillPanel.action(for: enter, query: "word", composing: true) == nil,
                "Return interrupted the input method's marked text")
  }

  static func verifyStoreAndViews() async throws {
    let folder = try makeTemporaryStoreDirectory("search-app-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    for index in 1...68 {
      let snapshot = RecordingSnapshot(changeCount: index, [(PasteboardTypes.plainText, .text("Crème result \(index)"))])
      _ = try store.ingest(snapshot, context: CaptureContext(now: Date(timeIntervalSince1970: Double(index))))
    }
    let image = Synthetic.image(width: 300, height: 600, format: .png, seed: 9)
    let snapshot = RecordingSnapshot(changeCount: 69, [(PasteboardTypes.png, .bytes(image))])
    guard case .stored(let imageID) = try store.ingest(snapshot, context: CaptureContext()) else {
      throw Failure(description: "A synthetic image could not be captured")
    }
    try await store.drainBackgroundWork()

    let session = SearchInteraction(store: store)
    session.setQuery("creme")
    try await eventually("The folded query did not finish") { !session.isLoading }
    let first = session.page(in: .text)
    try require(first.unpinned.count == 64 && session.page(in: .images).unpinned.isEmpty,
                "The folded search did not return a bounded page")
    session.turnPage(.text, forward: true)
    try await eventually("The next page did not finish") { !session.isLoading }
    let remaining = session.page(in: .text)
    try require(remaining.unpinned.count == 4 && Set(remaining.unpinned.map(\.id)).isDisjoint(with: first.unpinned.map(\.id)),
                "Paging skipped or duplicated matches")
    session.turnPage(.text, forward: false)
    try await eventually("Going back did not finish") { !session.isLoading }
    try require(session.page(in: .text).unpinned == first.unpinned, "The previous page changed")

    let text = TextListController(store: store)
    text.scrollView.frame = NSRect(x: 0, y: 0, width: 440, height: 360)
    let textPin = SearchMatch(id: ItemID("synthetic-pin"), title: "Pinned", copiedAt: Date())
    text.showSearch(SearchResultPage(pins: [textPin], unpinned: remaining.unpinned))
    try require(text.table.numberOfRows == 7 && text.table.selectedRow == 3 &&
                text.selectedItemID == remaining.unpinned.first?.id, "The text panel selected a heading or pin first")
    text.moveSelection(by: -1)
    try require(text.selectedItemID == textPin.id, "Text navigation could not cross the section heading")
    text.showSearch(SearchResultPage())
    try require(text.selectedItemID == nil && text.table.numberOfRows == 0, "The text panel kept a stale result")

    session.setQuery("png")
    try await eventually("The image metadata query did not finish") { !session.isLoading }
    let images = session.page(in: .images)
    try require(images.preferred?.id == imageID && session.page(in: .text).unpinned.isEmpty,
                "Search did not project a match into the image panel")
    let grid = ImageGridController(store: store)
    let bounds = NSRect(x: 0, y: 0, width: 440, height: 360)
    let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
    grid.scrollView.frame = bounds
    window.contentView?.addSubview(grid.scrollView)
    grid.showSearch(SearchResultPage(pins: [textPin], unpinned: images.unpinned))
    grid.setSelectionActive(true)
    let header = grid.collectionView.collectionViewLayout?.layoutAttributesForItem(at: IndexPath(item: 2, section: 0))
    let tile = grid.collectionView.collectionViewLayout?.layoutAttributesForItem(at: IndexPath(item: 3, section: 0))
    try require(grid.selectedItemID == imageID && header != nil && tile != nil &&
                header!.frame.width > tile!.frame.width && header!.frame.maxY < tile!.frame.minY,
                "The image matches did not start below a full-width section heading")

    let preview = await Task.detached {
      PreviewPopover.load(store: store, id: imageID, pixels: NSSize(width: 120, height: 90))
    }.value
    guard case .image(let decoded) = preview, decoded.width == 45, decoded.height == 90 else {
      throw Failure(description: "A portrait preview exceeded its display bounds")
    }
  }

  static func keyEvent(_ key: Int, character: String, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
    guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
      windowNumber: 0, context: nil, characters: character, charactersIgnoringModifiers: character,
      isARepeat: false, keyCode: UInt16(key)) else {
      throw Failure(description: "Could not create an in-process key event")
    }
    return event
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func eventually(_ message: String, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition() {
      try require(ContinuousClock.now < deadline, message)
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}
