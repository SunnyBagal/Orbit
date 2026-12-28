import AppKit
import ClipCore

/// A drag of clips inside Orbit. Only a one-use token reaches the drag pasteboard; the clips it
/// stands for stay in this process, so nothing about them is readable by another app.
@MainActor
enum ClipDrag {
  nonisolated static let type = NSPasteboard.PasteboardType("com.sunnybagal.orbit.clip-drag")
  private static var current: (token: String, ids: [String])?
  /// The clips come from the queue itself, so dropping them there only moves them.
  private(set) static var fromQueue = false

  static func item(for ids: [String], fromQueue: Bool = false) -> NSPasteboardItem {
    let token = UUID().uuidString, item = NSPasteboardItem()
    item.setString(token, forType: type)
    current = (token, ids)
    self.fromQueue = fromQueue
    return item
  }
  static func clips(in pasteboard: NSPasteboard) -> [String] {
    guard let current, pasteboard.string(forType: type) == current.token else { return [] }
    return out?.isHidden == true ? [] : current.ids
  }
  static func end() { current = nil }
  /// What is dragged now.
  static var ids: [String] { current?.ids ?? [] }
  /// Clips that were deleted for good during the drag can't be dropped any more.
  static func forget(_ clips: Set<String>) {
    current?.ids.removeAll(where: clips.contains)
  }
  /// Clips that became another one during the drag are dropped as that one.
  static func join(_ clips: [String: String]) {
    current.map { current = ($0.token, WorkspaceRecord.joined($0.ids, clips)) }
  }
}

extension OrbitWorkspace {
  /// Puts clips before another, or at the end. One already queued moves instead of repeating.
  /// `moving` clips are only moved: one that was pasted during the drag stays out.
  func placeInQueue(_ ids: [String], before target: String?, moving onlyQueued: Bool = false) {
    let ids = onlyQueued ? ids.filter(data.queue.contains) : ids
    let moving = Set(ids)
    guard !ids.isEmpty, target.map({ !moving.contains($0) }) ?? true else { return }
    editQueue { queue in
      queue.removeAll { moving.contains($0) }
      queue.insert(contentsOf: ids, at: target.flatMap { queue.firstIndex(of: $0) } ?? queue.count)
    }
  }
}

@MainActor
final class PinsQueuePage: NSView, NSTableViewDataSource, NSTableViewDelegate {
  weak var model: LibraryViewModel? { didSet { thumbs.store = model?.storeForIdleRelease } }
  var palette = StudyPalette.light { didSet { recolor() } }
  var onBrowse: (() -> Void)?
  var onLook: ((ItemSummary) -> Void)?
  private let hub = OrbitWorkspace.shared
  private let thumbs = ClipThumbs()

  // Pins
  private let heading = NSTextField(labelWithString: "")
  private let pinCount = NSTextField(labelWithString: "")
  private let pinScroll = NSScrollView.study(nil)
  private let pinDoc = StudyBox()
  private let pinNote = NSTextField(wrappingLabelWithString: "")
  private let footer = StudyBox()
  private let footerLine = StudyGhostBox()
  private lazy var browse = StudyButton("Browse clipboard", glyph: .clips, palette: palette) { [weak self] in self?.onBrowse?() }
  private(set) var pins: [ItemSummary] = []
  private var tiles: [Int: PinTile] = [:]
  private var job: Task<Void, Never>?
  /// `removals` of the model when the pins were read.
  private var readAt: Int?

  // Queue
  private let pane = QueuePane()
  private let queueTitle = NSTextField(labelWithString: "")
  private let queueCount = NSTextField(labelWithString: "")
  private lazy var reverse = StudyButton("", glyph: .reverse, look: .square, palette: palette) { [weak self] in self?.hub.editQueue { $0.reverse() } }
  private lazy var undo = StudyButton("Undo", palette: palette) { [weak self] in self?.hub.undoQueueEdit() }
  private lazy var clear = StudyButton("Clear", palette: palette) { [weak self] in self?.hub.editQueue { $0.removeAll() } }
  /// "Paste with ⌘V", over the list it pastes from.
  private lazy var pasteMode = StudyButton("Paste with ⌘V", glyph: .stack, palette: palette) { [weak self] in self?.hub.pasteMode?.toggle() }
  private let pasteModeNote = NSTextField(labelWithString: "")
  private lazy var collect = StudyButton("Collect", glyph: .plus, palette: palette) { [weak self] in self?.hub.collector.toggle() }
  private let queueScroll = NSScrollView.study(nil)
  private let queueDoc = StudyBox()
  private let next = NextPreview()
  let table = CatalogTable()
  /// The clip on the chosen row. Rows move and go while the queue is used; Return is only ever for this one.
  private var chosen: String?
  private let emptyIcon = NSImageView()
  private let emptyTitle = NSTextField(labelWithString: "")
  private let emptyNote = NSTextField(labelWithString: "")
  private let queueLine = StudyGhostBox()
  private lazy var copyNext = StudyButton("Copy Next", palette: palette) { [weak self] in self?.deliver(self?.hub.copyNext) }
  private lazy var pasteNext = StudyButton("Paste next", glyph: .right, look: .primary, palette: palette) { [weak self] in self?.deliver(self?.hub.pasteNext) }
  /// Not while the page still shows an earlier clip as the next one. A delete can have ended the read of the new one.
  private func deliver(_ next: (() -> Void)?) {
    if let model, model.queueFirst != hub.data.queue.first {
      if !model.isLoadingPage { model.loadFirstPage(keepingLoadedCount: true) }
      return NSSound.beep()
    }
    next?()
  }

