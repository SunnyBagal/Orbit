import AppKit
import ClipCore

/// Small pictures for pages that show clips outside the main list. Bounded, and dropped with them.
@MainActor
final class ClipThumbs {
  private let cache: NSCache<NSString, CGImage> = {
    let cache = NSCache<NSString, CGImage>()
    cache.countLimit = 96
    cache.totalCostLimit = 8 * 1_024 * 1_024
    return cache
  }()
  private var waiting: [String: [(CGImage) -> Void]] = [:]
  private var jobs: [String: Task<Void, Never>] = [:]
  var store: ClipStore?

  func picture(_ id: ItemID, pixels: Int = 208, then: @escaping (CGImage) -> Void) -> CGImage? {
    let key = "\(pixels)/" + id.rawValue
    if let hit = cache.object(forKey: key as NSString) { return hit }
    guard let store else { return nil }
    waiting[key, default: []].append(then)
    guard jobs[key] == nil else { return nil }
    jobs[key] = Task { [weak self] in
      let image = await Task.detached(priority: .utility) { () -> CGImage? in
        // A clip saved a moment ago may not have its small picture yet, and nobody asks again.
        guard let url = try? await store.waitForThumbnail(id) else { return nil }
        return await LibraryViewModel.decodeRowThumbnail(at: url, maxPixelSize: pixels)
      }.value
      guard !Task.isCancelled, let self else { return }
      jobs[key] = nil
      let calls = waiting.removeValue(forKey: key) ?? []
      guard let image else { return }
      cache.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
      calls.forEach { $0(image) }
    }
    return nil
  }

  var isIdle: Bool { jobs.isEmpty }

  func clear() {
    jobs.values.forEach { $0.cancel() }
    jobs = [:]
    waiting = [:]
    cache.removeAllObjects()
  }
}

/// Shelves as folders, or rows, over the complete list of what is on them.
@MainActor
final class CollectionsPage: NSView, NSTableViewDataSource, NSTableViewDelegate {
  struct Entry: Sendable {
    let print: FolderPrint
    let form: ClipForm
    var id: ItemID { print.id }
    var kind: String {
      switch print.category {
      case .images: "Image"
      case .links: "Link"
      case .code: "Code"
      case .files: ((print.title as NSString).pathExtension.isEmpty ? "" : (print.title as NSString).pathExtension.uppercased() + " ") + "file"
      default: "Text"
      }
    }
  }
  struct Row {
    let entry: Entry
    let owner: Shelf
    let others: Int
  }

  var store: ClipStore? { didSet { thumbs.store = store } }
  var palette = StudyPalette.light { didSet { recolor() } }
  var onOpen: ((UUID, ItemID?) -> Void)?
  var onFloat: ((Shelf) -> Void)?
  /// A dragged clip couldn't be handed over.
  var onNotice: ((PasteNotice) -> Void)?
  var query = "" { didSet { if query != oldValue { arrange() } } }
  private(set) var group: String?
  private(set) var isLoading = false
  private let thumbs = ClipThumbs()
  private var entries: [String: Entry] = [:]
  /// Clips that are gone from the store and still stand on a shelf until it is tidied. Asked for once.
  private var gone: Set<String> = []
  private var job: Task<Void, Never>?
  /// Which clips are gone, from the moment one may be until the store has answered.
  private var question: Task<Void, Never>?
  private var shelves: [Shelf] = []
  private(set) var rows: [Row] = []
  private var form: ClipForm?
  private let forms: [ClipForm?] = [nil, .image, .text, .file]
  private var lastSize = NSSize.zero
  private var pausedScroll: CGFloat?

  private static let listKey = "OrbitCollectionsAsList", sortKey = "OrbitCollectionsAZ"
  var asList = UserDefaults.standard.bool(forKey: CollectionsPage.listKey) {
    didSet { UserDefaults.standard.set(asList, forKey: Self.listKey); views.selected = asList ? 1 : 0; arrange() }
  }
  var alphabetical = UserDefaults.standard.bool(forKey: CollectionsPage.sortKey) {
    didSet { UserDefaults.standard.set(alphabetical, forKey: Self.sortKey); arrange() }
  }

