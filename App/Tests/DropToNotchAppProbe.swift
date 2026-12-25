import AppKit
import ClipCore
import ClipCoreTestSupport

/// Standalone AppKit probe verifying v1.1 Drop-to-Notch (D001–D004):
/// - D001: subtle notch highlight (notched + non-notch + near-notch fallback), zero pre-drop reads,
///   history panels stay closed.
/// - D002: 280×180 pt drop card geometry, kind-specific copy, solid red/blue hover borders + 1.12×
///   scaled icon, no "browse" button/link.
/// - D003: off-main drop ingestion via ClipCore to the right panel, checkmark + auto-dismiss,
///   `NSPasteboard.general.changeCount` unchanged.
/// - D004: > 50 MB shows "Too large: max 50 MB" and saves nothing; unsupported shows
///   "Unsupported item type" and saves nothing.
/// - Teardown: weak references to highlight/card panels and views deallocate after collapse.
@main
@MainActor
enum DropToNotchAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  final class WeakBox<T: AnyObject> {
    weak var value: T?
    init(_ value: T) { self.value = value }
  }

  /// Lazy pasteboard data provider that counts payload reads to prove D001 privacy.
  final class CountingDataProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let payloads: [NSPasteboard.PasteboardType: Data]
    private var _readCount = 0

    var readCount: Int {
      lock.withLock { _readCount }
    }

    init(payloads: [NSPasteboard.PasteboardType: Data]) {
      self.payloads = payloads
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
      lock.withLock { _readCount += 1 }
      if let data = payloads[type] {
        item.setData(data, forType: type)
      }
    }
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)

    let args = Array(CommandLine.arguments.dropFirst())
    if args.count == 2, args[0] == "--render-screenshots" {
      do {
        try renderScreenshots(to: URL(fileURLWithPath: args[1], isDirectory: true))
        print("Drop-to-notch screenshots rendered to \(args[1]).")
      } catch {
        print("Drop-to-notch screenshot rendering failed: \(error)")
        exit(1)
      }
      return
    }

    do {
      try verifyD001HighlightAndPrivacy()
      print("D001: notch highlight (notched/non-notch/fallback), zero pre-drop reads, teardown passed.")
      try verifyD002CardGeometryAndHoverStates()
      print("D002: 280x180 card geometry, kind copy, solid red/blue borders, icon scale, no browse link passed.")
      try await verifyD003DropSaveAndClipboardUntouched()
      print("D003: off-main image/text drop save, checkmark auto-dismiss, general pasteboard untouched passed.")
      try await verifyD004RejectionsSaveNothing()
      print("D004: >50 MB and unsupported rejections show clear reason and save nothing passed.")
      try await verifyLeakFreeTeardown()
      print("Teardown: weak panel and view references released cleanly after collapse.")
    } catch {
      print("DropToNotchAppProbe failed: \(error)")
      exit(1)
    }
  }

  private static let notchedGeometry = NotchGeometry(
    screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
    menuBarHeight: 37,
    notchWidth: 200
  )

  private static let nonNotchGeometry = NotchGeometry(
    screenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
    menuBarHeight: 25,
    notchWidth: 200
  )

  // MARK: - D001

  private static func verifyD001HighlightAndPrivacy() throws {
    let folder = try makeTemporaryStoreDirectory("drop-probe-d001")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)

    let pb = NSPasteboard.withUniqueName()
    defer { pb.releaseGlobally() }
    let provider = CountingDataProvider(payloads: [
      NSPasteboard.PasteboardType(PasteboardTypes.png): Synthetic.image(width: 16, height: 16, format: .png, seed: 7),
    ])
    let pbItem = NSPasteboardItem()
    pbItem.setDataProvider(provider, forTypes: [NSPasteboard.PasteboardType(PasteboardTypes.png)])
    pb.clearContents()
    pb.writeObjects([pbItem])

    var fakeChangeCount = 10
    var activeTarget = DropToNotchController.ScreenTarget(geometry: notchedGeometry, hasPhysicalNotch: true)
    var dragActiveTransitions: [Bool] = []

    let controller = DropToNotchController(
      store: store,
      dragChangeCount: { fakeChangeCount },
      dragAdvertisedTypes: { DropCardView.advertisedTypes(from: pb) },
      screenForPoint: { _ in activeTarget },
      isMouseButtonDown: { true },
      watchdogInterval: 0
    )
    controller.onDragActiveChange = { dragActiveTransitions.append($0) }

    try require(controller.highlightPanel == nil && controller.cardPanel == nil && !controller.isDragActive,
                "Idle controller must allocate zero panels and remain inactive")

    // Move away from notch without a drag pasteboard change -> still idle.
    let farPoint = NSPoint(x: 200, y: 200)
    controller.handleDragMoved(at: farPoint)
    try require(controller.state == .idle && controller.highlightPanel == nil,
                "Non-drag motion away from notch must not show highlight")

    // Real drag begins (changeCount advances): subtle highlight appears immediately, card stays closed.
    fakeChangeCount = 11
    controller.handleDragMoved(at: farPoint)
    try require(controller.isDragActive, "Controller should report active drag")
    try require(controller.state == .nearing, "Expected .nearing state, got \(controller.state)")
    try require(controller.cardPanel == nil, "Drop card must stay closed while dragging far from notch")
    guard let highlight = controller.highlightPanel else {
      throw Failure(description: "NotchHighlightPanel was not created during drag")
    }
    try require(highlight.isVisible, "NotchHighlightPanel should be visible")
    try require(orbitWindowRequest(highlight).ignoresMouse, "Orbit must request a mouse-transparent notch highlight")
    try require(highlight.ignoresMouseEvents, "NotchHighlightPanel must ignore mouse events")
    try require(!highlight.canBecomeKey && !highlight.canBecomeMain, "NotchHighlightPanel must be non-activating")
    try require(orbitRequestedLevel(highlight) == .statusBar, "NotchHighlightPanel must request statusBar level")
    try require(highlight.level.rawValue < NSWindow.Level.normal.rawValue, "NotchHighlightPanel must stay below normal windows")
    try require(highlight.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary]),
                "NotchHighlightPanel must span Spaces and full-screen apps")
    try require(highlight.hasPhysicalNotch, "Expected physical-notch highlight on notched screen")
    try require(provider.readCount == 0, "D001 privacy violation: pasteboard data read during drag highlight")

    // Drag moves onto a non-notch display -> switches cleanly to non-notch top-centre bar.
    activeTarget = DropToNotchController.ScreenTarget(geometry: nonNotchGeometry, hasPhysicalNotch: false)
    controller.handleDragMoved(at: NSPoint(x: 300, y: 300))
    try require(controller.highlightPanel?.hasPhysicalNotch == false,
                "Expected non-notch highlight on external display")
    try require(abs((controller.highlightPanel?.frame.midX ?? 0) - nonNotchGeometry.notchRect.midX) <= 1,
                "Non-notch highlight must center on the 200 pt top-centre anchor")

    // Drag ends -> highlight torn down immediately.
    controller.handleDragEnded()
    try require(controller.state == .idle && !controller.isDragActive, "Drag end should reset state to idle")
    try require(controller.highlightPanel == nil && controller.cardPanel == nil,
                "Drag end must tear down all overlay panels immediately")
    try require(dragActiveTransitions == [true, false],
                "Expected drag active transitions [true, false], got \(dragActiveTransitions)")

    // Near-notch fallback (changeCount unchanged) highlights near notch and cancels on exit.
    activeTarget = DropToNotchController.ScreenTarget(geometry: notchedGeometry, hasPhysicalNotch: true)
    let nearNotch = NSPoint(x: notchedGeometry.notchRect.midX, y: notchedGeometry.notchRect.minY - 24)
    controller.handleDragMoved(at: nearNotch)
    try require(controller.state == .nearing && controller.highlightPanel != nil,
                "Near-notch fallback should highlight even when drag changeCount is unchanged")
    controller.handleDragMoved(at: farPoint)
    try require(controller.state == .idle && controller.highlightPanel == nil,
                "Fallback highlight should clear when pointer leaves near-notch band")
    try require(provider.readCount == 0, "D001 privacy violation: data read before any drop")
  }

  // MARK: - D002

  private static func verifyD002CardGeometryAndHoverStates() throws {
    let folder = try makeTemporaryStoreDirectory("drop-probe-d002")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)

    let target = DropToNotchController.ScreenTarget(geometry: notchedGeometry, hasPhysicalNotch: true)
    var fakeChangeCount = 20
    var advertised: [String] = [PasteboardTypes.png]

    let controller = DropToNotchController(
      store: store,
      dragChangeCount: { fakeChangeCount },
      dragAdvertisedTypes: { advertised },
      screenForPoint: { _ in target },
      isMouseButtonDown: { true },
      watchdogInterval: 0
    )

    fakeChangeCount = 21
    controller.handleDragMoved(at: NSPoint(x: 200, y: 200))
    let reachPoint = NSPoint(x: notchedGeometry.notchRect.midX, y: notchedGeometry.notchRect.minY - 20)
    controller.handleDragMoved(at: reachPoint)

    guard let cardPanel = controller.cardPanel else {
      throw Failure(description: "DropCardPanel did not appear when drag reached notch")
    }
    let card = cardPanel.cardView
    try require(cardPanel.frame.size == NSSize(width: 280, height: 180),
                "Drop card must be 280x180 pt, got \(cardPanel.frame.size)")
    try require(abs(cardPanel.frame.midX - notchedGeometry.notchRect.midX) <= 1,
                "Drop card must be centered under notchRect")
    try require(cardPanel.frame.maxY <= notchedGeometry.notchRect.minY,
                "Drop card must sit beneath the notch")
    try require(!cardPanel.canBecomeKey && !cardPanel.canBecomeMain, "Drop card must not become key or main")
    try require(orbitRequestedLevel(cardPanel) == .statusBar, "Drop card must request statusBar level")
    try require(cardPanel.level.rawValue < NSWindow.Level.normal.rawValue, "Drop card must stay below normal windows")
    try require(cardPanel.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary]),
                "Drop card must span Spaces and full-screen apps")
    try require(!containsBrowseOrButton(in: card),
                "Drop card must NOT contain any browse link or NSButton")

    // Reaching state: dashed border, unscaled icon, kind-adapted title.
    try require(controller.state == .reaching(.image), "Expected .reaching(.image), got \(controller.state)")
    try require(card.borderIsDashed, "Reaching state must use a dashed border")
    try require(abs(card.iconScale - 1.0) < 0.001, "Reaching icon must be unscaled")
    try require(card.titleText == "Drop to save image", "Unexpected reaching title: \(card.titleText)")

    // Graphite drop card: every supported kind hovers in the champagne accent.
    let expectedRed = NSColor(DropCardPalette.hover.border)
    let expectedBlue = expectedRed

    let cases: [(type: String, kind: DropKind, title: String, subtitle: String, color: NSColor)] = [
      (PasteboardTypes.png, .image, "Drop to save image", "PNG, JPEG, HEIC, GIF up to 50 MB", expectedRed),
      (PasteboardTypes.plainText, .text, "Drop to save text", "Plain or formatted text · up to 50 MB", expectedBlue),
      (PasteboardTypes.fileURL, .file, "Drop to save file", "Saved as file reference · Text panel", expectedBlue),
      ("public.url", .url, "Drop to save link", "Web link · saved to Text panel", expectedBlue),
    ]

    for testCase in cases {
      let pb = NSPasteboard.withUniqueName()
      defer { pb.releaseGlobally() }
      let pbType = NSPasteboard.PasteboardType(testCase.type)
      let provider = CountingDataProvider(payloads: [pbType: Data("synthetic".utf8)])
      let item = NSPasteboardItem()
      item.setDataProvider(provider, forTypes: [pbType])
      pb.clearContents()
      pb.writeObjects([item])

      let info = FakeDraggingInfo(pasteboard: pb, window: cardPanel)
      let op = card.draggingEntered(info)
      try require(op == .copy, "Expected .copy drag operation on hover for \(testCase.kind)")
      try require(controller.state == .hovering(testCase.kind),
                  "Expected .hovering(\(testCase.kind)), got \(controller.state)")
      try require(!card.borderIsDashed, "Hover state must switch to a solid border")
      try require(colorsMatch(card.borderColor, testCase.color),
                  "Hover border color did not match the champagne accent for \(testCase.kind)")
      try require(abs(card.iconScale - DropCardView.hoverIconScale) < 0.001,
                  "Hover state must scale icon to \(DropCardView.hoverIconScale)x")
      try require(card.titleText == testCase.title,
                  "Expected title '\(testCase.title)', got '\(card.titleText)'")
      try require(card.subtitleText == testCase.subtitle,
                  "Expected subtitle '\(testCase.subtitle)', got '\(card.subtitleText)'")
      try require(provider.readCount == 0,
                  "D001/D002 privacy violation: hover read pasteboard data for \(testCase.kind)")

      card.draggingExited(info)
      try require(controller.state == .reaching(testCase.kind),
                  "draggingExited should return to .reaching(\(testCase.kind))")
      try require(card.borderIsDashed && abs(card.iconScale - 1.0) < 0.001,
                  "draggingExited should restore dashed border and unscaled icon")
      try require(provider.readCount == 0, "draggingExited must not read pasteboard data")
    }

    advertised = [PasteboardTypes.plainText]
    controller.cancel()
  }

  // MARK: - D003

  private static func verifyD003DropSaveAndClipboardUntouched() async throws {
    let folder = try makeTemporaryStoreDirectory("drop-probe-d003")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)

    let generalBefore = NSPasteboard.general.changeCount
    let target = DropToNotchController.ScreenTarget(geometry: notchedGeometry, hasPhysicalNotch: true)
    var fakeChangeCount = 30
    var savedEvents: [(ItemID, DropKind)] = []

    let controller = DropToNotchController(
      store: store,
      dragChangeCount: { fakeChangeCount },
      dragAdvertisedTypes: { [PasteboardTypes.png] },
      screenForPoint: { _ in target },
      isMouseButtonDown: { true },
      savedDismissDuration: 0.12,
      rejectedDismissDuration: 0.2,
      watchdogInterval: 0
    )
    controller.onSaved = { id, kind in savedEvents.append((id, kind)) }

    // 1. Real PNG image drop via NSDraggingDestination.performDragOperation.
    let imagePB = NSPasteboard.withUniqueName()
    defer { imagePB.releaseGlobally() }
    let pngType = NSPasteboard.PasteboardType(PasteboardTypes.png)
    let pngBytes = Synthetic.image(width: 32, height: 32, format: .png, seed: 91)
    let imageProvider = CountingDataProvider(payloads: [pngType: pngBytes])
    let imageItem = NSPasteboardItem()
    imageItem.setDataProvider(imageProvider, forTypes: [pngType])
    imagePB.clearContents()
    imagePB.writeObjects([imageItem])

    fakeChangeCount = 31
    controller.handleDragMoved(at: NSPoint(x: notchedGeometry.notchRect.midX, y: notchedGeometry.notchRect.minY - 12))
    guard let imageCard = controller.cardPanel?.cardView else {
      throw Failure(description: "Missing drop card for image drop")
    }
    let imageInfo = FakeDraggingInfo(pasteboard: imagePB, window: controller.cardPanel)
    _ = imageCard.draggingEntered(imageInfo)
    try require(imageProvider.readCount == 0, "Image payload must not be read before drop")
    try require(imageCard.performDragOperation(imageInfo), "performDragOperation should accept image drop")

    try await eventually("Image drop did not complete and show Saved state") {
      if case .dropped(.image, _) = controller.state { return true }
      return false
    }
    try require(imageProvider.readCount == 1, "Expected lazy image provider to be read once on drop, got \(imageProvider.readCount)")
    try require(controller.highlightPanel == nil, "Notch highlight should tear down once drop completes")
    try require(imageCard.titleText == "Saved to Soltro" && imageCard.subtitleText == "Clipboard unchanged",
                "Unexpected saved card text: '\(imageCard.titleText)' / '\(imageCard.subtitleText)'")
    try require(savedEvents.count == 1 && savedEvents[0].1 == .image, "onSaved callback missing image event")
    try require(try store.summary(savedEvents[0].0).panel == .images, "Image drop did not route to Images panel")

    try await eventually("Saved drop card did not auto-dismiss") {
      controller.state == .idle && controller.cardPanel == nil && !controller.isDragActive
    }

    // 2. Real plain-text drop via NSDraggingDestination.performDragOperation.
    let textPB = NSPasteboard.withUniqueName()
    defer { textPB.releaseGlobally() }
    let textType = NSPasteboard.PasteboardType(PasteboardTypes.plainText)
    let textProvider = CountingDataProvider(payloads: [textType: Data("synthetic notch text drop".utf8)])
    let textItem = NSPasteboardItem()
    textItem.setDataProvider(textProvider, forTypes: [textType])
    textPB.clearContents()
    textPB.writeObjects([textItem])

    fakeChangeCount = 32
    controller.handleDragMoved(at: NSPoint(x: notchedGeometry.notchRect.midX, y: notchedGeometry.notchRect.minY - 12))
    guard let textCard = controller.cardPanel?.cardView else {
      throw Failure(description: "Missing drop card for text drop")
    }
    let textInfo = FakeDraggingInfo(pasteboard: textPB, window: controller.cardPanel)
    _ = textCard.draggingEntered(textInfo)
    try require(textProvider.readCount == 0, "Text payload must not be read before drop")
    try require(textCard.performDragOperation(textInfo), "performDragOperation should accept text drop")

    try await eventually("Text drop did not complete and save") {
      if case .dropped(.text, _) = controller.state { return true }
      return false
    }
    try require(savedEvents.count == 2 && savedEvents[1].1 == .text, "onSaved callback missing text event")
    try require(try store.summary(savedEvents[1].0).panel == .text, "Text drop did not route to Text panel")

    try await eventually("Text drop card did not auto-dismiss") {
      controller.state == .idle && controller.cardPanel == nil
    }
    try await store.drainBackgroundWork()

    try require(NSPasteboard.general.changeCount == generalBefore,
                "D003 violation: NSPasteboard.general.changeCount changed during drop")
  }

  // MARK: - D004

  private static func verifyD004RejectionsSaveNothing() async throws {
    let folder = try makeTemporaryStoreDirectory("drop-probe-d004")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)

    let target = DropToNotchController.ScreenTarget(geometry: notchedGeometry, hasPhysicalNotch: true)
    var fakeChangeCount = 40
    var savedCount = 0

    let controller = DropToNotchController(
      store: store,
      dragChangeCount: { fakeChangeCount },
      dragAdvertisedTypes: { [PasteboardTypes.png] },
      screenForPoint: { _ in target },
      isMouseButtonDown: { true },
      savedDismissDuration: 0.1,
      rejectedDismissDuration: 0.14,
      watchdogInterval: 0
    )
    controller.onSaved = { _, _ in savedCount += 1 }

    // 1. Over-cap (> 50 MB) drop shows "Too large: max 50 MB" and saves nothing.
    fakeChangeCount = 41
    controller.handleDragMoved(at: NSPoint(x: notchedGeometry.notchRect.midX, y: notchedGeometry.notchRect.minY - 12))
    let oversized = RecordingSnapshot(changeCount: 1, [
      (PasteboardTypes.plainText, .text("synthetic fallback text")),
      (PasteboardTypes.png, .bytes(Data(repeating: 0, count: 50_000_001))),
    ])
    try require(controller.handleDrop(snapshot: oversized), "Controller should accept over-cap drop for validation")

    try await eventually("Over-cap drop did not transition to .rejected(.tooLarge)") {
      controller.state == .rejected(.tooLarge)
    }
    try require(controller.cardPanel?.cardView.titleText == "Couldn't save drop",
                "Unexpected rejected title: \(controller.cardPanel?.cardView.titleText ?? "nil")")
    try require(controller.cardPanel?.cardView.subtitleText == "Too large: max 50 MB",
                "Unexpected rejected subtitle: \(controller.cardPanel?.cardView.subtitleText ?? "nil")")
    try require(controller.cardPanel?.cardView.borderIsDashed == false, "Rejected card must use a solid border")
    try require(savedCount == 0, "Over-cap drop must not trigger onSaved")
    try require(try store.page(.images, limit: 10).items.isEmpty &&
                store.page(.text, limit: 10).items.isEmpty &&
                store.diskUsage().blobFileCount == 0,
                "Over-cap drop must save zero rows and zero blobs")

    try await eventually("Over-cap rejected card did not auto-dismiss") {
      controller.state == .idle && controller.cardPanel == nil
    }

    // 2. Unsupported type drop shows "Unsupported item type", reads zero data, and saves nothing.
    let badPB = NSPasteboard.withUniqueName()
    defer { badPB.releaseGlobally() }
    let badType = NSPasteboard.PasteboardType(PasteboardTypes.webArchive)
    let badProvider = CountingDataProvider(payloads: [badType: Data("synthetic archive".utf8)])
    let badItem = NSPasteboardItem()
    badItem.setDataProvider(badProvider, forTypes: [badType])
    badPB.clearContents()
    badPB.writeObjects([badItem])

    fakeChangeCount = 42
    controller.handleDragMoved(at: NSPoint(x: notchedGeometry.notchRect.midX, y: notchedGeometry.notchRect.minY - 12))
    guard let card = controller.cardPanel?.cardView else {
      throw Failure(description: "Missing drop card for unsupported drop")
    }
    let badInfo = FakeDraggingInfo(pasteboard: badPB, window: controller.cardPanel)
    _ = card.draggingEntered(badInfo)
    try require(card.performDragOperation(badInfo), "performDragOperation should handle unsupported drop for feedback")

    try await eventually("Unsupported drop did not transition to .rejected(.unsupported)") {
      controller.state == .rejected(.unsupported)
    }
    try require(card.titleText == "Couldn't save drop" && card.subtitleText == "Unsupported item type",
                "Unexpected unsupported text: '\(card.titleText)' / '\(card.subtitleText)'")
    try require(badProvider.readCount == 0, "Unsupported drop must not read deny-listed payload")
    try require(savedCount == 0, "Unsupported drop must not trigger onSaved")
    try require(try store.page(.images, limit: 10).items.isEmpty &&
                store.page(.text, limit: 10).items.isEmpty,
                "Unsupported drop must save nothing")

    try await eventually("Unsupported rejected card did not auto-dismiss") {
      controller.state == .idle && controller.cardPanel == nil
    }
  }

  // MARK: - Leak-free teardown

  private static func verifyLeakFreeTeardown() async throws {
    let folder = try makeTemporaryStoreDirectory("drop-probe-leaks")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)

    let target = DropToNotchController.ScreenTarget(geometry: notchedGeometry, hasPhysicalNotch: true)
    var fakeChangeCount = 50
    let controller = DropToNotchController(
      store: store,
      dragChangeCount: { fakeChangeCount },
      dragAdvertisedTypes: { [PasteboardTypes.plainText] },
      screenForPoint: { _ in target },
      isMouseButtonDown: { true },
      savedDismissDuration: 0.08,
      rejectedDismissDuration: 0.08,
      watchdogInterval: 0
    )

    var weakHighlight: WeakBox<NotchHighlightPanel>?
    var weakHighlightView: WeakBox<NSView>?
    var weakCardPanel: WeakBox<DropCardPanel>?
    var weakCardView: WeakBox<DropCardView>?

    autoreleasepool {
      fakeChangeCount = 51
      controller.handleDragMoved(at: NSPoint(x: notchedGeometry.notchRect.midX, y: notchedGeometry.notchRect.minY - 12))
      if let hp = controller.highlightPanel {
        weakHighlight = WeakBox(hp)
        if let hv = hp.contentView { weakHighlightView = WeakBox(hv) }
      }
      if let cp = controller.cardPanel {
        weakCardPanel = WeakBox(cp)
        weakCardView = WeakBox(cp.cardView)
      }
      let snap = RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic leak check"))])
      _ = controller.handleDrop(snapshot: snap)
    }

    try require(weakHighlight != nil && weakHighlightView != nil && weakCardPanel != nil && weakCardView != nil,
                "Expected highlight and card panels/views to be tracked")

    try await eventually("Drop panels and views leaked after collapse", timeout: 2.0) {
      controller.state == .idle &&
        weakHighlight?.value == nil &&
        weakHighlightView?.value == nil &&
        weakCardPanel?.value == nil &&
        weakCardView?.value == nil
    }
  }

  // MARK: - Visual screenshot renderer (for inspection only)

  private static func renderScreenshots(to directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    // 1. Card states on a crisp dark stage so shadow, white 20pt card, dot grid, and borders are clearly visible.
    let cardCases: [(String, DropCardState)] = [
      ("03-card-reaching-idle.png", .reaching(.unsupported)),
      ("04-card-hover-image.png", .hovering(.image)),
      ("05-card-hover-text.png", .hovering(.text)),
      ("06-card-hover-file.png", .hovering(.file)),
      ("07-card-hover-url.png", .hovering(.url)),
      ("08-card-dropped-saved.png", .dropped(.image, ItemID("synthetic-render"))),
      ("09-card-rejected-too-large.png", .rejected(.tooLarge)),
      ("10-card-rejected-unsupported.png", .rejected(.unsupported)),
    ]

    for (filename, state) in cardCases {
      let stage = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 240))
      stage.wantsLayer = true
      stage.layer?.backgroundColor = NSColor(srgbRed: 26 / 255, green: 30 / 255, blue: 40 / 255, alpha: 1).cgColor

      let shadowHost = NSView(frame: NSRect(x: 30, y: 30, width: 280, height: 180))
      shadowHost.wantsLayer = true
      shadowHost.layer?.shadowColor = NSColor.black.cgColor
      shadowHost.layer?.shadowOpacity = 0.42
      shadowHost.layer?.shadowRadius = 16
      shadowHost.layer?.shadowOffset = CGSize(width: 0, height: -8)

      let card = DropCardView(frame: NSRect(x: 0, y: 0, width: 280, height: 180))
      card.apply(state: state, animated: false)
      shadowHost.addSubview(card)
      stage.addSubview(shadowHost)
      stage.layoutSubtreeIfNeeded()

      try savePNG(view: stage, to: directory.appendingPathComponent(filename))
    }

    // 2. Notch highlight states (notched U-rim + non-notch 200 pt bar) on a simulated menu bar backdrop.
    try renderHighlightSpecimen(
      hasPhysicalNotch: true,
      geometry: notchedGeometry,
      to: directory.appendingPathComponent("01-notch-highlight-notched.png")
    )
    try renderHighlightSpecimen(
      hasPhysicalNotch: false,
      geometry: nonNotchGeometry,
      to: directory.appendingPathComponent("02-notch-highlight-non-notch.png")
    )
  }

  private static func renderHighlightSpecimen(hasPhysicalNotch: Bool, geometry: NotchGeometry, to url: URL) throws {
    let panel = NotchHighlightPanel(geometry: geometry, hasPhysicalNotch: hasPhysicalNotch)
    defer { panel.tearDown() }
    guard let highlightView = panel.contentView else {
      throw Failure(description: "Missing NotchHighlightPanel contentView")
    }

    let stageSize = NSSize(width: 360, height: 96)
    let stage = NSView(frame: NSRect(origin: .zero, size: stageSize))
    stage.wantsLayer = true
    stage.layer?.backgroundColor = NSColor(srgbRed: 28 / 255, green: 33 / 255, blue: 45 / 255, alpha: 1).cgColor

    let menuBarH = geometry.notchRect.height
    let menuBar = NSView(frame: NSRect(x: 0, y: stageSize.height - menuBarH, width: stageSize.width, height: menuBarH))
    menuBar.wantsLayer = true
    menuBar.layer?.backgroundColor = NSColor(srgbRed: 14 / 255, green: 16 / 255, blue: 22 / 255, alpha: 0.92).cgColor
    stage.addSubview(menuBar)

    highlightView.removeFromSuperview()
    let hx = ((stageSize.width - highlightView.frame.width) / 2).rounded()
    let hy: CGFloat = hasPhysicalNotch
      ? stageSize.height - highlightView.frame.height
      : stageSize.height - menuBarH - highlightView.frame.height
    highlightView.frame.origin = NSPoint(x: hx, y: hy)
    stage.addSubview(highlightView)

    if hasPhysicalNotch {
      let notch = NSView(frame: NSRect(
        x: ((stageSize.width - geometry.notchRect.width) / 2).rounded(),
        y: stageSize.height - menuBarH,
        width: geometry.notchRect.width,
        height: menuBarH
      ))
      notch.wantsLayer = true
      notch.layer?.backgroundColor = NSColor.black.cgColor
      notch.layer?.cornerRadius = 12
      notch.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
      stage.addSubview(notch)
    }

    stage.layoutSubtreeIfNeeded()
    try savePNG(view: stage, to: url)
  }

  private static func savePNG(view: NSView, to url: URL) throws {
    let window = NSWindow(
      contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: view.bounds.size),
      styleMask: .borderless,
      backing: .buffered,
      defer: false
    )
    window.isOpaque = false
    window.backgroundColor = .clear
    window.contentView = view
    window.layoutIfNeeded()
    window.displayIfNeeded()
    CATransaction.flush()

    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
      throw Failure(description: "Could not create display bitmap rep")
    }
    view.cacheDisplay(in: view.bounds, to: rep)
    window.contentView = nil

    guard let png = rep.representation(using: .png, properties: [:]) else {
      throw Failure(description: "Could not encode PNG")
    }
    try png.write(to: url)
  }

  // MARK: - Helpers

  private static func containsBrowseOrButton(in view: NSView) -> Bool {
    if view is NSButton { return true }
    if let field = view as? NSTextField, field.stringValue.localizedCaseInsensitiveContains("browse") {
      return true
    }
    return view.subviews.contains(where: containsBrowseOrButton(in:))
  }

  private static func colorsMatch(_ lhs: NSColor, _ rhs: NSColor) -> Bool {
    guard let a = lhs.usingColorSpace(.sRGB), let b = rhs.usingColorSpace(.sRGB) else { return false }
    return abs(a.redComponent - b.redComponent) < 0.01 &&
      abs(a.greenComponent - b.greenComponent) < 0.01 &&
      abs(a.blueComponent - b.blueComponent) < 0.01 &&
      abs(a.alphaComponent - b.alphaComponent) < 0.01
  }

  private static func eventually(_ message: String, timeout: TimeInterval = 3.0, condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      if Date() >= deadline { throw Failure(description: message) }
      try await Task.sleep(for: .milliseconds(15))
    }
  }

  private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw Failure(description: message) }
  }
}

/// Minimal `NSDraggingInfo` test double carrying an isolated named pasteboard.
private final class FakeDraggingInfo: NSObject, NSDraggingInfo {
  let draggingPasteboard: NSPasteboard
  var draggingDestinationWindow: NSWindow?
  var draggingSourceOperationMask: NSDragOperation = .copy
  var draggingLocation: NSPoint = .zero
  var draggedImageLocation: NSPoint = .zero
  var draggedImage: NSImage?
  var draggingSource: Any?
  var draggingSequenceNumber: Int = 1
  var draggingFormation: NSDraggingFormation = .default
  var animatesToDestination: Bool = false
  var numberOfValidItemsForDrop: Int = 1
  var springLoadingHighlight: NSSpringLoadingHighlight = .none

  @MainActor
  init(pasteboard: NSPasteboard, window: NSWindow? = nil) {
    self.draggingPasteboard = pasteboard
    self.draggingDestinationWindow = window
  }

  func slideDraggedImage(to screenPoint: NSPoint) {}
  func resetSpringLoading() {}
  func enumerateDraggingItems(
    options enumOpts: NSDraggingItemEnumerationOptions = [],
    for view: NSView?,
    classes classArray: [AnyClass],
    searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
    using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
  ) {}
}