  override var isFlipped: Bool { true }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    pinScroll.documentView = pinDoc
    pinScroll.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(self, selector: #selector(showVisibleTiles), name: NSView.boundsDidChangeNotification, object: pinScroll.contentView)
    for v in [heading, pinCount, pinScroll, pinNote, footer, pane] as [NSView] { addSubview(v) }
    footer.addSubview(footerLine)
    footer.addSubview(browse)
    browse.glyphSide = 15
    pinNote.alignment = .center
    reverse.glyphSide = 16
    reverse.toolTip = "Reverse order"
    reverse.setAccessibilityLabel("Reverse order")
    pasteNext.glyphTrails = true
    pasteNext.glyphSide = 13
    for v in [queueTitle, queueCount, reverse, undo, clear, pasteMode, pasteModeNote, collect, queueScroll, emptyIcon, emptyTitle, emptyNote, queueLine, copyNext, pasteNext] as [NSView] {
      pane.addSubview(v)
    }
    emptyIcon.image = StudyIcon.stack.image(31)
    emptyTitle.alignment = .center
    emptyNote.alignment = .center
    queueScroll.documentView = queueDoc
    queueDoc.addSubview(next)
    queueDoc.addSubview(table)
    next.onClick = { [weak self] in if let head = self?.model?.queueHead { self?.onLook?(head) } }
    let column = NSTableColumn(identifier: .init("queue"))
    column.resizingMask = .autoresizingMask
    table.addTableColumn(column)
    table.headerView = nil
    table.backgroundColor = .clear
    table.style = .plain
    table.selectionHighlightStyle = .none
    table.intercellSpacing = .zero
    table.rowHeight = 51
    table.focusRingType = .none
    table.setAccessibilityLabel("Paste queue")
    table.setAccessibilityHelp("Return pastes the chosen clip")
    table.onOpen = { [weak self] in if let id = self?.chosen { self?.hub.pasteQueued?(id) } }
    table.dataSource = self
    table.delegate = self
    table.registerForDraggedTypes([ClipDrag.type])
    table.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
    table.draggingDestinationFeedbackStyle = .gap
    pane.onDrop = { [weak self] ids in self?.drop(ids, before: nil) }
    NotificationCenter.default.addObserver(self, selector: #selector(clipsCompleted), name: OrbitWorkspace.clipsCompleted, object: nil)
    recolor()
  }
  required init?(coder: NSCoder) { nil }

  /// These clips got the rest of their copy: read them again. No pins can mean that they are still being read.
  @objc private func clipsCompleted(_ note: Notification) {
    guard let clips = note.userInfo?["clips"] as? Set<String> else { return }
    guard model?.tool == .queue else {
      if pins.contains(where: { clips.contains($0.id.rawValue) }) { forget() } // built again on the next visit
      return
    }
    guard pins.isEmpty || pins.contains(where: { clips.contains($0.id.rawValue) }) || !clips.isDisjoint(with: hub.data.queue) else { return }
    thumbs.clear()
    next.clear()
    reload()
  }

  private func recolor() {
    pane.palette = palette
    footerLine.fill = palette.sep
    queueLine.fill = palette.sep
    next.palette = palette
    emptyIcon.contentTintColor = palette.dim
    for b in [browse, reverse, undo, clear, pasteMode, collect, copyNext, pasteNext] { b.palette = palette }
    tiles.values.forEach { $0.palette = palette }
    LibraryFrame.heading(heading, "Pins & queue", palette.ink)
    Study.set(pinNote, "Pin a clip from Clipboard to keep it here.", 13, 400, palette.dim)
    Study.set(queueTitle, "Paste queue", 14, 600, palette.ink, kern: -0.3)
    Study.set(emptyTitle, "Queue is empty", 14, 600, palette.dim)
    Study.set(emptyNote, "Drag a pin here to line up your next paste.", 12, 400, palette.muted)
    syncQueue()
  }

  /// Another section. The tiles in view stay built for the next visit; if one still waits for its
  /// picture, they are built again then.
  func stop() {
    guard thumbs.isIdle, job == nil else { return forget() }
    thumbs.clear()
    next.clear()
  }

  /// Clips were deleted, or the Library closes.
  func forget() {
    job?.cancel()
    job = nil
    pins = []
    tiles.values.forEach { $0.removeFromSuperview() }
    tiles = [:]
    thumbs.clear()
    next.clear()
  }

  /// Pins are read in full as titles; tiles and their pictures exist only while visible.
  func reload() {
    guard let model else { return }
    let store = model.storeForIdleRelease
    readAt = model.removals
    job?.cancel()
    job = Task { [weak self] in
      let work = Task.detached(priority: .userInitiated) { () -> [ItemSummary] in
        var found: [ItemSummary] = [], cursor: PageCursor?
        repeat {
          guard !Task.isCancelled, let page = try? store.libraryPage(filter: LibraryFilter(scope: .pinned), after: cursor, limit: 200) else { break }
          found += page.items
          cursor = page.next
        } while cursor != nil
        return found
      }
      let found = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
      guard !Task.isCancelled, let self else { return }
      job = nil
      if found == pins { return }
      pins = found
      let held = tiles.first { $0.value.heldPart != nil }, heldPart = held?.value.heldPart
      tiles.values.forEach { $0.removeFromSuperview() }
      tiles = [:]
      needsLayout = true
      layoutSubtreeIfNeeded()
      model.resolveApps(for: found.compactMap(\.sourceApp))
      // The keyboard stays on its pin, or on the one that took the place of a pin that is gone.
      if let held, let part = heldPart {
        let at = pins.firstIndex { $0.id == held.value.item.id } ?? min(held.key, pins.count - 1)
        window?.makeFirstResponder(tiles[at]?.parts[part] ?? browse)
      }
    }
    syncQueue()
  }

  /// Called after the model has loaded the queue's clips.
  func syncQueue() {
    let queue = hub.data.queue, shown = model?.tool == .queue
    Study.set(pinCount, "\(pins.count.formatted(.number)) pinned", 12, 400, palette.muted)
    Study.set(queueCount, queue.count.formatted(.number), 12, 400, palette.muted)
    reverse.isEnabled = queue.count > 1
    undo.isHidden = !hub.canUndoQueue
    clear.isHidden = queue.isEmpty
    for v in [emptyIcon, emptyTitle, emptyNote] as [NSView] { v.isHidden = !queue.isEmpty }
    pasteMode.showPasteMode(hub.pasteMode, queued: queue.count, ink: palette.accent)
    Study.set(pasteModeNote, hub.pasteMode?.isOn == true ? "\(queue.count.formatted(.number)) left" : "Each ⌘V pastes the next clip", 12, 400, palette.dim)
    for v in [pasteMode, pasteModeNote, queueScroll] as [NSView] { v.isHidden = queue.isEmpty }
    collect.showCollect(hub.collector, queued: queue.count, ink: palette.accent)
    copyNext.isHidden = queue.isEmpty
    pasteNext.isHidden = queue.isEmpty
    if shown { next.show(model?.queueHead, thumbs: thumbs) }
    let wanted = chosen
    table.reloadData()
    if let row = model?.items.firstIndex(where: { $0.id.rawValue == wanted }), row < table.numberOfRows {
      table.selectRowIndexes([row], byExtendingSelection: false)
      chosen = wanted
    } else {
      table.deselectAll(nil)
      chosen = nil
    }
    for (i, tile) in tiles where pins.indices.contains(i) { tile.isQueued = queue.contains(pins[i].id.rawValue) }
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let w = bounds.width, h = bounds.height
    guard w > 0, h > 0 else { return }
    let wide = w > 780, left = LibraryFrame.columnX(in: w), side = w - left
    let pad: CGFloat = wide ? 21 : 10, footH = LibraryFrame.footer(in: h), top = LibraryFrame.filterY
    Study.set(pinCount, "\(pins.count.formatted(.number)) pinned", 12, 400, palette.muted)
    Study.place(heading, x: LibraryFrame.headingX, midY: LibraryFrame.headingY, width: left - 38)
    Study.place(pinCount, x: LibraryFrame.headingX, midY: LibraryFrame.noteY, width: left - 38)
    pinScroll.frame = NSRect(x: 0, y: top, width: left, height: max(0, h - top - footH))
    footer.frame = NSRect(x: 0, y: h - footH, width: left, height: footH)
    footerLine.frame = NSRect(x: 0, y: 0, width: left, height: 1)
    browse.frame = NSRect(x: wide ? 19 : 13, y: ((footH - 28) / 2).rounded(), width: browse.naturalWidth, height: 28)
    pinNote.isHidden = !pins.isEmpty
    pinNote.frame = NSRect(x: pad, y: top + 46, width: left - pad * 2, height: 20)
    let lines = (pins.count + columns - 1) / columns
    pinDoc.frame = NSRect(x: 0, y: 0, width: left, height: max(pinScroll.frame.height, 4 + CGFloat(lines) * (PinTile.height + gap) - gap + 16))
    for (i, tile) in tiles { tile.frame = tileFrame(i) }
    showVisibleTiles()

    pane.frame = NSRect(x: left, y: 0, width: side, height: h)
    let inner: CGFloat = wide ? 21 : 14, right = side - 18
    Study.place(queueTitle, x: 19, midY: 28, width: Study.width("Paste queue", .study(14, 600)) + 6)
    Study.place(queueCount, x: queueTitle.frame.maxX + 2, midY: 28.5, width: 50)
    var x = right
    for b in [clear, undo] where !b.isHidden {
      b.frame = NSRect(x: x - b.naturalWidth, y: 14, width: b.naturalWidth, height: 28)
      x -= b.naturalWidth + 6
    }
    reverse.frame = NSRect(x: x - 27, y: 14.5, width: 27, height: 27)
    pasteMode.frame = NSRect(x: 19, y: 52, width: pasteMode.naturalWidth, height: 28)
    collect.frame = NSRect(x: pasteMode.isHidden ? 19 : right - collect.naturalWidth, y: 52, width: collect.naturalWidth, height: 28)
    // A narrow pane has no room for the note, which the switch's tooltip says too.
    let room = right - collect.naturalWidth - 8 - pasteMode.frame.maxX - 8
    pasteModeNote.isHidden = pasteMode.isHidden || room < Study.width(pasteModeNote.stringValue, .study(12)) + 4
    Study.place(pasteModeNote, x: pasteMode.frame.maxX + 8, midY: 66, width: max(0, room))
    let listTop: CGFloat = 92
    queueScroll.frame = NSRect(x: 0, y: listTop, width: side, height: max(0, h - listTop - footH))
    let rows = CGFloat(table.numberOfRows) * 51
    next.frame = NSRect(x: inner, y: 1, width: side - inner * 2, height: 146)
    table.pageWidth = side - inner * 2
    table.frame = NSRect(x: inner, y: 165, width: side - inner * 2, height: max(rows, 51))
    table.tableColumns.first?.width = side - inner * 2
    queueDoc.frame = NSRect(x: 0, y: 0, width: side, height: max(queueScroll.frame.height, 165 + rows + 16))
    let mid = 56 + (h - 56 - footH) / 2
    emptyIcon.frame = NSRect(x: side / 2 - 16, y: mid - 46, width: 32, height: 32)
    Study.place(emptyTitle, x: 12, midY: mid + 2, width: side - 24)
    Study.place(emptyNote, x: 12, midY: mid + 26, width: side - 24)
    queueLine.frame = NSRect(x: 0, y: h - footH, width: side, height: 1)
    copyNext.frame = NSRect(x: 19, y: h - footH + ((footH - 28) / 2).rounded(), width: copyNext.naturalWidth, height: 28)
    pasteNext.frame = NSRect(x: right - pasteNext.naturalWidth, y: copyNext.frame.minY, width: pasteNext.naturalWidth, height: 28)
  }

  // MARK: Pin tiles

  private var columns: Int { bounds.width > 780 ? max(2, Int((pinScroll.frame.width - 28) / 330)) : 1 }
  private let gap: CGFloat = 14
  private func tileFrame(_ i: Int) -> NSRect {
    let pad: CGFloat = bounds.width > 780 ? 21 : 10, w = (pinScroll.frame.width - pad * 2 - gap * CGFloat(columns - 1)) / CGFloat(columns)
    return NSRect(x: pad + CGFloat(i % columns) * (w + gap), y: 4 + CGFloat(i / columns) * (PinTile.height + gap), width: w, height: PinTile.height).integral
  }

  @objc private func showVisibleTiles() {
    let near = pinScroll.contentView.bounds.insetBy(dx: 0, dy: -200), queue = Set(hub.data.queue)
    for (i, tile) in tiles where !pins.indices.contains(i) || !near.intersects(tileFrame(i)) {
      tile.removeFromSuperview()
      tiles[i] = nil
    }
    let first = max(0, Int(near.minY / (PinTile.height + gap)) * columns)
    for i in first..<max(first, min(pins.count, first + columns * (Int(near.height / PinTile.height) + 3))) where tiles[i] == nil && near.intersects(tileFrame(i)) {
      let item = pins[i], tile = PinTile(item, app: item.sourceApp.flatMap { model?.appDisplayName(for: $0) }, palette: palette, thumbs: thumbs)
      tile.isQueued = queue.contains(item.id.rawValue)
      tile.onLook = { [weak self] in self?.onLook?(item) }
      tile.onUnpin = { [weak self] in self?.unpin(item) }
      tile.onQueue = { [weak self] in self?.toggleQueued(item.id.rawValue) }
      tile.frame = tileFrame(i)
      pinDoc.addSubview(tile)
      tiles[i] = tile
    }
  }

  /// macOS answered with names of apps. A tile that stands, also on a page that was left, takes its own.
  func showAppNames() {
    for tile in tiles.values {
      if let name = tile.item.sourceApp.flatMap({ model?.appInfos[$0]?.name }) { tile.showApp(name) }
    }
  }

  /// Clips can have gone since the pins were read, and nothing would take one of them out of the queue again.
  /// The queue can change before the store answers. The pin stays out then, or it would come after a Clear and
  /// take the place of its Undo.
  private func toggleQueued(_ id: String, into asked: [String]? = nil) {
    guard let model, !hub.data.queue.contains(id), job != nil || readAt != model.removals else { return hub.toggleQueued(id) }
    let store = model.storeForIdleRelease, removals = model.removals, queue = asked ?? hub.data.queue
    Task { [weak self] in
      let isThere = await Task.detached(priority: .userInitiated) { (try? store.clipsToForget([id]))?.isEmpty == true }.value
      guard let self, let model = self.model else { return }
      if !isThere || hub.data.queue != queue { NSSound.beep() } else if model.removals == removals { hub.toggleQueued(id) } else { toggleQueued(id, into: queue) }
    }
  }

  /// A pin can go while it is dragged, or be gone when the drag begins.
  private func drop(_ ids: [String], before target: String?) {
    hub.placeInQueue(ids, before: target, moving: ClipDrag.fromQueue)
    if let store = model?.storeForIdleRelease { hub.reconcile(store) }
  }

  private func unpin(_ item: ItemSummary) {
    guard let model else { return }
    let store = model.storeForIdleRelease
    Task { [weak self] in
      let done = await Task.detached(priority: .userInitiated) { (try? store.unpin(item.id)) != nil }.value
      model.pinsChanged(done ? "Unpinned clip" : "Couldn’t update the pin. Try again.", failed: !done)
      self?.reload()
    }
  }

  // MARK: Queue rows

  func numberOfRows(in tableView: NSTableView) -> Int {
    guard let model, model.tool == .queue else { return 0 }
    return model.items.count + (model.workspaceOffset == nil ? 0 : 1)
  }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    guard let model else { return nil }
    guard model.items.indices.contains(row) else {
      // The last row stands for the rest of a long queue and loads it when it appears.
      DispatchQueue.main.async { [weak model] in model?.loadMore() }
      return NSView()
    }
    let id = NSUserInterfaceItemIdentifier("QueueRow")
    let cell = tableView.makeView(withIdentifier: id, owner: self) as? QueueCell ?? {
      let cell = QueueCell(palette: palette)
      cell.identifier = id
      return cell
    }()
    let item = model.items[row], key = item.id.rawValue, hub = self.hub, queue = hub.data.queue, at = queue.firstIndex(of: key) ?? row
    cell.configure(item, position: at + 1, last: at == queue.count - 1, palette: palette, thumbs: thumbs)
    cell.onLook = { [weak self] in self?.onLook?(item) }
    cell.onMove = { step in
      hub.editQueue { queue in
        if let i = queue.firstIndex(of: key), queue.indices.contains(i + step) { queue.swapAt(i, i + step) }
      }
    }
    cell.onRemove = { hub.editQueue { $0.removeAll { $0 == key } } }
    return cell
  }

  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { CatalogRowView(palette: palette) }
  func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { model?.items.indices.contains(row) == true }
  func tableViewSelectionDidChange(_ notification: Notification) {
    let row = table.selectedRow
    chosen = model.flatMap { $0.items.indices.contains(row) ? $0.items[row].id.rawValue : nil }
  }