  let scroll = NSScrollView.study(nil)
  private let doc = StudyBox()
  private let heading = Study.label("", LibraryFrame.headingSize, 660, .labelColor)
  private let stats = Study.label("", 12, 400, .labelColor)
  private lazy var sortButton = StudyButton("Created", glyph: .sort, look: .plain, palette: palette) { [weak self] in self?.alphabetical.toggle() }
  private lazy var views = StudySegments(["Grid view", "List view"], glyphs: [.tiles, .rows], palette: palette, height: 26)
  private let rule = StudyGhostBox()
  private let itemsHeading = Study.label("Items", 19, 640, .labelColor)
  private lazy var filter = StudySegments(["All", "Images", "Text", "Files"], palette: palette, fontSize: 13, padding: 12, height: 27)
  private let note = Study.label("", 13, 400, .labelColor)
  private(set) var cards: [ShelfCard] = []
  let table = CatalogTable()

  override var isFlipped: Bool { true }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    scroll.documentView = doc
    addSubview(scroll)
    for v in [heading, stats, sortButton, views, rule, itemsHeading, filter, note, table] as [NSView] { doc.addSubview(v) }
    sortButton.glyphSide = 16
    sortButton.fontSize = 13
    sortButton.toolTip = "Change the order of shelves"
    views.setAccessibilityLabel("Shelf view")
    views.selected = asList ? 1 : 0
    views.onPick = { [weak self] i in self?.asList = i == 1 }
    filter.setAccessibilityLabel("Filter items")
    filter.onPick = { [weak self] i in
      guard let self else { return }
      form = forms[i]
      arrange()
    }
    note.alignment = .center
    let column = NSTableColumn(identifier: .init("item"))
    column.resizingMask = .autoresizingMask
    table.addTableColumn(column)
    table.headerView = nil
    table.backgroundColor = .clear
    table.style = .plain
    table.selectionHighlightStyle = .none
    table.intercellSpacing = .zero
    table.rowHeight = 54
    table.focusRingType = .none
    table.setAccessibilityLabel("Items on shelves")
    for isLocal in [true, false] { table.setDraggingSourceOperationMask(.copy, forLocal: isLocal) }
    table.dataSource = self
    table.delegate = self
    table.target = self
    table.action = #selector(choose)
    table.onOpen = { [weak self] in self?.open(row: self?.table.selectedRow ?? -1) }
    scroll.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
    NotificationCenter.default.addObserver(self, selector: #selector(clipsCompleted), name: OrbitWorkspace.clipsCompleted, object: nil)
    recolor()
  }
  required init?(coder: NSCoder) { nil }

  /// These clips got the rest of their copy: read them again, and what is being read too.
  @objc private func clipsCompleted(_ note: Notification) {
    guard let clips = note.userInfo?["clips"] as? Set<String>, isLoading || clips.contains(where: { entries[$0] != nil }) else { return }
    clips.forEach { entries[$0] = nil }
    thumbs.clear()
    reload(group: group)
  }

  private func recolor() {
    rule.fill = palette.sep
    Study.set(itemsHeading, "Items", 19, 640, palette.ink, kern: -0.36)
    sortButton.palette = palette
    views.palette = palette
    filter.palette = palette
    cards.forEach { $0.palette = palette }
    table.palette = palette
    table.reloadData()
    syncHeading()
  }

  // MARK: Loading

