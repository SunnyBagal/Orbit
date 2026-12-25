import AppKit
import ClipCore

/// Small glass cards that keep a shelf nearby. Several can float at once, each where it was left.
/// A card follows its shelf, takes drops, and closes when the shelf goes.
@MainActor
final class FloatingShelf: NSObject, NSDraggingSource {
  private var cards: [UUID: NSPanel] = [:]
  private var store: ClipStore?
  private let thumbs = ClipThumbs()
  var copy: ((ItemID) -> Void)?
  var drop: ((Shelf, LivePasteboardSnapshot) -> Bool)?
  /// Opens the Library on this shelf's own clips. Unset, Open shows the Collections page.
  var open: ((UUID) -> Void)?
  /// A dragged clip couldn't be handed over.
  var tell: ((PasteNotice) -> Void)?
  /// Replaced by checks, which must not start a drag.
  var startDrag: (NSView, NSDraggingItem, NSEvent, any NSDraggingSource) -> Void = {
    $0.beginDraggingSession(with: [$1], event: $2, source: $3)
  }
  static let size = NSSize(width: 246, height: 215)
  var probeCards: [UUID: NSPanel] { cards }

  override init() {
    super.init()
    NotificationCenter.default.addObserver(self, selector: #selector(clipsCompleted), name: OrbitWorkspace.clipsCompleted, object: nil)
  }

  /// A clip got the rest of its copy, so its picture can be another one.
  @objc private func clipsCompleted() {
    guard !cards.isEmpty else { return }
    thumbs.clear()
    refresh()
  }

  func show(_ shelf: Shelf, store: ClipStore, near point: NSPoint) {
    self.store = store
    thumbs.store = store
    let window = cards[shelf.id] ?? NSPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    let isNew = cards[shelf.id] == nil
    cards[shelf.id] = window
    if isNew {
      window.isOpaque = false
      window.backgroundColor = .clear
      window.hasShadow = true
      window.hidesOnDeactivate = false
      window.isReleasedWhenClosed = false
      window.isFloatingPanel = true
      window.level = .floating
      window.isMovableByWindowBackground = true
      window.appearance = NSAppearance(named: .darkAqua)
      window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      window.title = shelf.label
      if LibraryWindow.benchOffscreen { window.alphaValue = 0; window.ignoresMouseEvents = true; window.hasShadow = false } // never seen
      let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
      if let area = screen?.visibleFrame.insetBy(dx: 6, dy: 6) {
        // Each new card steps aside from the last, so none hides another.
        let step = CGFloat((cards.count - 1) % 4) * 26
        window.setFrameOrigin(NSPoint(x: max(area.minX, min(area.maxX - Self.size.width, point.x - Self.size.width / 2 - step)),
                                      y: max(area.minY, min(area.maxY - Self.size.height, point.y - Self.size.height / 2 - step))))
      }
    }
    fill(window, shelf)
    window.orderFrontRegardless()
    if isNew, !OrbitMotion.reduceMotion { window.contentView?.subviews.forEach { $0.enterNotch() } }
  }

  func refresh() {
    for (id, window) in cards {
      if let shelf = OrbitWorkspace.shared.data.shelves.first(where: { $0.id == id }) { fill(window, shelf) } else { close(id) }
    }
  }

  func close(_ id: UUID) {
    cards.removeValue(forKey: id)?.orderOut(nil)
    if cards.isEmpty { thumbs.clear(); store = nil }
  }

  private func fill(_ window: NSPanel, _ shelf: Shelf) {
    guard let store else { return }
    let surface = window.contentView as? FloatingCard ?? FloatingCard(frame: NSRect(origin: .zero, size: Self.size))
    if window.contentView !== surface { window.contentView = surface }
    surface.receive = { [weak self] snapshot in self?.drop?(shelf, snapshot) ?? false }
    surface.take = { ids in OrbitWorkspace.shared.update { record in for id in ids { record.add(id, to: shelf.id) } } }
    surface.show(shelf, thumbs: thumbs, store: store, copy: { [weak self] in self?.copy?($0) }, close: { [weak self] in self?.close(shelf.id) },
                 open: { [weak self] in
                   if let open = self?.open { open(shelf.id) } else { OrbitWorkspace.shared.open?(.shelves) }
                 }, drag: { [weak self, weak surface] in
                   if let surface { self?.drag($0, picture: $1, in: $2, of: surface, $3) }
                 })
  }

  // MARK: Dragging a clip away

  /// The card is what the drag starts from: a refresh meanwhile replaces everything on it.
  private func drag(_ id: ItemID, picture: CGImage?, in frame: NSRect, of card: NSView, _ event: NSEvent) {
    guard let store, let writer = ClipDrag.item(for: id, in: store, tell: { [weak self] in self?.tell?($0) }) else { return }
    let item = NSDraggingItem(pasteboardWriter: writer)
    if let picture {
      let scale = min(frame.width / CGFloat(picture.width), frame.height / CGFloat(picture.height))
      let size = NSSize(width: CGFloat(picture.width) * scale, height: CGFloat(picture.height) * scale)
      item.setDraggingFrame(NSRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2, width: size.width, height: size.height),
                            contents: NSImage(cgImage: picture, size: size))
    } else {
      item.draggingFrame = frame
    }
    startDrag(card, item, event, self)
  }
  func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
  func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { ClipDrag.end(operation) }
}