  func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
    guard let items = model?.items, items.indices.contains(row) else { return nil }
    return ClipDrag.item(for: [items[row].id.rawValue], fromQueue: true)
  }
  func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                 proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
    guard !ClipDrag.clips(in: info.draggingPasteboard).isEmpty else { return [] }
    tableView.setDropRow(min(row, model?.items.count ?? 0), dropOperation: .above)
    return (info.draggingSource as? NSTableView) === table ? .move : .copy
  }
  func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
    let ids = ClipDrag.clips(in: info.draggingPasteboard)
    guard !ids.isEmpty, let items = model?.items else { return false }
    ClipDrag.landed()
    drop(ids, before: items.indices.contains(row) ? items[row].id.rawValue : nil)
    return true
  }
  func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
    ClipDrag.end()
  }
}

/// The whole pane takes a pin, so an empty queue is as easy to drop on as a full one.
private final class QueuePane: StudyBox {
  var palette = StudyPalette.light { didSet { fill = palette.panel; needsDisplay = true } }
  var onDrop: (([String]) -> Void)?
  private let edge = StudyGhostBox()
  private var over = false { didSet { stroke = over ? palette.accent : nil; edge.fill = palette.sep } }
  init() {
    super.init()
    addSubview(edge)
    registerForDraggedTypes([ClipDrag.type])
  }
  required init?(coder: NSCoder) { nil }
  override func layout() { super.layout(); edge.fill = palette.sep; edge.frame = NSRect(x: 0, y: 0, width: 1, height: bounds.height) }
  override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
    over = !ClipDrag.clips(in: sender.draggingPasteboard).isEmpty
    return over ? .copy : []
  }
  override func draggingExited(_ sender: (any NSDraggingInfo)?) { over = false }
  override func draggingEnded(_ sender: any NSDraggingInfo) { over = false }
  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    let ids = ClipDrag.clips(in: sender.draggingPasteboard)
    guard !ids.isEmpty else { return false }
    ClipDrag.landed()
    onDrop?(ids)
    return true
  }
}