  /// Reads every item on every shelf once, as titles and types only. Pictures load when shown.
  func reload(group: String?) {
    if group != self.group {
      self.group = group
      form = nil
      filter.selected = 0
      pausedScroll = nil
      scroll.contentView.scroll(to: .zero)
    }
    shelves = OrbitWorkspace.shared.data.shelves
    let wanted = Set(shelves.flatMap(\.ids)), missing = wanted.filter { entries[$0] == nil && !gone.contains($0) }
    entries = entries.filter { wanted.contains($0.key) }
    gone.formIntersection(wanted)
    job?.cancel()
    guard !missing.isEmpty, let store else { isLoading = false; arrange(); return }
    isLoading = true
    arrange()
    job = Task { [weak self] in
      let work = Task.detached(priority: .userInitiated) { () -> ([String: Entry], Set<String>) in
        var found: [String: Entry] = [:]
        for id in missing {
          guard !Task.isCancelled else { break }
          guard let item = try? store.summary(ItemID(id)) else { continue }
          let title = String(item.title.prefix(400)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
          found[id] = Entry(print: FolderPrint(id: item.id, title: title, category: .classify(item)), form: ClipForm(item))
        }
        // A clip whose delete can still be undone has no summary either, but the store still has it.
        let unread = missing.subtracting(found.keys)
        return (found, unread.isEmpty ? [] : (try? store.clipsToForget(unread)) ?? [])
      }
      let (found, lost) = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
      guard !Task.isCancelled, let self else { return }
      entries.merge(found) { _, new in new }
      gone.formUnion(lost)
      isLoading = false
      arrange()
    }
  }

  /// These clips were deleted: what was read of them goes. One that Undo can bring back keeps its place
  /// on the shelf. A page on screen, or one still reading, reads its shelves again.
  func drop(_ ids: Set<String>) {
    let reading = isLoading && job != nil
    guard reading || ids.contains(where: { entries[$0] != nil }) else { return }
    ids.forEach { entries[$0] = nil }
    if reading || !isHidden { reload(group: group) }
  }

  /// Any clip may have gone. Asked at once and off the main thread, so that the answer is there before
  /// Back from an open shelf. A newer question takes the place of an older one.
  func askLost() {
    if isLoading { reload(group: group) } // what was read so far may be gone too
    guard let store, !entries.isEmpty else { return }
    let ids = Set(entries.keys)
    question?.cancel()
    question = Task { [weak self] in
      let lost = await Task.detached(priority: .userInitiated) { try? store.clipsToForget(ids) }.value
      guard !Task.isCancelled, let self, let lost else { return } // a failed read is no answer
      question = nil
      gone.formUnion(lost)
      if !lost.isEmpty { drop(lost) }
    }
  }

  /// Back from an open shelf never waits for the store. Without its answer any clip may be gone, so
  /// none is shown until all are read again. The folders, search, filter and place stay.
  func dropUnsure() {
    guard question != nil else { return }
    question?.cancel()
    question = nil
    entries = [:]
  }

  /// Undo may have brought a clip back to its shelf.
  func readReturned() {
    guard !isLoading, shelves.contains(where: { $0.ids.contains { entries[$0] == nil && !gone.contains($0) } }) else { return }
    reload(group: group)
  }

  /// Hidden behind a shelf: keeps the search, filter and scroll position for Back.
  /// A second shelf opened from the first keeps the place: the hidden page may have moved since.
  func pause() { if pausedScroll == nil { pausedScroll = scroll.contentView.bounds.minY } }

  /// Another section. The folders stay built, with their own pictures and place, for the next visit;
  /// if one still waits for a picture, or a clip may be gone, all are built again then.
  func stop() {
    guard thumbs.isIdle, !isLoading, question == nil else { return forget() }
    pause()
    thumbs.clear()
    if form != nil { form = nil; filter.selected = 0; arrange() }
    query = ""
  }

  /// Clips were deleted, or the Library closes.
  func forget() {
    pause()
    job?.cancel()
    job = nil
    question?.cancel()
    question = nil
    isLoading = false
    thumbs.clear()
    entries = [:]
    gone = []
    cards.forEach { $0.removeFromSuperview() }
    cards = []
    rows = []
    table.reloadData()
    query = ""
    form = nil
    filter.selected = 0
  }

  // MARK: Arranging

  private func matches(_ text: String, _ q: String) -> Bool { q.isEmpty || text.localizedCaseInsensitiveContains(q) }

  private func arrange() {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    var shown = shelves.filter { shelf in
      (group == nil || shelf.group == group)
        && (matches(shelf.group, q) || matches(shelf.name, q) || shelf.ids.contains { entries[$0].map { matches($0.print.title, q) } ?? false })
    }
    if alphabetical { shown.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending } }
    var owners: [String: (Shelf, Int)] = [:], order: [String] = []
    for shelf in shown {
      for id in shelf.ids {
        if let known = owners[id] { owners[id] = (known.0, known.1 + 1) } else { owners[id] = (shelf, 0); order.append(id) }
      }
    }
    let named = Set(shown.filter { matches($0.group, q) || matches($0.name, q) }.flatMap(\.ids))
    rows = order.compactMap { id in
      guard let entry = entries[id], let owner = owners[id], form == nil || entry.form == form,
            matches(entry.print.title, q) || named.contains(id) else { return nil }
      return Row(entry: entry, owner: owner.0, others: owner.1)
    }
    visibleShelves = shown
    uniqueItems = order.filter { entries[$0] != nil }.count
    while cards.count > shown.count { cards.removeLast().removeFromSuperview() }
    while cards.count < shown.count {
      let card = ShelfCard(palette: palette)
      cards.append(card)
      doc.addSubview(card)
    }
    for (card, shelf) in zip(cards, shown) {
      card.configure(shelf, entries: shelf.ids.compactMap { entries[$0] }, asList: asList, thumbs: thumbs)
      card.onOpen = { [weak self] in self?.onOpen?(shelf.id, nil) }
      card.onFloat = { [weak self] in self?.onFloat?(shelf) }
      card.onTake = { ids in OrbitWorkspace.shared.update { record in for id in ids { record.add(id, to: shelf.id) } } }
    }
    syncHeading()
    table.reloadData()
    lastSize = .zero
    needsLayout = true
  }
  private var visibleShelves: [Shelf] = []
  private var uniqueItems = 0