private final class FloatingCard: NSView {
  var receive: ((LivePasteboardSnapshot) -> Bool)?
  var take: (([String]) -> Void)?
  private let glass = NSVisualEffectView()
  private let wash = CAGradientLayer()
  private let face = StudyBox()
  private let ring = StudyGhostBox(radius: 20)
  private var job: Task<Void, Never>?
  private var shown: [String] = []
  private var over = false { didSet { paint() } }
  private var tint = NSColor.systemBlue
  override var isFlipped: Bool { true }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.cornerRadius = 24
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = true
    layer?.borderColor = NSColor.white.withAlphaComponent(0.2).cgColor
    layer?.borderWidth = 1
    glass.material = .hudWindow
    glass.blendingMode = .behindWindow
    glass.state = .active
    glass.frame = bounds
    glass.autoresizingMask = [.width, .height]
    let veil = NSView(frame: bounds)
    veil.wantsLayer = true
    veil.layer?.addSublayer(wash)
    wash.frame = bounds
    face.frame = bounds
    ring.frame = bounds.insetBy(dx: 4, dy: 4)
    for v in [glass, veil, face, ring] as [NSView] { addSubview(v) }
    registerForDraggedTypes(DropCardView.acceptedDraggedTypes + [ClipDrag.type])
  }
  required init?(coder: NSCoder) { nil }

  private func paint() {
    let solid = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    var colors = over ? [NSColor.study(0x13294E, 0xDB), .study(0x13294E, 0xDB)] : [tint.mixed(0.77, with: .study(0x171721, 0xD9)), .study(0x17141A, 0xC7)]
    if solid { colors = colors.map { $0.withAlphaComponent(1) } }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    wash.colors = colors.map(\.cgColor)
    wash.startPoint = CGPoint(x: 0.1, y: 1)
    wash.endPoint = CGPoint(x: 0.9, y: 0)
    CATransaction.commit()
    ring.stroke = over ? .study(0x85CAFF) : nil
  }

  func show(_ shelf: Shelf, thumbs: ClipThumbs, store: ClipStore, copy: @escaping (ItemID) -> Void, close: @escaping () -> Void,
            open openInLibrary: @escaping () -> Void, drag: @escaping (ItemID, CGImage?, NSRect, NSEvent) -> Void) {
    tint = (shelf.tint ?? .blue).dot
    paint()
    setAccessibilityLabel("Floating shelf " + shelf.name)
    let ids = Array(shelf.asGrid == true ? shelf.ids.suffix(40).reversed() : shelf.ids.suffix(3))
    let open: () -> Void = {
      OrbitWorkspace.shared.update { $0.selected = shelf.id }
      openInLibrary()
    }
    func build(_ items: [ItemSummary]) {
      let scrolled = face.subviews.lazy.compactMap { $0 as? NSScrollView }.first?.contentView.bounds.minX ?? 0
      face.subviews.forEach { $0.removeFromSuperview() }
      func circle(_ glyph: StudyIcon, _ name: String, _ x: CGFloat, _ run: @escaping () -> Void) {
        let b = StudyButton("", glyph: glyph, look: .notchCircle, palette: .night, run: run)
        b.glyphSide = 14
        b.toolTip = name
        b.setAccessibilityLabel(name)
        b.frame = NSRect(x: x, y: 12, width: 24, height: 24)
        face.addSubview(b)
      }
      circle(.close, "Close floating shelf", 12, close)
      circle(.edit, "Customize shelf", 246 - 36) { OrbitWorkspace.shared.editShelf(shelf) }
      let dot = StudyDot(frame: NSRect(x: 43, y: 19.5, width: 9, height: 9))
      dot.fill = tint
      face.addSubview(dot)
      let name = Study.label(shelf.name, 13, 600, .white)
      Study.place(name, x: 57, midY: 24, width: 146)
      face.addSubview(name)
      let prints = items.map { FolderPrint(id: $0.id, title: String($0.title.prefix(120)), category: .classify($0)) }
      if shelf.asGrid == true, !items.isEmpty {
        let strip = NSScrollView(frame: NSRect(x: 12, y: 46, width: 222, height: 114)), row = StudyBox()
        strip.drawsBackground = false
        strip.hasHorizontalScroller = true
        strip.autohidesScrollers = true
        strip.scrollerStyle = .overlay
        for (i, print) in prints.enumerated() {
          let tile = StudyGhostBox(fill: .study(0x25252A), radius: 10)
          tile.clips = true
          let picture = CALayer()
          picture.frame = CGRect(x: 0, y: 0, width: 94, height: 75)
          picture.contentsGravity = .resizeAspectFill
          picture.contents = print.isImage ? thumbs.picture(print.id) { [weak picture] in picture?.contents = $0 } : NotchPaper.image(print, size: CGSize(width: 94, height: 75))
          tile.layer?.addSublayer(picture)
          tile.frame = NSRect(x: 3 + CGFloat(i) * 100, y: 8, width: 94, height: 75)
          let hit = NotchHit("Copy " + (print.isImage ? "image clip" : "text clip"), paint: { rect, hot in
            if hot {
              NSColor.white.setStroke()
              let ring = NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 9, yRadius: 9)
              ring.lineWidth = 2
              ring.stroke()
            }
          }) { copy(print.id) }
          hit.dragsAnyWay = true
          hit.drag = { [weak self, weak hit, weak picture] event in
            guard let self, let hit else { return }
            drag(print.id, picture?.contents.map { $0 as! CGImage }, convert(hit.bounds, from: hit), event)
          }
          hit.toolTip = "Copy"
          hit.setAccessibilityValue(print.title)
          hit.frame = tile.frame
          row.addSubview(tile)
          row.addSubview(hit)
        }
        row.frame = NSRect(x: 0, y: 0, width: max(222, CGFloat(prints.count) * 100 + 4), height: 110)
        strip.documentView = row
        strip.contentView.scroll(to: NSPoint(x: min(scrolled, row.frame.width - strip.frame.width), y: 0))
        face.addSubview(strip)
      } else {
        let pile = NotchPile(prints, thumbs: thumbs), hit = NotchHit("Open shelf " + shelf.name) { open() }
        hit.onHover = { [weak pile] in pile?.setFanned($0) }
        hit.dragsAnyWay = true
        hit.drag = { [weak self, weak pile] event in
          guard let self, let pile, let print = pile.print(at: pile.convert(event.locationInWindow, from: nil)) else { return }
          drag(print.id, print.picture, convert(print.frame, from: pile), event)
        }
        pile.frame = NSRect(x: 12, y: 46, width: 222, height: 114)
        hit.frame = pile.frame
        face.addSubview(pile)
        face.addSubview(hit)
        if prints.isEmpty {
          let note = Study.label("Drop items here", 13, 400, .study(0xEEEDF5))
          note.alignment = .center
          Study.set(note, "Drop items here", 13, 400, .study(0xEEEDF5))
          Study.place(note, x: 12, midY: 103, width: 222)
          face.addSubview(note)
        }
      }
      let n = shelf.ids.count, count = Study.label("\(n.formatted(.number)) \(n == 1 ? "item" : "items")", 12, 400, .study(0xEEEDF5))
      Study.place(count, x: 10, midY: 187, width: 100)
      face.addSubview(count)
      let button = StudyButton("Open", glyph: .pop, look: .notch, palette: .night) { open() }
      button.glyphTrails = true
      button.glyphSide = 13
      button.fontSize = 13
      button.padding = 14
      button.setAccessibilityLabel("Open " + shelf.name + " in the Library")
      button.frame = NSRect(x: 234 - button.naturalWidth, y: 171, width: button.naturalWidth, height: 32)
      face.addSubview(button)
    }
    let first = shown.isEmpty
    if first { build([]) }
    shown = ids
    job?.cancel()
    job = Task {
      let items = await Task.detached(priority: .userInitiated) { ids.compactMap { try? store.summary(ItemID($0)) } }.value
      if !Task.isCancelled { build(items) }
    }
  }

  override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { over = true; return .copy }
  override func draggingExited(_ sender: (any NSDraggingInfo)?) { over = false }
  override func draggingEnded(_ sender: any NSDraggingInfo) { over = false }
  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    over = false
    // A pin or row dragged inside Orbit is already stored: shelve it without importing it again.
    let ids = ClipDrag.clips(in: sender.draggingPasteboard)
    if !ids.isEmpty { ClipDrag.landed(); take?(ids); return true }
    return receive?(LivePasteboardSnapshot(sender.draggingPasteboard)) ?? false
  }
}