/// How pins, queue rows and Up next name a clip.
private struct ClipFace {
  let item: ItemSummary
  let category: LibraryCategory
  init(_ item: ItemSummary) { self.item = item; category = .classify(item) }
  var isImage: Bool { category == .images }
  var title: String { String(item.title.prefix(240)).split(whereSeparator: \.isWhitespace).joined(separator: " ") }
  var kind: String { category.kindName }
  var tile: StudyTile.Kind {
    switch category {
    case .links: .link
    case .code: .code
    case .files: .file
    default: .text
    }
  }

  static func draw(_ image: CGImage, in rect: NSRect, cover: Bool) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    context.saveGState()
    if cover { context.clip(to: rect) }
    context.translateBy(x: rect.midX, y: rect.midY)
    context.scaleBy(x: 1, y: -1)
    let sx = rect.width / CGFloat(image.width), sy = rect.height / CGFloat(image.height), fit = cover ? max(sx, sy) : min(sx, sy)
    let size = CGSize(width: CGFloat(image.width) * fit, height: CGFloat(image.height) * fit)
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
    context.restoreGState()
  }
}

@MainActor
final class PinTile: StudyBox, NSDraggingSource {
  static let height: CGFloat = 175
  var palette: StudyPalette { didSet { restyle() } }
  var isQueued = false { didSet { syncQueued() } }
  var onLook: (() -> Void)?
  var onUnpin: (() -> Void)?
  var onQueue: (() -> Void)?
  private let face: Face
  /// What can have the keyboard on a tile, and which of it does.
  var parts: [NSView] { [face, pin, queue] }
  var heldPart: Int? { parts.firstIndex { $0 === window?.firstResponder } }
  let item: ItemSummary
  private let titleLabel = NSTextField(labelWithString: "")
  private let kindLabel = NSTextField(labelWithString: "")
  private var name = ""
  private let kind: String
  private lazy var pin = StudyButton("", glyph: .pin, look: .square, palette: palette) { [weak self] in self?.onUnpin?() }
  private lazy var queue = StudyButton("", glyph: .stack, look: .square, palette: palette) { [weak self] in self?.onQueue?() }