  private func syncHeading() {
    LibraryFrame.heading(heading, group ?? "Collections", palette.ink)
    let n = visibleShelves.count
    Study.set(stats, "\(n) \(n == 1 ? "shelf" : "shelves")  ·  \(uniqueItems.formatted(.number)) \(uniqueItems == 1 ? "item" : "items")", 12, 400, palette.muted)
    sortButton.title = alphabetical ? "A – Z" : "Created"
    let text = visibleShelves.isEmpty ? (query.isEmpty ? "No shelves in this collection" : isLoading ? "" : "No matching shelves")
      : isLoading ? "" : uniqueItems == 0 ? "Clips you add to a shelf are listed here" : "No items match this filter"
    Study.set(note, text, 14, 400, palette.dim)
  }

  override func layout() {
    super.layout()
    scroll.frame = bounds
    guard bounds.size != lastSize, bounds.width > 0 else { return }
    lastSize = bounds.size
    place()
    // Back in front with every row in place: only now does the page reach that far down again.
    if !isHidden, !isLoading, let y = pausedScroll {
      pausedScroll = nil
      scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
    }
  }

  /// Folder scale by page width, as the study steps it down.
  private var zoom: CGFloat { tier == 2 ? 1 : tier == 1 ? 0.88 : 0.76 }
  /// 2 for a full-width window, 1 and 0 as the sidebar steps down with it.
  var tier = 2 { didSet { if tier != oldValue { lastSize = .zero; needsLayout = true } } }

