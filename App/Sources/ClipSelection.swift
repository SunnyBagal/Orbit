import ClipCore
import AppKit

/// What a clip can be copied or saved as. Read from its stored types, never from its content.
enum ClipForm: Equatable, Sendable {
  case image, text, file

  init(_ item: ItemSummary) {
    self = item.panel == .images ? .image : item.representationTypes.contains(PasteboardTypes.fileURL) ? .file : .text
  }
}

/// One checked clip: enough to choose compatible actions without reading it again.
struct ClipMark: Equatable, Sendable {
  let id: ItemID
  let form: ClipForm
}

/// The checked clips, in the order they were checked. Separate from the focused clip.
struct ClipMarks: Equatable, Sendable {
  private(set) var marks: [ClipMark] = []
  private var index: Set<ItemID> = []
  /// "Select all" covered clips on pages that are not loaded. Unchecking any clip ends it.
  private(set) var coversEverything = false

  var count: Int { marks.count }
  var isEmpty: Bool { marks.isEmpty }
  var ids: [ItemID] { marks.map(\.id) }
  func contains(_ id: ItemID) -> Bool { index.contains(id) }

  mutating func toggle(_ mark: ClipMark) {
    if index.remove(mark.id) != nil {
      marks.removeAll { $0.id == mark.id }
      coversEverything = false
    } else {
      index.insert(mark.id)
      marks.append(mark)
    }
  }

  /// Checks every clip of the current view, in the order the view shows them.
  mutating func checkAll(_ all: [ClipMark]) {
    self = ClipMarks()
    for mark in all where index.insert(mark.id).inserted { marks.append(mark) }
    coversEverything = !marks.isEmpty
  }

  mutating func clear() { self = ClipMarks() }

  mutating func remove(_ ids: Set<ItemID>) {
    guard !index.isDisjoint(with: ids) else { return }
    marks.removeAll { ids.contains($0.id) }
    index.subtract(ids)
    if marks.isEmpty { coversEverything = false }
  }

  /// The footer says "Deselect all" only when nothing in the view is left unchecked.
  func coversAll(of loaded: [ItemID], hasMore: Bool) -> Bool {
    !loaded.isEmpty && loaded.allSatisfy(index.contains) && (!hasMore || coversEverything)
  }
}

/// The study's `copyable()` and `saveKind()` for whatever the actions would act on.
enum ClipSaveKind: Equatable {
  case image, text, file, archive

  init(_ forms: [ClipForm]) {
    if forms.count == 1 { self = forms[0] == .image ? .image : forms[0] == .file ? .file : .text }
    else { self = forms.allSatisfy { $0 == .text } ? .text : .archive }
  }
  var label: String {
    switch self {
    case .image: "Image"
    case .text: ".txt"
    case .file: "File"
    case .archive: "ZIP"
    }
  }
  var fileExtension: String {
    switch self {
    case .image: "png"
    case .text: "txt"
    case .file: ""
    case .archive: "zip"
    }
  }

  /// Several texts join into one copy. Several pictures, or any file among them, cannot.
  static func canCopy(_ forms: [ClipForm]) -> Bool {
    forms.count == 1 || (!forms.isEmpty && forms.allSatisfy { $0 == .text })
  }
}

/// Writes stored (uncompressed) ZIP entries straight to disk, one at a time, so a large selection
/// of images is never held in memory together.
struct ZipWriter {
  enum Failure: Error { case tooLarge, noRoom }
  private let handle: FileHandle
  private var directory = Data()
  private var offset = 0
  private var count = 0
  private var names: Set<String> = []

  init(_ handle: FileHandle) { self.handle = handle }