  /// A button that also starts a drag once the pointer has moved.
  final class Face: NSButton {
    fileprivate let clip: ClipFace
    var palette = StudyPalette.light { didSet { needsDisplay = true } }
    var picture: CGImage? { didSet { needsDisplay = true } }
    var run: (() -> Void)?
    var drag: ((NSEvent) -> Void)?
    fileprivate init(_ clip: ClipFace) {
      self.clip = clip
      super.init(frame: .zero)
      title = ""
      isBordered = false
      wantsLayer = true
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool { run?(); return true }
    override func performClick(_ sender: Any?) { run?() }
    override func keyDown(with event: NSEvent) {
      if [49, 36, 76].contains(event.keyCode) { run?() } else { super.keyDown(with: event) }
    }
    override func mouseDown(with event: NSEvent) {
      let start = event.locationInWindow
      while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
        if next.type == .leftMouseUp {
          if bounds.contains(convert(next.locationInWindow, from: nil)) { run?() }
          return
        }
        if hypot(next.locationInWindow.x - start.x, next.locationInWindow.y - start.y) > 4 { drag?(event); return }
      }
    }
    override func draw(_ dirtyRect: NSRect) {
      if let picture { ClipFace.draw(picture, in: bounds, cover: true); return }
      if clip.isImage { palette.surface.setFill(); bounds.fill(); return }
      let (from, to): (NSColor, NSColor) = switch clip.tile {
      case .link: (.study(0x487EFF, 0x20), .study(0x487EFF, 0))
      case .file: (.study(0xB395FF, 0x2B), .study(0xB395FF, 0))
      default: (.study(0xFFB327, 0x1C), .study(0xF9AE23, 0x08))
      }
      NSGradient(starting: from, ending: to)?.draw(in: bounds, angle: 45)
      StudyTile.draw(clip.tile, in: NSRect(x: 15, y: 15, width: 27, height: 26), palette: palette, glyph: 17, radius: 7)
      let style = NSMutableParagraphStyle()
      style.lineHeightMultiple = 1.17
      style.lineBreakMode = .byWordWrapping
      NSAttributedString(string: clip.title, attributes: [
        .font: NSFont.study(14, 550), .kern: -0.16, .paragraphStyle: style,
        .foregroundColor: clip.tile == .link ? palette.accent : palette.ink
      ]).draw(with: NSRect(x: 15, y: 51, width: bounds.width - 30, height: bounds.height - 60),
              options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
  }

  init(_ item: ItemSummary, app: String?, palette: StudyPalette, thumbs: ClipThumbs) {
    self.item = item
    self.palette = palette
    let clip = ClipFace(item)
    face = Face(clip)
    kind = clip.kind
    super.init(radius: 13)
    clips = true
    for v in [face, titleLabel, kindLabel, pin, queue] as [NSView] { addSubview(v) }
    for label in [titleLabel, kindLabel] { label.usesSingleLineMode = true; label.lineBreakMode = .byTruncatingTail }
    if clip.isImage { face.picture = thumbs.picture(item.id, pixels: 520) { [weak self] in self?.face.picture = $0 } }
    face.run = { [weak self] in self?.onLook?() }
    face.drag = { [weak self] event in self?.beginDrag(event) }
    for b in [pin, queue] { b.glyphSide = 16 }
    pin.isOn = true
    pin.glyphFilled = true
    pin.onInk = .study(0xC17B08)
    pin.onFill = .study(0xFFA914, 0x19)
    pin.toolTip = "Unpin"
    showApp(app)
    restyle()
    syncQueued()
  }
  required init?(coder: NSCoder) { nil }

  /// The tile is named after the app, whose name can come later than the tile.
  func showApp(_ app: String?) {
    name = face.clip.isImage ? (app.map { "Image from " + $0 } ?? "Image") : app ?? kind
    face.setAccessibilityLabel("Preview " + name)
    pin.setAccessibilityLabel("Unpin " + name)
    Study.set(titleLabel, name, 13, 600, palette.ink)
  }

  private func restyle() {
    fill = palette.paper
    stroke = palette.sep
    face.palette = palette
    pin.palette = palette
    queue.palette = palette
    Study.set(titleLabel, name, 13, 600, palette.ink)
    Study.set(kindLabel, kind, 11, 400, palette.muted)
  }
  private func syncQueued() {
    queue.isOn = isQueued
    queue.glyph = isQueued ? .check : .stack
    queue.toolTip = isQueued ? "Remove from queue" : "Add to queue"
    queue.setAccessibilityLabel(queue.toolTip)
  }

  override func layout() {
    super.layout()
    let w = bounds.width
    face.frame = NSRect(x: 0, y: 0, width: w, height: 123)
    queue.frame = NSRect(x: w - 36, y: 136, width: 27, height: 27)
    pin.frame = NSRect(x: w - 66, y: 136, width: 27, height: 27)
    Study.place(titleLabel, x: 10, midY: 141, width: w - 82)
    Study.place(kindLabel, x: 10, midY: 159, width: w - 82)
  }

  private func beginDrag(_ event: NSEvent) {
    let drag = NSDraggingItem(pasteboardWriter: ClipDrag.item(for: [item.id.rawValue]))
    let size = face.bounds
    let image = NSImage(size: size.size)
    if let bitmap = face.bitmapImageRepForCachingDisplay(in: size) {
      face.cacheDisplay(in: size, to: bitmap)
      image.addRepresentation(bitmap)
    }
    drag.setDraggingFrame(face.frame, contents: image)
    beginDraggingSession(with: [drag], event: event, source: self)
  }
  func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
    context == .withinApplication ? .copy : []
  }
  func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { ClipDrag.end() }
}

/// The clip the next paste delivers, large.
private final class NextPreview: NSView {
  var palette = StudyPalette.light { didSet { chip.palette = palette; needsDisplay = true } }
  var onClick: (() -> Void)?
  private var clip: ClipFace?
  private var picture: CGImage?
  private let chip = Chip()
  override var isFlipped: Bool { true }