  private func place() {
    let pad = LibraryFrame.margin, w = bounds.width - pad * 2
    views.place(at: NSPoint(x: 0, y: 0))
    let viewsX = pad + w - views.frame.width
    views.setFrameOrigin(NSPoint(x: viewsX, y: LibraryFrame.headingY - 13))
    sortButton.frame = NSRect(x: viewsX - 12 - sortButton.naturalWidth, y: LibraryFrame.headingY - 14, width: sortButton.naturalWidth, height: 28)
    Study.place(heading, x: LibraryFrame.headingX, midY: LibraryFrame.headingY, width: sortButton.frame.minX - pad - 12)
    Study.place(stats, x: LibraryFrame.headingX, midY: LibraryFrame.noteY, width: w)
    var y: CGFloat = 88
    if asList {
      for card in cards {
        card.frame = NSRect(x: pad, y: y, width: w, height: 64)
        y += 66
      }
      y -= cards.isEmpty ? 0 : 2
    } else {
      let gap: CGFloat = tier == 0 ? 6 : 12
      let columns = bounds.width < 580 ? 2 : max(3, Int((w + gap) / 380))
      let width = (w - gap * CGFloat(columns - 1)) / CGFloat(columns)
      let height = (zoom < 0.8 ? 32 : 40) + 116 * zoom + 15 + 58
      for (i, card) in cards.enumerated() {
        card.zoom = zoom
        card.frame = NSRect(x: pad + CGFloat(i % columns) * (width + gap), y: y + CGFloat(i / columns) * (height + gap), width: width, height: height).integral
      }
      let lines = (cards.count + columns - 1) / columns
      y += CGFloat(lines) * (height + gap) - (lines > 0 ? gap : 0)
    }
    y += 23
    let empty = visibleShelves.isEmpty
    for v in [rule, itemsHeading, filter] as [NSView] { v.isHidden = empty }
    rule.frame = NSRect(x: pad, y: y, width: w, height: 1)
    filter.place(at: NSPoint(x: 0, y: 0))
    filter.setFrameOrigin(NSPoint(x: pad + w - filter.frame.width, y: y + 19))
    Study.place(itemsHeading, x: pad - 2, midY: y + 36, width: 160)
    if empty { y = 88 } else { y += 62 }
    note.isHidden = !rows.isEmpty
    Study.place(note, x: pad, midY: y + 34, width: w)
    table.isHidden = rows.isEmpty
    table.pageWidth = w
    table.frame = NSRect(x: pad, y: y, width: w, height: CGFloat(rows.count) * 54)
    table.tableColumns.first?.width = w
    doc.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height, y + max(70, table.frame.height) + 28))
    scrolled()
  }

  /// Folders ask for their pictures as they come into view.
  @objc private func scrolled() {
    let near = scroll.contentView.bounds.insetBy(dx: 0, dy: -240)
    for card in cards { card.setNear(near.intersects(card.frame)) }
  }

  // MARK: Items

  func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    let id = NSUserInterfaceItemIdentifier("CatalogRow")
    let cell = tableView.makeView(withIdentifier: id, owner: self) as? CatalogCell ?? {
      let cell = CatalogCell()
      cell.identifier = id
      return cell
    }()
    let item = rows[row]
    cell.configure(item, first: row == 0, palette: palette, thumbs: thumbs)
    cell.onPress = { [weak self] in self?.open(row: row) }
    return cell
  }

  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { CatalogRowView(palette: palette) }

  func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
    guard rows.indices.contains(row), let store else { return nil }
    return ClipDrag.item(for: rows[row].entry.id, in: store, tell: { [weak self] in self?.onNotice?($0) })
  }
  func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
    ClipDrag.end(operation)
  }

  @objc private func choose() { open(row: table.clickedRow) }

  private func open(row: Int) {
    guard rows.indices.contains(row) else { return }
    onOpen?(rows[row].owner.id, rows[row].entry.id)
  }

  /// Back from a shelf: its folder has the keyboard, in the place the page kept.
  func focusShelf(_ id: UUID) {
    guard let i = visibleShelves.firstIndex(where: { $0.id == id }), cards.indices.contains(i) else { return }
    window?.makeFirstResponder(cards[i])
  }

  /// Down or Return from the search field.
  func focusItems() -> Bool {
    guard !rows.isEmpty, let window else { return false }
    window.makeFirstResponder(table)
    if table.selectedRow < 0 { table.selectRowIndexes([0], byExtendingSelection: false) }
    table.scrollRowToVisible(table.selectedRow)
    return true
  }
}

/// One shelf: a folder with its name and what is in it, or the same on one line.
@MainActor
final class ShelfCard: NSButton {
  var palette: StudyPalette { didSet { restyle() } }
  var zoom: CGFloat = 1 { didSet { needsLayout = true } }
  var onOpen: (() -> Void)?
  var onFloat: (() -> Void)?
  let art = FolderArt(frame: .zero)
  private(set) lazy var floatButton: StudyButton = {
    let button = StudyButton("", glyph: .pop, look: .square, palette: palette) { [weak self] in self?.onFloat?() }
    button.glyphSide = 15
    return button
  }()
  private let plate = StudyGhostBox(radius: 18)
  private let nameLabel = NSTextField(labelWithString: "")
  private let groupLabel = NSTextField(labelWithString: "")
  private let countLabel = NSTextField(labelWithString: "")
  private let pop = StudyGhostBox(radius: 7)
  private var shelf: Shelf?
  private var asList = false
  private var counts = ""
  private var prints: [FolderPrint] = []
  private var pictures: [ItemID: CGImage] = [:]
  private var near = false
  private weak var thumbs: ClipThumbs?
  private(set) var isHovered = false
  var onTake: (([String]) -> Void)?
  /// A clip or file is being dragged over the folder.
  var isTarget = false { didSet { restyle() } }