  private static let table: [UInt32] = (0..<256).map { n in
    (0..<8).reduce(UInt32(n)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
  }
  static func crc32(_ data: Data) -> UInt32 {
    let table = Self.table
    return data.withUnsafeBytes { bytes in
      var crc = ~UInt32(0)
      for byte in bytes { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
      return ~crc
    }
  }

  private static func fields(_ values: [(Int, Int)]) -> Data {
    var out = Data()
    for (value, size) in values { for i in 0..<size { out.append(UInt8((value >> (8 * i)) & 0xFF)) } }
    return out
  }

  /// `name` loses any path; a repeat gets a number, so no entry replaces another on extraction.
  mutating func add(_ name: String, _ data: Data) throws {
    guard data.count < 0xFFFF_FFFF, offset + data.count < 0xFFFF_0000, count < 0xFFFE else { throw Failure.tooLarge }
    let safe = name.split(whereSeparator: { "/\\:".contains($0) || $0.isNewline }).last.map(String.init) ?? "Clip"
    var unique = safe, n = 2
    while !names.insert(unique.lowercased()).inserted {
      unique = ClipBundle.numbered(safe, n)
      n += 1
    }
    let path = Data(unique.utf8)
    // Version 2.0, UTF-8 names, stored, dated 1 January 1980: a clip's dates stay in Orbit.
    let info = Self.fields([(20, 2), (0x0800, 2), (0, 2), (0, 2), (33, 2), (Int(Self.crc32(data)), 4),
                            (data.count, 4), (data.count, 4), (path.count, 2), (0, 2)])
    let head = Self.fields([(0x0403_4B50, 4)]) + info + path
    try handle.write(contentsOf: head)
    try handle.write(contentsOf: data)
    directory += Self.fields([(0x0201_4B50, 4), (20, 2)]) + info + Self.fields([(0, 2), (0, 2), (0, 2), (0, 4), (offset, 4)]) + path
    offset += head.count + data.count
    count += 1
  }

  mutating func finish() throws {
    try handle.write(contentsOf: directory)
    try handle.write(contentsOf: Self.fields([(0x0605_4B50, 4), (0, 4), (count, 2), (count, 2), (directory.count, 4), (offset, 4), (0, 2)]))
  }
}

/// Reads checked clips back from the store for a copy or an export. Runs off the main thread.
enum ClipBundle {
  static let limit = 5_000
  enum Failure: Error { case nothingLeft, tooMany, unreadableFile, noImage, sameFile }

  /// The clips that still exist, in the order they were checked.
  static func present(_ ids: [ItemID], in store: ClipStore) -> [ItemSummary] {
    ids.compactMap { try? store.summary($0) }
  }

  static func joinedText(_ items: [ItemSummary], from store: ClipStore) throws -> String {
    let texts = try store.exportableTexts(for: items.map(\.id))
    let found = items.compactMap { texts[$0.id] }
    // All or nothing: a copy that quietly left one out would look complete.
    guard !found.isEmpty, found.count == items.count else { throw Failure.nothingLeft }
    return found.joined(separator: "\n")
  }

  /// The clips' texts for a new copy, once every copy so far has been judged: while they are read, the app of the
  /// newest one can mark it as secret, and its clip goes. Nil if a clip is gone, or if the judging takes too long.
  @MainActor static func judgedText(_ ids: [ItemID], from store: ClipStore) async -> String? {
    let read = { @Sendable () -> [ItemSummary]? in
      let found = present(ids, in: store)
      return found.count == ids.count ? found : nil
    }
    let text = await Task.detached(priority: .userInitiated) { read().flatMap { try? joinedText($0, from: store) } }.value
    guard let text, await ClipboardDoor.judged() else { return nil }
    let isThere = await Task.detached(priority: .userInitiated) { read() != nil }.value
    return isThere && !ids.contains(where: store.isPendingDelete) ? text : nil
  }

  /// The regular files a file clip points to.
  static func files(of id: ItemID, in store: ClipStore) throws -> [URL] {
    let urls = try store.representations(id).filter { $0.type == PasteboardTypes.fileURL }.compactMap {
      URL(dataRepresentation: $0.data, relativeTo: nil)
    }
    guard !urls.isEmpty, urls.allSatisfy({ url in
      guard url.isFileURL, let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
      return v.isRegularFile == true && v.isSymbolicLink != true
    }) else { throw Failure.unreadableFile }
    return urls
  }

  /// Whether two locations are one file on disk: another spelling, a hard link or a linked folder.
  static func isSameFile(_ a: URL, _ b: URL) -> Bool {
    func identity(_ url: URL) -> (NSObject, NSObject)? {
      let keys: Set<URLResourceKey> = [.fileResourceIdentifierKey, .volumeIdentifierKey]
      guard let v = try? url.resolvingSymlinksInPath().resourceValues(forKeys: keys),
            let file = v.fileResourceIdentifier as? NSObject, let volume = v.volumeIdentifier as? NSObject else { return nil }
      return (file, volume)
    }
    guard let x = identity(a), let y = identity(b) else { return a.standardizedFileURL == b.standardizedFileURL }
    return x.0.isEqual(y.0) && x.1.isEqual(y.1)
  }

  /// Copies beside the destination first and replaces it only once the copy is whole, so a failure
  /// leaves the file that was there. Never replaces the source with itself.
  /// `replaces` false: a file that is there by then makes it fail.
  static func copyFile(_ source: URL, to destination: URL, replaces: Bool = true) throws {
    let files = FileManager.default, exists = replaces && files.fileExists(atPath: destination.path)
    if exists, isSameFile(source, destination) { throw Failure.sameFile }
    let unfinished = UnfinishedExport(.partial, in: destination.deletingLastPathComponent()), partial = unfinished.file
    defer { unfinished.end() }
    do {
      try files.copyItem(at: source, to: partial)
      if exists { _ = try files.replaceItemAt(destination, withItemAt: partial) }
      else { try files.moveItem(at: partial, to: destination) }
    } catch {
      try? files.removeItem(at: partial)
      throw error
    }
  }

  /// Copies files under names of their own. If one can't be copied, the copies made before it go again:
  /// the person is told that nothing was saved. One that was changed or replaced meanwhile is no longer
  /// only a copy, so it stays. Answers the last copy.
  static func copyFiles(_ sources: some Sequence<URL>, into folder: URL) throws -> URL {
    var made: [(url: URL, was: [Int]?)] = []
    do {
      for file in sources {
        let url = freshURL(in: folder, name: file.lastPathComponent)
        try copyFile(file, to: url, replaces: false)
        made.append((url, version(url)))
      }
    } catch {
      for copy in made where copy.was != nil && copy.was == version(copy.url) { try? FileManager.default.removeItem(at: copy.url) }
      throw error
    }
    return made.last?.url ?? folder
  }

  /// Which file is at a path, and as of when: another file or a change gives another answer.
  private static func version(_ url: URL) -> [Int]? {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { return nil }
    return [Int(info.st_dev), Int(truncatingIfNeeded: info.st_ino), Int(info.st_size), info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
  }

  /// A private file next to nothing else, then moved into place, so a failed export leaves no
  /// half-written archive behind and never replaces a file.
  static func writeArchive(_ items: [ItemSummary], from store: ClipStore, to destination: URL, replacing: Bool) throws {
    let files = FileManager.default
    let unfinished = UnfinishedExport(.partial, in: destination.deletingLastPathComponent()), partial = unfinished.file
    defer { unfinished.end() }
    guard files.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600]),
          let handle = try? FileHandle(forWritingTo: partial) else { throw Failure.unreadableFile }
    do {
      var zip = ZipWriter(handle)
      var images = 0, texts = 0
      for item in items {
        try Task.checkCancellation()
        try autoreleasepool {
          switch ClipForm(item) {
          case .image:
            guard let image = try store.exportableImage(for: item.id) else { throw Failure.noImage }
            images += 1
            try zip.add("Image-\(images).\(image.fileExtension)", image.data)
          case .text:
            texts += 1
            try zip.add("Text-\(texts).txt", Data(try store.exportableText(for: item.id).utf8))
          case .file:
            for url in try Self.files(of: item.id, in: store) {
              try zip.add(url.lastPathComponent, try Data(contentsOf: url, options: .mappedIfSafe))
            }
          }
        }
      }
      try zip.finish()
      try handle.close()
      if replacing, files.fileExists(atPath: destination.path) {
        _ = try files.replaceItemAt(destination, withItemAt: partial)
      } else {
        try files.moveItem(at: partial, to: destination)
      }
    } catch {
      try? handle.close()
      try? files.removeItem(at: partial)
      throw error
    }
  }

  /// One-press save from the notch, to the same folders and names as the Library's Save.
  static func save(_ ids: [ItemID], from store: ClipStore, images: URL, texts: URL) throws -> URL {
    let items = present(ids, in: store)
    guard items.count == ids.count, let first = items.first else { throw Failure.nothingLeft }
    guard items.count <= limit else { throw Failure.tooMany }
    let kind = ClipSaveKind(items.map(ClipForm.init)), pictures = items.allSatisfy { ClipForm($0) == .image }
    let folder = pictures ? images : ClipboardExporter.ownedSecureDirectory(for: texts)
    if pictures { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    else { try ClipboardExporter.prepareSecureTextDirectory(folder) }
    switch kind {
    case .image:
      guard let image = try store.exportableImage(for: first.id) else { throw Failure.noImage }
      return try ClipboardExporter.exportImage(image, into: folder, itemDate: first.lastCopiedAt)
    case .text: return try ClipboardExporter.exportSecureText(joinedText(items, from: store), into: texts, prefix: items.count == 1 ? "Soltro-Clip" : "Soltro-Selection")
    case .file: return try copyFiles(files(of: first.id, in: store), into: folder)
    case .archive:
      let url = freshURL(in: folder, name: "Soltro-Selection.zip")
      try writeArchive(items, from: store, to: url, replacing: false)
      return url
    }
  }

  /// `Orbit-Selection.zip`, then `Orbit-Selection 2.zip`…
  static func freshURL(in folder: URL, name: String) -> URL {
    var url = folder.appendingPathComponent(name), n = 2
    while FileManager.default.fileExists(atPath: url.path) {
      url = folder.appendingPathComponent(numbered(name, n))
      n += 1
    }
    return url
  }

  /// `note 2.txt` for `note.txt`. "Dr. Smith letter" has no ending, so the number goes after all of it.
  /// A disk takes 255 UTF-16 units, so a long name gives up its last letters for the number.
  static func numbered(_ name: String, _ n: Int) -> String {
    let ext = (name as NSString).pathExtension, ending = " \(n)" + (ext.isEmpty ? "" : "." + ext)
    var stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
    while !stem.isEmpty, stem.utf16.count + ending.utf16.count > 255 { stem.removeLast() }
    return stem + ending
  }
}

/// The Clipboard list's sort menu. The store pages newest first; the others sort identifiers once.
enum ClipOrder: String, CaseIterable, Sendable {
  case recent = "Recent", frequency = "Most copied", app = "App", category = "Category"

  struct Entry: Sendable {
    let id: ItemID
    let form: ClipForm
    let copies: Int
    let last: Date
    let app: String
    let category: String
  }

  /// Every clip of a filtered view, newest first, as small records without their text.
  static func index(_ filter: LibraryFilter, in store: ClipStore) throws -> [Entry] {
    var entries: [Entry] = [], cursor: PageCursor?
    repeat {
      try Task.checkCancellation()
      let page = try store.libraryPage(filter: filter, after: cursor, limit: 200)
      entries += page.items.map {
        Entry(id: $0.id, form: ClipForm($0), copies: $0.numberOfCopies, last: $0.lastCopiedAt,
              app: $0.sourceApp ?? "", category: LibraryCategory.classify($0).displayName)
      }
      cursor = page.next
    } while cursor != nil
    return entries
  }
}

extension [ClipOrder.Entry] {
  /// Ties always fall back to the newest copy, like the study's `compareClips`.
  func ordered(by order: ClipOrder, names: [String: String] = [:]) -> [ClipOrder.Entry] {
    func name(_ e: ClipOrder.Entry) -> String {
      order == .category ? e.category : names[e.app] ?? e.app.split(separator: ".").last.map(String.init) ?? "Unknown"
    }
    switch order {
    case .recent: return self
    case .frequency: return sorted { ($0.copies, $0.last) > ($1.copies, $1.last) }
    case .app, .category:
      return map { (name($0), $0) }.sorted { a, b in
        let c = a.0.localizedCaseInsensitiveCompare(b.0)
        return c == .orderedSame ? a.1.last > b.1.last : c == .orderedAscending
      }.map(\.1)
    }
  }
}

@MainActor
extension LibraryViewModel {
  private var clips: ClipStore { storeForIdleRelease }

  /// What every action applies to: the checked clips, or the focused one when none is checked.
  var picked: [ClipMark] {
    marks.isEmpty ? selectedItem.map { [ClipMark(id: $0.id, form: ClipForm($0))] } ?? [] : marks.marks
  }
  /// Select all can check more clips than Copy, Save and Delete take at once.
  var overLimit: Bool { marks.count > ClipBundle.limit }
  var allMarked: Bool { marks.coversAll(of: items.map(\.id), hasMore: hasMorePages) }

  /// A checkbox toggles one clip and focuses it. Other checks stay.
  func toggleMark(_ item: ItemSummary) {
    guard containsItem(item.id), showsCurrentView else { return }
    focusWanted = nil // this clip was chosen instead
    markAllTask?.cancel()
    if marks.isEmpty { selectionNotice = nil } // a fresh choice, not what was left of the old one
    selectItem(item)
    marks.toggle(ClipMark(id: item.id, form: ClipForm(item)))
  }

  /// Select all reaches every clip of the view, loaded or not.
  func toggleMarkAll() {
    guard showsCurrentView else { return }
    markAllTask?.cancel()
    selectionNotice = nil
    guard !allMarked else { marks.clear(); return }
    guard hasMorePages else {
      marks.checkAll(items.map { ClipMark(id: $0.id, form: ClipForm($0)) })
      return
    }
    let store = clips, filter = LibraryFilter(scope: scope, query: query), token = viewToken
    let order = clipOrder, names = appInfos.mapValues(\.name)
    let shelf = workspaceIDs, form = shelfForm, search = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let work = Task.detached(priority: .userInitiated) { () -> [ClipMark]? in
      guard let shelf else {
        return try? ClipOrder.index(filter, in: store).ordered(by: order, names: names).map { ClipMark(id: $0.id, form: $0.form) }
      }
      var found: [ClipMark] = []
      for id in shelf {
        guard !Task.isCancelled else { return nil }
        guard let item = try? store.summary(ItemID(id)), form == nil || ClipForm(item) == form,
              search.isEmpty || item.title.localizedCaseInsensitiveContains(search) else { continue }
        found.append(ClipMark(id: item.id, form: ClipForm(item)))
      }
      return found
    }
    markAllTask = Task { [weak self] in
      let all = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
      guard !Task.isCancelled, let self, viewToken == token else { return }
      guard let all else { return showBanner("Couldn’t select every clip. Try again.", revealURL: nil, isError: true) }
      marks.checkAll(all)
    }
  }

  /// Retention, a clear or another window can remove a checked clip without naming it. An unpin, or a copy in
  /// another app, can take it out of the list it was checked in: nobody sees that check any more.
  func dropMissingMarks() {
    if tool == .shelves, let ids = workspaceIDs { dropMarks(Set(marks.ids).subtracting(ids.map(ItemID.init)), from: "on this shelf") }
    guard !marks.isEmpty else { return }
    let ids = marks.ids, store = clips, token = viewToken, scope = workspaceIDs == nil ? scope : .all
    Task { [weak self] in
      let (missing, left) = await Task.detached(priority: .utility) { () -> (Set<ItemID>, Set<ItemID>) in
        var missing: Set<ItemID> = [], left: Set<ItemID> = []
        for id in ids {
          do {
            let item = try store.summary(id)
            switch scope {
            case .pinned where !item.isPinned: left.insert(id)
            case .app(let app) where item.sourceApp != app: left.insert(id)
            default: break
            }
          } catch ClipCoreError.unknownItem { missing.insert(id) } catch {}
        }
        return (missing, left)
      }.value
      guard let self else { return }
      dropMarks(missing, from: "in history")
      if viewToken == token { dropMarks(left, from: "in this list") }
    }
  }

  /// Unchecks clips the person did not uncheck, and holds the next action until that has been said.
  func dropMarks(_ ids: Set<ItemID>, from place: String) {
    let before = marks.count
    marks.remove(ids)
    let gone = before - marks.count
    guard gone > 0 else { return }
    holdActions("\(gone) selected \(gone == 1 ? "clip is" : "clips are") no longer \(place). Check the selection and try again.")
  }

  func holdActions(_ notice: String) {
    selectionNotice = notice
    // An undo on offer keeps its place. The next action says this instead.
    if !canUndoDelete { showBanner(notice, revealURL: nil, isError: true) }
  }

  /// The selection shrank by itself since the last action or fresh choice: say so again and do nothing this once.
  func refusesChangedSelection() -> Bool {
    guard let notice = selectionNotice else { return false }
    selectionNotice = nil
    showBanner(notice, revealURL: nil, isError: true)
    return true
  }

  /// Reads the checked clips back. Any that are gone are unchecked and said so, never skipped quietly.
  /// `wanted` is taken at the press: the selection can change while this reads.
  private func resolve(_ wanted: [ItemID]) async -> [ItemSummary]? {
    let store = clips
    guard !wanted.isEmpty else { return nil }
    guard wanted.count <= ClipBundle.limit else {
      showBanner("Choose up to \(ClipBundle.limit.formatted(.number)) clips at a time.", revealURL: nil, isError: true)
      return nil
    }
    let found = await Task.detached(priority: .userInitiated) { ClipBundle.present(wanted, in: store) }.value
    guard found.count == wanted.count else {
      selectionNotice = nil // said here
      marks.remove(Set(wanted).subtracting(found.map(\.id)))
      let gone = wanted.count - found.count
      showBanner("\(gone) selected \(gone == 1 ? "clip is" : "clips are") no longer in history. Check the selection and try again.",
                 revealURL: nil, isError: true)
      return nil
    }
    return found
  }

  func copyPicked(onCopied: (@MainActor () -> Void)? = nil) {
    if refusesChangedSelection() { return }
    if marks.isEmpty {
      if let item = selectedItem { copy(item, onCopied: onCopied) }
      return
    }
    let wanted = picked
    guard ClipSaveKind.canCopy(wanted.map(\.form)) else {
      showBanner("Copy takes one image or any number of texts. Use Save for this selection.", revealURL: nil, isError: true)
      return
    }
    // Taken at the press, for one clip too: anything copied while the clips are read is newer and wins.
    let write = onCopyText()
    Task { [weak self] in
      guard let self, let found = await resolve(wanted.map(\.id)) else { return }
      guard wanted.count > 1 else {
        // Asked with no text the writer writes nothing; it only says whether something newer came first.
        if write(nil) == .superseded { return }
        // It may be past the loaded rows: it is checked and it exists, which is enough.
        return copy(found[0], listed: true, onCopied: onCopied)
      }
      switch write(await ClipBundle.judgedText(found.map(\.id), from: clips)) {
      case .superseded: return // something newer was copied meanwhile: it stays, and nothing is claimed
      case .failed: return showBanner("Couldn’t copy this selection.", revealURL: nil, isError: true)
      case .copied: break
      }
      if let onCopied { onCopied() }
      else { showBanner("Copied \(found.count) clips", revealURL: nil, isError: false, hold: 1.6) }
    }
  }

  /// Pictures go to the images folder. Anything that carries text goes to the private one.
  var savesToImageFolder: Bool { picked.allSatisfy { $0.form == .image } }
  var saveFolder: URL { saveFolder(images: savesToImageFolder) }
  private func saveFolder(images: Bool) -> URL {
    images ? settings.resolvedImageExportDirectory
      : ClipboardExporter.ownedSecureDirectory(for: settings.resolvedSecureTextExportDirectory)
  }

  /// Saves every picked clip: one file for one clip or for texts, an archive for a mix.
  @discardableResult
  func savePicked(choosing: Bool = false) async -> URL? {
    if refusesChangedSelection() { return nil }
    // Everything that decides where this goes is read now, from the clips that go there.
    let wanted = picked, kind = ClipSaveKind(wanted.map(\.form)), images = wanted.allSatisfy { $0.form == .image }
    let folder = saveFolder(images: images), privateRoot = settings.resolvedSecureTextExportDirectory
    let imageRoot = settings.resolvedImageExportDirectory
    guard let found = await resolve(wanted.map(\.id)), let first = found.first else { return nil }
    if found.count == 1, kind == .image || kind == .text {
      guard choosing else { return kind == .image ? await saveImageToFolder(first, into: imageRoot) : await saveTextToSecureFolder(first, into: privateRoot) }
      if kind == .image { saveImageAs(first) } else { saveTextAs(first) }
      return nil
    }
    let store = clips
    if kind == .file { return await saveFiles(of: first, choosing: choosing, into: folder) }
    var destination: URL?
    if choosing {
      guard let chosen = askDestination("Soltro-Selection." + kind.fileExtension, folder) else { return nil }
      destination = chosen
    }
    let target = destination
    let result = await Task.detached(priority: .userInitiated) { () -> URL? in
      do {
        if target == nil {
          if images { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
          else { try ClipboardExporter.prepareSecureTextDirectory(folder) }
        }
        // Orbit names this one itself and never replaces a file, even when two saves meet.
        if kind == .text, target == nil {
          return try ClipboardExporter.exportSecureText(ClipBundle.joinedText(found, from: store), into: privateRoot, prefix: "Soltro-Selection")
        }
        let url = target ?? ClipBundle.freshURL(in: folder, name: "Soltro-Selection." + kind.fileExtension)
        if kind == .text { try ClipboardExporter.exportSecureText(ClipBundle.joinedText(found, from: store), to: url) }
        else { try ClipBundle.writeArchive(found, from: store, to: url, replacing: target != nil) }
        return url
      } catch { return nil }
    }.value
    guard let result else {
      showBanner("Couldn’t save this selection. Try another folder.", revealURL: nil, isError: true)
      return nil
    }
    showBanner("Saved \(found.count) clips (\(result.lastPathComponent))", revealURL: result, isError: false)
    return result
  }

  private func saveFiles(of item: ItemSummary, choosing: Bool, into folder: URL) async -> URL? {
    let store = clips
    let files = await Task.detached(priority: .userInitiated) { try? ClipBundle.files(of: item.id, in: store) }.value
    guard let files else {
      showBanner("That file was moved or deleted.", revealURL: nil, isError: true)
      return nil
    }
    var target: URL?
    if choosing {
      guard files.count == 1 else {
        showBanner("Use Save for a clip with several files.", revealURL: nil, isError: true)
        return nil
      }
      guard let chosen = askDestination(files[0].lastPathComponent, folder) else { return nil }
      target = chosen
    }
    let chosen = target
    let saved = await Task.detached(priority: .userInitiated) { () -> URL? in
      do {
        guard let chosen else {
          try ClipboardExporter.prepareSecureTextDirectory(folder)
          return try ClipBundle.copyFiles(files, into: folder)
        }
        try ClipBundle.copyFile(files[0], to: chosen) // the save panel already asked about replacing
        return chosen
      } catch { return nil }
    }.value
    showBanner(saved == nil ? "Couldn’t copy the file. Try another folder." : "Saved a copy", revealURL: saved, isError: saved == nil)
    return saved
  }

  /// Return, ⌘C and ⌘⌫ in the list. With nothing checked they reach the focused row, and straight after a
  /// search is typed that row still belongs to the earlier results: the key does nothing until the rows
  /// the search asked for are on screen (then the first of them is focused).
  private var keysReachFocus: Bool { !stillLooking() && (!marks.isEmpty || showsCurrentView) }
  func copyPickedByKey() { if keysReachFocus { copyPicked() } }
  func deletePickedByKey() { if keysReachFocus { deletePicked() } }
  func toggleMarkByKey() { if !stillLooking(), let item = selectedItem { toggleMark(item) } }

  /// While the list looks for the clip it was opened on, the focused row is only the first one that was read.
  /// No key acts on it, and the page says so.
  private func stillLooking() -> Bool {
    guard focusWanted != nil else { return false }
    notYet("Still looking for that clip. Try again in a moment.")
    return true
  }

  /// An undo on offer keeps its place.
  private func notYet(_ notice: String) {
    if canUndoDelete { NSSound.beep() } else { showBanner(notice, revealURL: nil, isError: false) }
  }

  func deletePicked() {
    if refusesChangedSelection() { return }
    // Another one now would end the first delete, and Undo with it. The checks stay for the next try.
    guard !readsForDelete else { return notYet("Still deleting. Try again in a moment.") }
    guard !marks.isEmpty else {
      if let item = selectedItem { delete(item) }
      return
    }
    readsForDelete = true
    let wanted = marks.ids
    Task { [weak self] in
      let found = await self?.resolve(wanted)
      guard let self else { return }
      readsForDelete = false
      if let found { delete(found) }
    }
  }

  func addPicked(to shelf: UUID) {
    if refusesChangedSelection() { return }
    let ids = picked.map(\.id.rawValue), hub = OrbitWorkspace.shared
    guard !ids.isEmpty, let before = hub.data.shelves.first(where: { $0.id == shelf }) else { return }
    let new = ids.filter { !before.ids.contains($0) }.count
    hub.update { record in for id in ids { record.add(id, to: shelf) } }
    showBanner(new == 0 ? "Already on \(before.name)" : "Added \(new == 1 ? "1 clip" : "\(new) clips") to \(before.name)",
               revealURL: nil, isError: false, hold: 1.6)
  }

  /// The checked clips join the end of the queue in the order they were checked, all or none.
  func queuePicked() {
    if refusesChangedSelection() { return }
    let wanted = picked.map(\.id)
    Task { [weak self] in
      guard let self, let found = await resolve(wanted) else { return }
      let new = OrbitWorkspace.shared.addToQueue(found.map(\.id.rawValue))
      showBanner(new == 0 ? "Already in the queue" : "Added \(new == 1 ? "1 clip" : "\(new) clips") to the queue",
                 revealURL: nil, isError: false, hold: 1.6)
    }
  }

  func removePickedFromShelf() {
    if refusesChangedSelection() { return }
    let ids = Set(picked.map(\.id.rawValue)), hub = OrbitWorkspace.shared
    guard tool == .shelves, let shelf = hub.data.current?.id, !ids.isEmpty else { return }
    resetMarks()
    hub.update { record in
      if let i = record.shelves.firstIndex(where: { $0.id == shelf }) { record.shelves[i].ids.removeAll { ids.contains($0) } }
    }
  }
}