  final class Chip: NSView {
    var palette = StudyPalette.light { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
      let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
      palette.paper.setFill()
      shape.fill()
      palette.sep.setStroke()
      shape.stroke()
      StudyIcon.copy.draw(in: CGRect(x: 8, y: bounds.midY - 6.5, width: 13, height: 13), color: palette.dim)
      ("Up next" as NSString).draw(at: NSPoint(x: 26, y: bounds.midY - 7), withAttributes: [.font: NSFont.study(11, 550), .foregroundColor: palette.dim])
    }
  }
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    chip.frame = NSRect(x: 10, y: 10, width: 76, height: 22)
    addSubview(chip)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
  }
  required init?(coder: NSCoder) { nil }

  func show(_ item: ItemSummary?, thumbs: ClipThumbs) {
    guard item != clip?.item else { return }
    clip = item.map(ClipFace.init)
    picture = nil
    if let item, clip?.isImage == true {
      picture = thumbs.picture(item.id, pixels: 860) { [weak self] image in
        guard self?.clip?.item.id == item.id else { return }
        self?.picture = image
        self?.needsDisplay = true
      }
    }
    // Labels name the kind of clip; its text is only ever the value.
    setAccessibilityLabel("Up next: " + (clip.map { $0.isImage ? "image clip" : "text clip" } ?? "nothing"))
    setAccessibilityValue(clip?.title ?? "")
    needsDisplay = true
  }
  func clear() { clip = nil; picture = nil; needsDisplay = true }
  override func accessibilityPerformPress() -> Bool { onClick?(); return true }
  override func mouseDown(with event: NSEvent) {}
  override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() } }

  override func draw(_ dirtyRect: NSRect) {
    let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
    StudyStage.light(in: bounds, shape: shape, palette: palette)
    if let picture {
      NSGraphicsContext.saveGraphicsState()
      shape.addClip()
      ClipFace.draw(picture, in: bounds, cover: true)
      NSGraphicsContext.restoreGraphicsState()
    } else if let clip, !clip.isImage {
      let style = NSMutableParagraphStyle()
      style.alignment = .center
      style.lineHeightMultiple = 1.2
      let text = NSAttributedString(string: clip.title, attributes: [
        .font: clip.category == .code ? NSFont.code(13, .regular) : NSFont.study(15, 520), .kern: -0.35,
        .foregroundColor: clip.category == .links ? palette.accent : palette.ink, .paragraphStyle: style])
      let room = NSSize(width: bounds.width - 36, height: 74)
      let h = min(room.height, ceil(text.boundingRect(with: room, options: .usesLineFragmentOrigin).height))
      text.draw(with: NSRect(x: 18, y: 82 - h / 2, width: room.width, height: h + 2), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
    palette.sep.setStroke()
    shape.stroke()
  }
}

final class QueueCell: NSTableCellView {
  private var clip: ClipFace?
  private var position = 0
  private var palette: StudyPalette
  private var picture: CGImage?
  var onLook: (() -> Void)?
  var onMove: ((Int) -> Void)?
  var onRemove: (() -> Void)?
  private lazy var up = StudyButton("", glyph: .up, look: .square, palette: palette) { [weak self] in self?.onMove?(-1) }
  private lazy var down = StudyButton("", glyph: .down, look: .square, palette: palette) { [weak self] in self?.onMove?(1) }
  private lazy var remove = StudyButton("", glyph: .close, look: .square, palette: palette) { [weak self] in self?.onRemove?() }
  override var isFlipped: Bool { true }

  init(palette: StudyPalette) {
    self.palette = palette
    super.init(frame: .zero)
    for (b, name) in [(up, "Move up"), (down, "Move down"), (remove, "Remove from queue")] {
      b.glyphSide = 16
      b.toolTip = name
      b.setAccessibilityLabel(name)
      addSubview(b)
    }
  }
  required init?(coder: NSCoder) { nil }

  func configure(_ item: ItemSummary, position: Int, last: Bool, palette: StudyPalette, thumbs: ClipThumbs) {
    clip = ClipFace(item)
    self.position = position
    self.palette = palette
    for b in [up, down, remove] { b.palette = palette }
    up.isEnabled = position > 1
    down.isEnabled = !last
    picture = clip?.isImage == true ? thumbs.picture(item.id) { [weak self] image in
      guard self?.clip?.item.id == item.id else { return }
      self?.picture = image
      self?.needsDisplay = true
    } : nil
    setAccessibilityLabel("\(position), " + (clip?.isImage == true ? "image clip" : "text clip"))
    setAccessibilityValue(clip?.title ?? "")
    needsDisplay = true
    needsLayout = true
  }
  override func layout() {
    super.layout()
    let w = bounds.width
    remove.frame = NSRect(x: w - 27, y: 12, width: 27, height: 27)
    down.frame = NSRect(x: w - 56, y: 12, width: 27, height: 27)
    up.frame = NSRect(x: w - 85, y: 12, width: 27, height: 27)
  }
  override func mouseUp(with event: NSEvent) {
    super.mouseUp(with: event)
    if event.clickCount == 1, convert(event.locationInWindow, from: nil).x < up.frame.minX { onLook?() }
  }
  override func draw(_ dirtyRect: NSRect) {
    guard let clip else { return }
    palette.sep.setFill()
    NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    let mid: CGFloat = 25.5, art = NSRect(x: 22, y: mid - 16, width: 34, height: 32)
    func text(_ value: String, _ size: CGFloat, _ weight: CGFloat, _ color: NSColor, x: CGFloat, mid: CGFloat, width: CGFloat) {
      let style = NSMutableParagraphStyle()
      style.lineBreakMode = .byTruncatingTail
      let string = NSAttributedString(string: value, attributes: [.font: NSFont.study(size, weight, tabular: x == 0), .foregroundColor: color, .kern: -0.16, .paragraphStyle: style])
      let h = ceil(string.size().height)
      string.draw(in: NSRect(x: x, y: (mid - h / 2).rounded(), width: max(0, width), height: h))
    }
    text(String(position), 12, 400, palette.muted, x: 0, mid: mid, width: 22)
    if let picture {
      NSGraphicsContext.saveGraphicsState()
      NSBezierPath(roundedRect: art, xRadius: 7, yRadius: 7).addClip()
      ClipFace.draw(picture, in: art, cover: true)
      NSGraphicsContext.restoreGraphicsState()
    } else { StudyTile.draw(clip.tile, in: art, palette: palette, glyph: 17, radius: 7) }
    let room = bounds.width - 85 - 70
    text(clip.isImage ? clip.item.title : clip.title, 13, 600, palette.ink, x: 65, mid: mid - 8, width: room)
    text(clip.kind, 11, 400, palette.muted, x: 65, mid: mid + 9, width: room)
  }
}