  init(palette: StudyPalette) {
    self.palette = palette
    super.init(frame: .zero)
    title = ""
    isBordered = false
    setButtonType(.momentaryChange)
    target = self
    action = #selector(press)
    wantsLayer = true
    for label in [nameLabel, groupLabel, countLabel] {
      label.usesSingleLineMode = true
      label.lineBreakMode = .byTruncatingTail
    }
    for v in [plate, art, nameLabel, groupLabel, countLabel, pop, floatButton] as [NSView] { addSubview(v) }
    registerForDraggedTypes([ClipDrag.type])
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self, userInfo: nil))
  }
  required init?(coder: NSCoder) { nil }
  @objc private func press() { onOpen?() }
  override var isFlipped: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func draw(_ dirtyRect: NSRect) {}

  override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
    guard !ClipDrag.clips(in: sender.draggingPasteboard).isEmpty else { return [] }
    isTarget = true
    art.setRaised(true)
    return .copy
  }
  override func draggingExited(_ sender: (any NSDraggingInfo)?) { endDrag() }
  override func draggingEnded(_ sender: any NSDraggingInfo) { endDrag() }
  private func endDrag() { isTarget = false; art.setRaised(isHovered) }
  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    let ids = ClipDrag.clips(in: sender.draggingPasteboard)
    guard !ids.isEmpty else { return false }
    ClipDrag.landed()
    onTake?(ids)
    return true
  }
  override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 18, yRadius: 18).fill() }
  override var focusRingMaskBounds: NSRect { bounds }
  override func accessibilityChildren() -> [Any]? { [floatButton] }

  // Only the folder itself opens it; labels and art pass their clicks through to the button.
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === floatButton ? hit : hit == nil ? nil : self
  }

  override func mouseEntered(with event: NSEvent) { setHovered(true) }
  override func mouseExited(with event: NSEvent) { setHovered(false) }
  override func viewDidHide() { super.viewDidHide(); setHovered(false) }
  override func becomeFirstResponder() -> Bool { setHovered(true); return super.becomeFirstResponder() }
  override func resignFirstResponder() -> Bool { setHovered(false); return super.resignFirstResponder() }

  func setHovered(_ on: Bool) {
    guard on != isHovered else { return }
    isHovered = on
    art.setRaised(on)
    restyle(animated: true)
  }

  func configure(_ shelf: Shelf, entries: [CollectionsPage.Entry], asList: Bool, thumbs: ClipThumbs) {
    self.thumbs = thumbs
    self.asList = asList
    let parts: [(ClipForm, String)] = [(.image, "image"), (.text, "text clip"), (.file, "file")]
    counts = parts.compactMap { form, name in
      let n = entries.filter { $0.form == form }.count
      return n == 0 ? nil : "\(n.formatted(.number)) \(name)\(n == 1 ? "" : "s")"
    }.joined(separator: " · ")
    if counts.isEmpty { counts = "Empty shelf" }
    // One of each kind when there are several kinds, else the newest three.
    var kinds: [CollectionsPage.Entry] = []
    for entry in entries where !kinds.contains(where: { $0.form == entry.form }) { kinds.append(entry) }
    let chosen = (kinds.count > 1 ? kinds : Array(entries.suffix(3))).map(\.print)
    let tint = shelf.tint ?? .blue
    let same = chosen.map(\.id) == prints.map(\.id) && self.shelf?.tint == shelf.tint && self.shelf != nil
    self.shelf = shelf
    title = shelf.name
    setAccessibilityLabel("Open \(shelf.name), \(shelf.group), \(counts)")
    floatButton.setAccessibilityLabel("Float \(shelf.name)")
    floatButton.toolTip = "Float \(shelf.name)"
    if !same {
      prints = chosen
      pictures = [:]
      art.setTint(tint.folder)
      art.setPrints([])
      if near { near = false; setNear(true) }
    }
    restyle()
    needsLayout = true
  }

  func setNear(_ on: Bool) {
    guard on != near else { return }
    near = on
    guard on else { pictures = [:]; art.setPrints([]); return }
    for print in prints {
      if !print.isImage { pictures[print.id] = FolderArt.paper(print) }
      else if let hit = thumbs?.picture(print.id, then: { [weak self] image in
        guard let self, near, prints.contains(where: { $0.id == print.id }) else { return }
        pictures[print.id] = image
        showPrints()
      }) { pictures[print.id] = hit }
    }
    showPrints()
  }

  private func showPrints() {
    // Every print keeps its place while its picture loads: a plain sheet stands in.
    art.setPrints(prints.compactMap { pictures[$0.id] ?? Self.blank })
  }
  private static let blank: CGImage? = {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    context?.setFillColor(CGColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1))
    context?.fill([CGRect(x: 0, y: 0, width: 4, height: 4)])
    return context?.makeImage()
  }()

  private func restyle(animated: Bool = false) {
    guard let shelf else { return }
    let tint = (shelf.tint ?? .blue).folder
    plate.fill = isHovered || isTarget ? tint.withAlphaComponent(0.07) : nil
    plate.stroke = isTarget ? tint : nil
    nameLabel.alignment = asList ? .natural : .center
    countLabel.alignment = asList ? .right : .center
    Study.set(nameLabel, shelf.name, asList ? 14 : 16, 600, palette.ink, kern: -0.25)
    Study.set(groupLabel, shelf.group, 12, 400, palette.muted)
    Study.set(countLabel, counts, 12.5, 400, palette.muted)
    groupLabel.isHidden = !asList
    pop.fill = palette.paper
    pop.stroke = palette.sep
    floatButton.palette = palette
    let alpha: CGFloat = asList || isHovered ? 1 : 0
    NSAnimationContext.runAnimationGroup { context in
      context.duration = animated && !Study.reduceMotion ? 0.16 : 0
      context.allowsImplicitAnimation = true
      for v in [pop, floatButton] as [NSView] { v.animator().alphaValue = alpha }
    }
  }

  override func layout() {
    super.layout()
    let w = bounds.width, h = bounds.height
    plate.frame = bounds
    if asList {
      art.zoom = 0.33
      art.frame = NSRect(x: 10, y: 16, width: 61, height: 38)
      Study.place(nameLabel, x: 85, midY: 24, width: w * 0.5)
      Study.place(groupLabel, x: 85, midY: 43, width: w * 0.5)
      Study.place(countLabel, x: w * 0.54, midY: 33, width: w * 0.46 - 48)
      floatButton.frame = NSRect(x: w - 36, y: 16, width: 27, height: 27)
    } else {
      art.zoom = zoom
      let size = NSSize(width: 184 * zoom, height: 116 * zoom), top: CGFloat = zoom < 0.8 ? 32 : 40
      art.frame = NSRect(x: ((w - size.width) / 2).rounded(), y: top, width: size.width, height: size.height)
      Study.place(nameLabel, x: 7, midY: h - 44, width: w - 14)
      Study.place(countLabel, x: 7, midY: h - 22, width: w - 14)
      floatButton.frame = NSRect(x: w - 36, y: 9, width: 27, height: 27)
    }
    pop.frame = floatButton.frame
  }
}

final class CatalogTable: NSTableView {
  var palette = StudyPalette.light
  var onOpen: (() -> Void)?
  /// The table lives inside a taller page, not as the scroll view's document, so it keeps the
  /// width the page gives it instead of growing to the clip view's.
  var pageWidth: CGFloat = 0
  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(NSSize(width: pageWidth > 0 ? pageWidth : newSize.width, height: newSize.height))
  }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func keyDown(with event: NSEvent) {
    switch event.keyCode {
    case 36, 76: if !event.isARepeat { onOpen?() }
    default: super.keyDown(with: event)
    }
  }
}

/// Hover and keyboard selection share the study's one quiet fill.
final class CatalogRowView: NSTableRowView {
  let palette: StudyPalette
  private var hovering = false { didSet { needsDisplay = true } }
  init(palette: StudyPalette) {
    self.palette = palette
    super.init(frame: .zero)
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self, userInfo: nil))
  }
  required init?(coder: NSCoder) { nil }
  override func mouseEntered(with event: NSEvent) { hovering = true }
  override func mouseExited(with event: NSEvent) { hovering = false }
  override func viewDidHide() { super.viewDidHide(); hovering = false }
  override func prepareForReuse() { super.prepareForReuse(); hovering = false }
  override var isSelected: Bool { didSet { needsDisplay = true } }
  override func drawBackground(in dirtyRect: NSRect) {
    guard hovering || isSelected else { return }
    (isSelected ? palette.selected : palette.hover).setFill()
    NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
  }
}

final class CatalogCell: NSTableCellView {
  private var row: CollectionsPage.Row?
  private var first = false
  private var palette = StudyPalette.light
  private var picture: CGImage?
  var onPress: (() -> Void)?
  override var isFlipped: Bool { true }

  func configure(_ row: CollectionsPage.Row, first: Bool, palette: StudyPalette, thumbs: ClipThumbs) {
    self.row = row
    self.first = first
    self.palette = palette
    let id = row.entry.id
    picture = row.entry.form == .image ? thumbs.picture(id) { [weak self] image in
      guard self?.row?.entry.id == id else { return }
      self?.picture = image
      self?.needsDisplay = true
    } : nil
    needsDisplay = true
  }
  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { .button }
  override func accessibilityLabel() -> String? {
    row.map { "\($0.entry.kind), on \($0.owner.name)" + ($0.others > 0 ? " and \($0.others) more" : "") }
  }
  override func accessibilityValue() -> Any? { row?.entry.print.title }
  override func accessibilityPerformPress() -> Bool { onPress?(); return true }

  override func draw(_ dirtyRect: NSRect) {
    guard let row else { return }
    let w = bounds.width, mid = bounds.midY
    if !first { palette.sep.setFill(); NSRect(x: 11, y: 0, width: w - 22, height: 1).fill() }
    let art = NSRect(x: 11, y: mid - 16, width: 40, height: 32)
    if let picture, let context = NSGraphicsContext.current?.cgContext {
      context.saveGState()
      NSBezierPath(roundedRect: art, xRadius: 7, yRadius: 7).addClip()
      context.translateBy(x: art.midX, y: art.midY)
      context.scaleBy(x: 1, y: -1)
      let fill = max(art.width / CGFloat(picture.width), art.height / CGFloat(picture.height))
      let size = CGSize(width: CGFloat(picture.width) * fill, height: CGFloat(picture.height) * fill)
      context.interpolationQuality = .high
      context.draw(picture, in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
      context.restoreGState()
    } else {
      let kind: StudyTile.Kind = switch row.entry.print.category {
      case .links: .link
      case .code: .code
      case .files: .file
      default: .text
      }
      StudyTile.draw(kind, in: art, palette: palette, glyph: 17, radius: 7)
    }
    // The study's columns: 41 · rest · 23% · 13% · 16, with 12 pt between them.
    let inner = w - 22, owner = inner * 0.23, kind = inner * 0.13
    let chevronX = w - 11 - 16, kindX = chevronX - 12 - kind, ownerX = kindX - 12 - owner, titleX: CGFloat = 64
    func text(_ value: String, _ size: CGFloat, _ weight: CGFloat, _ color: NSColor, x: CGFloat, width: CGFloat) {
      let style = NSMutableParagraphStyle()
      style.lineBreakMode = .byTruncatingTail
      let string = NSAttributedString(string: value, attributes: [.font: NSFont.study(size, weight), .foregroundColor: color, .kern: -0.16, .paragraphStyle: style])
      let h = ceil(string.size().height)
      string.draw(in: NSRect(x: x, y: (mid - h / 2).rounded(), width: max(0, width), height: h))
    }
    text(row.entry.print.title, 14, 510, palette.ink, x: titleX, width: ownerX - 12 - titleX)
    (row.owner.tint ?? .blue).dot.setFill()
    NSBezierPath(ovalIn: NSRect(x: ownerX + 4, y: mid - 4.5, width: 9, height: 9)).fill()
    text(row.owner.name + (row.others > 0 ? " +\(row.others)" : ""), 13, 400, palette.muted, x: ownerX + 22, width: owner - 22)
    text(row.entry.kind, 13, 400, palette.muted, x: kindX, width: kind)
    StudyIcon.right.draw(in: CGRect(x: chevronX + 1, y: mid - 6.5, width: 13, height: 13), color: palette.muted)
  }
}
