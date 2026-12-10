import AppKit
import ClipCore
import ImageIO
import QuartzCore
import UniformTypeIdentifiers

/// Top-level section displayed in the Orbit Library window.
enum LibrarySection: Equatable {
  case library
  case settings
}

/// Shared minimal orbital dark palette used by both the Library window and embedded Settings.
enum LibraryPalette {
  static let sidebar = NSColor(srgbRed: 0.043, green: 0.047, blue: 0.066, alpha: 1)
  static let canvas = NSColor(srgbRed: 0.055, green: 0.060, blue: 0.082, alpha: 1)
  static let card = NSColor(srgbRed: 0.082, green: 0.089, blue: 0.120, alpha: 1)
  static let cardElevated = NSColor(srgbRed: 0.108, green: 0.117, blue: 0.156, alpha: 1)
  static let floatingPill = NSColor(srgbRed: 0.075, green: 0.082, blue: 0.114, alpha: 0.96)
  static let border = NSColor(srgbRed: 0.68, green: 0.74, blue: 0.96, alpha: 0.11)
  static let borderStrong = NSColor(srgbRed: 0.68, green: 0.74, blue: 0.96, alpha: 0.22)
  static let subtleText = NSColor(srgbRed: 0.80, green: 0.84, blue: 0.95, alpha: 0.62)
  static let mutedText = NSColor(srgbRed: 0.74, green: 0.79, blue: 0.92, alpha: 0.44)
  static let selectedFill = NSColor(srgbRed: 0.56, green: 0.66, blue: 1.0, alpha: 0.15)
  static let selectedBorder = NSColor(srgbRed: 0.64, green: 0.74, blue: 1.0, alpha: 0.34)
  static let hoverFill = NSColor(srgbRed: 0.66, green: 0.74, blue: 1.0, alpha: 0.065)
  static let accent = NSColor(srgbRed: 0.66, green: 0.76, blue: 1.0, alpha: 1)
  static let ringViolet = NSColor(srgbRed: 0.75, green: 0.66, blue: 0.98, alpha: 1)
  static let darkInk = NSColor(srgbRed: 0.05, green: 0.06, blue: 0.09, alpha: 1)
}

/// Full-window Orbit Library built in pure AppKit + `CALayer` (zero SwiftUI / AttributeGraph
/// overhead, zero full-window CPU bitmap backings, and `CALayer.contents = cgImage` so
/// CoreGraphics RIP never retains multi-MB copies after the window closes).
///
/// The entire window, view controller, view model, and bounded caches are destroyed in
/// `windowWillClose` so Orbit keeps its low idle footprint when closed.
@MainActor
final class LibraryWindow: NSObject, NSWindowDelegate {
  static let minimumContentSize = NSSize(width: 1020, height: 640)
  static let targetContentSize = NSSize(width: 1340, height: 820)

  private var window: NSWindow?
  private var model: LibraryViewModel?
  private var viewController: OrbitLibraryViewController?

  var isOpen: Bool { window?.isVisible == true }
  var activeWindow: NSWindow? { window }
  var activeModel: LibraryViewModel? { model }
  /// The preview text scroll view (probes verify layout-loop guards).
  var previewTextScrollView: NSScrollView? { viewController?.previewTextScrollView }

  func show(
    store: ClipStore,
    settings: AppSettings,
    section: LibrarySection = .library,
    onCopy: @escaping (ItemID, Bool) -> Void,
    onStoreMutated: @escaping () -> Void,
    onOpenSettings: @escaping () -> Void = {}
  ) {
    if window == nil {
      let viewModel = LibraryViewModel(
        store: store,
        settings: settings,
        initialSection: section,
        onCopy: onCopy,
        onStoreMutated: onStoreMutated,
        onOpenSettings: onOpenSettings
      )
      let vc = OrbitLibraryViewController(model: viewModel)
      let initialSize = Self.defaultWindowSize()
      let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: initialSize),
        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
        backing: .buffered,
        defer: false
      )
      window.title = "Orbit"
      window.titleVisibility = .hidden
      window.titlebarAppearsTransparent = true
      window.appearance = NSAppearance(named: .darkAqua)
      window.backgroundColor = LibraryPalette.canvas
      window.contentMinSize = Self.minimumContentSize
      window.isReleasedWhenClosed = false
      window.delegate = self
      window.contentViewController = vc
      window.setContentSize(initialSize)
      window.center()

      self.model = viewModel
      self.viewController = vc
      self.window = window
      if section == .settings {
        viewModel.openSettingsSection()
      }
      viewModel.reloadAll()
    } else {
      if section == .settings {
        model?.openSettingsSection()
      } else {
        model?.selectSection(.library)
        model?.reloadAll()
      }
    }
    NSApp.activate()
    window?.makeKeyAndOrderFront(nil)
  }

  func refreshIfOpen() {
    guard window != nil else { return }
    model?.scheduleRefresh()
  }

  func close() {
    window?.close()
  }

  func windowWillClose(_ notification: Notification) {
    viewController?.teardown()
    model?.teardown()
    window?.contentViewController = nil
    window?.contentView = nil
    viewController = nil
    model = nil
    window = nil
  }

  static func defaultWindowSize(for visibleFrame: NSRect? = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame) -> NSSize {
    guard let visible = visibleFrame, visible.width > 0, visible.height > 0 else {
      return targetContentSize
    }
    let width = min(targetContentSize.width, max(minimumContentSize.width, floor(visible.width - 80)))
    let height = min(targetContentSize.height, max(minimumContentSize.height, floor(visible.height - 80)))
    return NSSize(width: width, height: height)
  }
}

// MARK: - View Model

@MainActor
final class LibraryViewModel {
  struct AppBadgeInfo: Sendable {
    let name: String
    /// Standalone 32×32 px (16 pt @2x) bitmap so IconServices multi-res images are never retained.
    let icon: CGImage?
  }

  struct StatusBanner: Equatable {
    let message: String
    let revealURL: URL?
    let isError: Bool
  }

  struct DayGroup {
    let id: String
    let title: String
    let items: [ItemSummary]
  }

  enum ChangeKind {
    case layout
    case feed
    case preview
    case sidebar
    case banner
    case thumbnail(ItemID)
  }

  private let store: ClipStore
  let settings: AppSettings
  private let onCopy: (ItemID, Bool) -> Void
  private let onStoreMutated: () -> Void
  let onOpenSettings: () -> Void

  var onChange: ((ChangeKind) -> Void)?

  var activeSection: LibrarySection {
    didSet { if activeSection != oldValue { onChange?(.layout) } }
  }
  var scope: LibraryScope = .all
  var query = ""
  var items: [ItemSummary] = []
  var nextCursor: PageCursor?
  var stats: LibraryStats?
  var selectedID: ItemID?
  var selectedTextPreview: String?
  var selectedImagePreview: CGImage?
  var isLoadingPage = false
  var isLoadingMore = false
  var isLoadingDetail = false
  var statusBanner: StatusBanner?
  var appInfos: [String: AppBadgeInfo] = [:]

  private let thumbnailCache: NSCache<NSString, CGImage> = {
    let cache = NSCache<NSString, CGImage>()
    cache.countLimit = 48
    cache.totalCostLimit = 4 * 1_024 * 1_024
    return cache
  }()
  private let textPreviewCache: NSCache<NSString, NSString> = {
    let cache = NSCache<NSString, NSString>()
    cache.countLimit = 24
    return cache
  }()
  private let imagePreviewCache: NSCache<NSString, CGImage> = {
    let cache = NSCache<NSString, CGImage>()
    cache.countLimit = 6
    cache.totalCostLimit = 6 * 1_024 * 1_024
    return cache
  }()
  private var thumbnailTasks: [ItemID: Task<Void, Never>] = [:]

  private var pageTask: Task<Void, Never>?
  private var statsTask: Task<Void, Never>?
  private var refreshTask: Task<Void, Never>?
  private var detailTask: Task<Void, Never>?
  private var hoverDebounceTask: Task<Void, Never>?
  private var searchDebounceTask: Task<Void, Never>?
  private var appLookupTask: Task<Void, Never>?
  private var bannerTask: Task<Void, Never>?

  init(
    store: ClipStore,
    settings: AppSettings,
    initialSection: LibrarySection = .library,
    onCopy: @escaping (ItemID, Bool) -> Void,
    onStoreMutated: @escaping () -> Void,
    onOpenSettings: @escaping () -> Void
  ) {
    self.store = store
    self.settings = settings
    self.activeSection = initialSection
    self.onCopy = onCopy
    self.onStoreMutated = onStoreMutated
    self.onOpenSettings = onOpenSettings
  }

  var selectedItem: ItemSummary? {
    guard let selectedID else { return nil }
    return items.first { $0.id == selectedID }
  }

  var groupedItems: [DayGroup] {
    let calendar = Calendar.current
    let now = Date()
    let startOfToday = calendar.startOfDay(for: now)
    let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday.addingTimeInterval(-86_400)
    let startOfWeek = calendar.date(byAdding: .day, value: -7, to: startOfToday) ?? startOfToday.addingTimeInterval(-7 * 86_400)

    var today: [ItemSummary] = []
    var yesterday: [ItemSummary] = []
    var thisWeek: [ItemSummary] = []
    var older: [ItemSummary] = []

    for item in items {
      if item.lastCopiedAt >= startOfToday {
        today.append(item)
      } else if item.lastCopiedAt >= startOfYesterday {
        yesterday.append(item)
      } else if item.lastCopiedAt >= startOfWeek {
        thisWeek.append(item)
      } else {
        older.append(item)
      }
    }

    var result: [DayGroup] = []
    if !today.isEmpty { result.append(DayGroup(id: "today", title: "TODAY", items: today)) }
    if !yesterday.isEmpty { result.append(DayGroup(id: "yesterday", title: "YESTERDAY", items: yesterday)) }
    if !thisWeek.isEmpty { result.append(DayGroup(id: "week", title: "THIS WEEK", items: thisWeek)) }
    if !older.isEmpty { result.append(DayGroup(id: "older", title: "OLDER", items: older)) }
    return result
  }

  var scopeHeading: String {
    switch scope {
    case .all: "All Clipboard History"
    case .texts: "Saved Texts"
    case .images: "Saved Images"
    case .pinned: "Pinned Clips"
    case .category(let cat): cat.displayName
    case .app(let bundleID): appDisplayName(for: bundleID)
    }
  }

  func reloadAll() {
    loadStats()
    loadFirstPage()
  }

  func selectSection(_ section: LibrarySection) {
    activeSection = section
  }

  /// A capture, eviction or clear while the window is open. Coalesced, so a burst of copies
  /// reloads once instead of re-running the stats scan and the page query per copy, and the
  /// reload keeps as many rows as were loaded, so the list doesn't snap back to the first page.
  func scheduleRefresh() {
    refreshTask?.cancel()
    refreshTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(300))
      guard !Task.isCancelled, let self else { return }
      loadStats()
      loadFirstPage(keepingLoadedCount: true)
    }
  }

  func openSettingsSection() {
    settings.refreshRuleStatuses()
    settings.refreshLoginPreference()
    activeSection = .settings
  }

  func selectScope(_ newScope: LibraryScope) {
    let switchingFromSettings = activeSection != .library
    activeSection = .library
    guard newScope != scope || switchingFromSettings else { return }
    if newScope != scope {
      scope = newScope
      hoverDebounceTask?.cancel()
      detailTask?.cancel()
      selectedID = nil
      selectedTextPreview = nil
      selectedImagePreview = nil
      onChange?(.sidebar)
      onChange?(.preview)
      loadFirstPage()
    }
  }

  func updateQuery(_ newQuery: String) {
    query = newQuery
    searchDebounceTask?.cancel()
    searchDebounceTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(120))
      guard !Task.isCancelled else { return }
      self?.loadFirstPage()
    }
  }

  func loadFirstPage(keepingLoadedCount: Bool = false) {
    pageTask?.cancel()
    isLoadingPage = true
    isLoadingMore = false
    onChange?(.feed)
    let filter = LibraryFilter(scope: scope, query: query)
    let store = self.store
    // libraryPage clamps to 200 rows; beyond that the reload keeps the first 200.
    let limit = keepingLoadedCount ? min(max(50, items.count), 200) : 50
    pageTask = Task { [weak self] in
      let loaded: LibraryPage? = await Task.detached(priority: .userInitiated) {
        try? store.libraryPage(filter: filter, after: nil, limit: limit)
      }.value
      guard !Task.isCancelled, let self else { return }
      isLoadingPage = false
      if let loaded {
        items = loaded.items
        nextCursor = loaded.next
        resolveApps(for: loaded.items.compactMap(\.sourceApp))
        if let selectedID, !items.contains(where: { $0.id == selectedID }) {
          self.selectedID = nil
          selectedTextPreview = nil
          selectedImagePreview = nil
        }
        onChange?(.feed)
        if selectedID == nil, let first = loaded.items.first {
          selectItem(first)
        } else {
          onChange?(.preview)
        }
      } else {
        onChange?(.feed)
      }
    }
  }

  func loadMore() {
    guard !isLoadingPage, !isLoadingMore, let cursor = nextCursor else { return }
    isLoadingMore = true
    onChange?(.feed)
    let filter = LibraryFilter(scope: scope, query: query)
    let store = self.store
    pageTask = Task { [weak self] in
      let loaded: LibraryPage? = await Task.detached(priority: .userInitiated) {
        try? store.libraryPage(filter: filter, after: cursor, limit: 50)
      }.value
      guard !Task.isCancelled, let self else { return }
      isLoadingMore = false
      if let loaded {
        let existing = Set(items.map(\.id))
        let appended = loaded.items.filter { !existing.contains($0.id) }
        items.append(contentsOf: appended)
        nextCursor = loaded.next
        resolveApps(for: appended.compactMap(\.sourceApp))
      }
      onChange?(.feed)
    }
  }

  func loadStats() {
    statsTask?.cancel()
    let store = self.store
    statsTask = Task { [weak self] in
      let loaded: LibraryStats? = await Task.detached(priority: .utility) {
        try? store.libraryStats()
      }.value
      guard !Task.isCancelled, let self, let loaded else { return }
      stats = loaded
      resolveApps(for: loaded.topApps.map(\.bundleID))
      onChange?(.sidebar)
    }
  }

  /// Smooth hover-to-preview: switches instantly on bounded-cache hit (0 ms) and debounces
  /// cache misses by 45 ms. On a cache miss, `selectedID` and the preview body stay on the
  /// previous item until the fetched preview is ready, then swap atomically so header, body,
  /// and export actions never refer to different clips.
  func hoverItem(_ item: ItemSummary) {
    guard selectedID != item.id else { return }
    hoverDebounceTask?.cancel()
    if applyCachedPreview(for: item) {
      detailTask?.cancel()
      isLoadingDetail = false
      onChange?(.preview)
      return
    }
    hoverDebounceTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(45))
      guard !Task.isCancelled else { return }
      self?.loadPreview(for: item, atomicSwapOnLoad: true)
    }
  }

  func selectItem(_ item: ItemSummary?) {
    hoverDebounceTask?.cancel()
    detailTask?.cancel()
    guard let item else {
      selectedID = nil
      selectedTextPreview = nil
      selectedImagePreview = nil
      isLoadingDetail = false
      onChange?(.preview)
      return
    }
    if applyCachedPreview(for: item) {
      isLoadingDetail = false
      onChange?(.preview)
      return
    }
    loadPreview(for: item, atomicSwapOnLoad: false)
  }

  private func applyCachedPreview(for item: ItemSummary) -> Bool {
    let key = item.id.rawValue as NSString
    if item.panel == .images {
      if let cached = imagePreviewCache.object(forKey: key) {
        selectedID = item.id
        selectedTextPreview = nil
        selectedImagePreview = cached
        return true
      }
    } else if let cached = textPreviewCache.object(forKey: key) {
      selectedID = item.id
      selectedImagePreview = nil
      selectedTextPreview = cached as String
      return true
    }
    return false
  }

  private func loadPreview(for item: ItemSummary, atomicSwapOnLoad: Bool) {
    detailTask?.cancel()
    if !atomicSwapOnLoad {
      selectedID = item.id
      selectedTextPreview = nil
      selectedImagePreview = nil
      isLoadingDetail = true
      onChange?(.preview)
    }
    let store = self.store
    let id = item.id
    let key = id.rawValue as NSString
    let isImage = item.panel == .images
    detailTask = Task { [weak self] in
      if isImage {
        let cgImage: CGImage? = await Task.detached(priority: .userInitiated) {
          // Decode from the payload file: the multi-MB original is never loaded into memory.
          guard let source = try? store.previewSource(id) else { return nil }
          if let url = source.imageURL { return Self.downsampleImage(at: url, maxPixelSize: 1_200) }
          return source.imageData.flatMap { Self.downsampleImage($0, maxPixelSize: 1_200) }
        }.value
        guard !Task.isCancelled, let self else { return }
        if !atomicSwapOnLoad, self.selectedID != id { return }
        isLoadingDetail = false
        selectedID = id
        selectedTextPreview = nil
        if let cgImage {
          imagePreviewCache.setObject(cgImage, forKey: key, cost: cgImage.width * cgImage.height * 4)
          selectedImagePreview = cgImage
        } else {
          selectedImagePreview = nil
        }
        onChange?(.preview)
      } else {
        let fallbackTitle = item.title
        let resolved: String = await Task.detached(priority: .userInitiated) {
          autoreleasepool {
            guard let source = try? store.previewSource(id) else { return fallbackTitle }
            return TextExtraction.previewText(
              from: source.textRepresentations, fallbackTitle: fallbackTitle, limit: 32_768)
          }
        }.value
        guard !Task.isCancelled, let self else { return }
        if !atomicSwapOnLoad, self.selectedID != id { return }
        isLoadingDetail = false
        selectedID = id
        selectedImagePreview = nil
        textPreviewCache.setObject(resolved as NSString, forKey: key)
        selectedTextPreview = resolved
        onChange?(.preview)
      }
    }
  }

  func thumbnail(for item: ItemSummary) -> CGImage? {
    guard item.panel == .images else { return nil }
    let key = item.id.rawValue as NSString
    if let cached = thumbnailCache.object(forKey: key) { return cached }
    if thumbnailTasks[item.id] == nil {
      let id = item.id
      let store = self.store
      thumbnailTasks[id] = Task { [weak self] in
        let image: CGImage? = await Task.detached(priority: .utility) {
          guard let url = try? store.thumbnailURL(id) else { return nil }
          return Self.decodeRowThumbnail(at: url, maxPixelSize: 160)
        }.value
        guard !Task.isCancelled, let self else { return }
        thumbnailTasks.removeValue(forKey: id)
        if let image {
          thumbnailCache.setObject(image, forKey: key, cost: image.width * image.height * 4)
          onChange?(.thumbnail(id))
        }
      }
    }
    return nil
  }

  func copy(_ item: ItemSummary, plainText: Bool = false) {
    onCopy(item.id, plainText)
    showBanner(plainText ? "Copied as plain text" : "Copied to clipboard", revealURL: nil, isError: false)
  }

  func togglePin(_ item: ItemSummary) {
    let store = self.store
    let id = item.id
    let currentlyPinned = item.isPinned
    Task { [weak self] in
      let ok = await Task.detached(priority: .userInitiated) {
        do {
          if currentlyPinned { try store.unpin(id) } else { try store.pin(id) }
          return true
        } catch {
          return false
        }
      }.value
      guard let self else { return }
      if ok {
        onStoreMutated()
        reloadAll()
        showBanner(currentlyPinned ? "Unpinned clip" : "Pinned clip", revealURL: nil, isError: false)
      } else {
        showBanner("Couldn't update pin state", revealURL: nil, isError: true)
      }
    }
  }

  func delete(_ item: ItemSummary) {
    let store = self.store
    let id = item.id
    let key = id.rawValue as NSString
    Task { [weak self] in
      let ok = await Task.detached(priority: .userInitiated) {
        (try? store.delete(id)) != nil
      }.value
      guard let self else { return }
      if ok {
        textPreviewCache.removeObject(forKey: key)
        imagePreviewCache.removeObject(forKey: key)
        thumbnailCache.removeObject(forKey: key)
        if selectedID == id { selectItem(nil) }
        onStoreMutated()
        reloadAll()
        showBanner("Deleted clip", revealURL: nil, isError: false)
      } else {
        showBanner("Couldn't delete clip", revealURL: nil, isError: true)
      }
    }
  }

  /// One-click save to the configured secure `.txt` folder (`0700` Orbit subfolder, non-indexed, `0600` file).
  @discardableResult
  func saveTextToSecureFolder(_ item: ItemSummary) async -> URL? {
    let directory = settings.resolvedSecureTextExportDirectory
    let store = self.store
    let id = item.id
    let date = item.lastCopiedAt
    let result: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
      do {
        let text = try store.exportableText(for: id)
        let url = try ClipboardExporter.exportSecureText(text, into: directory, itemDate: date)
        return .success(url)
      } catch {
        return .failure(error)
      }
    }.value
    switch result {
    case .success(let url):
      showBanner("Saved secure .txt (\(url.lastPathComponent))", revealURL: url, isError: false)
      return url
    case .failure:
      showBanner("Couldn't save secure .txt file", revealURL: nil, isError: true)
      return nil
    }
  }

  /// Interactive Save As dialog for a `.txt` file (still written with `0600` owner-only permissions).
  func saveTextAs(_ item: ItemSummary) {
    let panel = NSSavePanel()
    panel.title = "Save Text to Secure .txt File"
    panel.allowedContentTypes = [.plainText]
    panel.directoryURL = settings.resolvedSecureTextExportDirectory
    panel.nameFieldStringValue = "Orbit-Clip.txt"
    panel.canCreateDirectories = true
    guard panel.runModal() == .OK, let destination = panel.url else { return }
    let store = self.store
    let id = item.id
    Task { [weak self] in
      let ok = await Task.detached(priority: .userInitiated) {
        guard let text = try? store.exportableText(for: id) else { return false }
        return (try? ClipboardExporter.exportSecureText(text, to: destination)) != nil
      }.value
      guard let self else { return }
      if ok {
        showBanner("Saved \(destination.lastPathComponent)", revealURL: destination, isError: false)
      } else {
        showBanner("Couldn't write .txt file", revealURL: nil, isError: true)
      }
    }
  }

  /// Exports all loaded text clips in the current view (category / app / search) to one `0600` `.txt` file.
  @discardableResult
  func exportCurrentViewToSecureText() async -> URL? {
    let textItems = items.filter { $0.panel == .text }
    guard !textItems.isEmpty else {
      showBanner("No text clips in this view to export", revealURL: nil, isError: true)
      return nil
    }
    let directory = settings.resolvedSecureTextExportDirectory
    let label = scopeHeading
    let store = self.store
    let result: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
      do {
        var entries: [(summary: ItemSummary, text: String)] = []
        entries.reserveCapacity(textItems.count)
        for summary in textItems {
          let text = try store.exportableText(for: summary.id)
          entries.append((summary: summary, text: text))
        }
        let url = try ClipboardExporter.exportSecureTextBundle(entries, into: directory, label: label)
        return .success(url)
      } catch {
        return .failure(error)
      }
    }.value
    switch result {
    case .success(let url):
      showBanner("Exported \(textItems.count) clips to \(url.lastPathComponent)", revealURL: url, isError: false)
      return url
    case .failure:
      showBanner("Couldn't export text bundle", revealURL: nil, isError: true)
      return nil
    }
  }

  /// One-click save of an image clip into the configured image folder (default: Screenshots / Desktop).
  @discardableResult
  func saveImageToFolder(_ item: ItemSummary) async -> URL? {
    let directory = settings.resolvedImageExportDirectory
    let store = self.store
    let id = item.id
    let date = item.lastCopiedAt
    let result: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
      do {
        guard let image = try store.exportableImage(for: id) else {
          throw ClipboardExporter.ExportError.notAnImage
        }
        let url = try ClipboardExporter.exportImage(image, into: directory, itemDate: date)
        return .success(url)
      } catch {
        return .failure(error)
      }
    }.value
    switch result {
    case .success(let url):
      showBanner("Saved image (\(url.lastPathComponent))", revealURL: url, isError: false)
      return url
    case .failure:
      showBanner("Couldn't save image file", revealURL: nil, isError: true)
      return nil
    }
  }

  /// Interactive Save As dialog for an image clip.
  func saveImageAs(_ item: ItemSummary) {
    let store = self.store
    let id = item.id
    Task { [weak self] in
      let exportable: ExportableImage? = await Task.detached(priority: .userInitiated) {
        try? store.exportableImage(for: id)
      }.value
      guard let self, let exportable else {
        self?.showBanner("Image data unavailable", revealURL: nil, isError: true)
        return
      }
      let panel = NSSavePanel()
      panel.title = "Save Image"
      if let utType = UTType(exportable.type) {
        panel.allowedContentTypes = [utType]
      }
      panel.directoryURL = settings.resolvedImageExportDirectory
      panel.nameFieldStringValue = "Orbit-Image.\(exportable.fileExtension)"
      panel.canCreateDirectories = true
      guard panel.runModal() == .OK, let destination = panel.url else { return }
      let ok = await Task.detached(priority: .userInitiated) {
        (try? ClipboardExporter.exportImage(exportable, to: destination)) != nil
      }.value
      if ok {
        showBanner("Saved \(destination.lastPathComponent)", revealURL: destination, isError: false)
      } else {
        showBanner("Couldn't save image", revealURL: nil, isError: true)
      }
    }
  }

  func chooseFolder(isImages: Bool) {
    let panel = NSOpenPanel()
    panel.title = isImages ? "Choose Saved Images Folder" : "Choose Secure Text Folder"
    panel.prompt = "Select"
    panel.allowsMultipleSelection = false
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.directoryURL = isImages ? settings.resolvedImageExportDirectory : settings.resolvedSecureTextExportDirectory
    guard panel.runModal() == .OK, let url = panel.url else { return }
    if isImages {
      settings.values.imageExportDirectory = url.path
      showBanner("Images folder set to \((url.path as NSString).abbreviatingWithTildeInPath)", revealURL: url, isError: false)
    } else {
      settings.values.secureTextExportDirectory = url.path
      showBanner("Secure text folder set to \((url.path as NSString).abbreviatingWithTildeInPath)", revealURL: url, isError: false)
    }
    onChange?(.preview)
  }

  func revealInFinder(_ url: URL) {
    if FileManager.default.fileExists(atPath: url.path) {
      NSWorkspace.shared.activateFileViewerSelecting([url])
    } else {
      NSWorkspace.shared.open(url.deletingLastPathComponent())
    }
  }

  func appDisplayName(for bundleID: String) -> String {
    appInfos[bundleID]?.name ?? bundleID.split(separator: ".").last.map(String.init) ?? bundleID
  }

  func teardown() {
    onChange = nil
    pageTask?.cancel()
    statsTask?.cancel()
    refreshTask?.cancel()
    detailTask?.cancel()
    hoverDebounceTask?.cancel()
    searchDebounceTask?.cancel()
    appLookupTask?.cancel()
    bannerTask?.cancel()
    thumbnailTasks.values.forEach { $0.cancel() }
    thumbnailTasks.removeAll()
    thumbnailCache.removeAllObjects()
    textPreviewCache.removeAllObjects()
    imagePreviewCache.removeAllObjects()
    appInfos.removeAll()
    items.removeAll()
    selectedTextPreview = nil
    selectedImagePreview = nil
    stats = nil
  }

  private func showBanner(_ message: String, revealURL: URL?, isError: Bool) {
    bannerTask?.cancel()
    statusBanner = StatusBanner(message: message, revealURL: revealURL, isError: isError)
    onChange?(.banner)
    bannerTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(5))
      guard !Task.isCancelled else { return }
      self?.statusBanner = nil
      self?.onChange?(.banner)
    }
  }

  private func resolveApps(for bundleIDs: [String]) {
    let missing = Array(Set(bundleIDs).filter { !$0.isEmpty && appInfos[$0] == nil })
    guard !missing.isEmpty else { return }
    appLookupTask = Task { [weak self] in
      let resolved: [String: AppBadgeInfo] = await Task.detached(priority: .utility) {
        var out: [String: AppBadgeInfo] = [:]
        for bundleID in missing {
          out[bundleID] = Self.lookupAppInfo(bundleID: bundleID)
        }
        return out
      }.value
      guard !Task.isCancelled, let self else { return }
      for (key, value) in resolved {
        appInfos[key] = value
      }
      onChange?(.sidebar)
      onChange?(.feed)
      onChange?(.preview)
    }
  }

  /// Resolves app display name + rasterizes a tiny 32×32 px standalone `CGImage` icon off the
  /// main thread so multi-resolution IconServices images are never retained in memory.
  private nonisolated static func lookupAppInfo(bundleID: String) -> AppBadgeInfo {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
      let fallback = bundleID.split(separator: ".").last.map(String.init) ?? bundleID
      return AppBadgeInfo(name: fallback, icon: nil)
    }
    let name = (FileManager.default.displayName(atPath: url.path) as NSString).deletingPathExtension
    let rawIcon = NSWorkspace.shared.icon(forFile: url.path)
    let side = 32
    var rect = NSRect(x: 0, y: 0, width: side, height: side)
    var icon: CGImage?
    if let source = rawIcon.cgImage(forProposedRect: &rect, context: nil, hints: nil),
       let ctx = CGContext(
         data: nil,
         width: side,
         height: side,
         bitsPerComponent: 8,
         bytesPerRow: 0,
         space: CGColorSpace(name: CGColorSpace.sRGB)!,
         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
       ) {
      ctx.interpolationQuality = .high
      ctx.draw(source, in: CGRect(x: 0, y: 0, width: side, height: side))
      icon = ctx.makeImage()
    }
    return AppBadgeInfo(name: name.isEmpty ? bundleID : name, icon: icon)
  }

  private nonisolated static func decodeRowThumbnail(at url: URL, maxPixelSize: Int) -> CGImage? {
    autoreleasepool {
      let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
      guard let source = CGImageSourceCreateWithURL(url as CFURL, uncached) else { return nil }
      let options = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
      ] as CFDictionary
      return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
    }
  }

  private nonisolated static func downsampleImage(at url: URL, maxPixelSize: Int) -> CGImage? {
    let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithURL(url as CFURL, uncached) else { return nil }
    return downsampleImage(source, maxPixelSize: maxPixelSize)
  }

  private nonisolated static func downsampleImage(_ data: Data, maxPixelSize: Int) -> CGImage? {
    let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithData(data as CFData, uncached) else { return nil }
    return downsampleImage(source, maxPixelSize: maxPixelSize)
  }

  private nonisolated static func downsampleImage(_ source: CGImageSource, maxPixelSize: Int) -> CGImage? {
    autoreleasepool {
      let options = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
      ] as CFDictionary
      return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
    }
  }
}

// MARK: - Pure AppKit Views (CALayer-driven, zero full-window CPU bitmaps)

private final class FlippedLayerView: NSView {
  var fillColor: NSColor?
  var borderColor: NSColor?
  var borderWidth: CGFloat = 0
  var cornerRadius: CGFloat = 0

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }

  init(
    fill: NSColor? = nil,
    border: NSColor? = nil,
    borderWidth: CGFloat = 0,
    cornerRadius: CGFloat = 0
  ) {
    self.fillColor = fill
    self.borderColor = border
    self.borderWidth = borderWidth
    self.cornerRadius = cornerRadius
    super.init(frame: .zero)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    applyLayerStyle()
  }

  required init?(coder: NSCoder) { nil }

  override func updateLayer() {
    applyLayerStyle()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    applyLayerStyle()
  }

  func applyLayerStyle() {
    layer?.backgroundColor = fillColor?.cgColor
    layer?.borderColor = borderColor?.cgColor
    layer?.borderWidth = borderWidth
    layer?.cornerRadius = cornerRadius
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = cornerRadius > 0
  }
}

/// GPU-composited deep-space backdrop with a subtle static orbital glow (zero timers, zero bitmaps).
private final class OrbitalBackdropView: NSView {
  private let glowLayer = CAGradientLayer()

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    glowLayer.type = .radial
    glowLayer.startPoint = CGPoint(x: 0.88, y: 0.08)
    glowLayer.endPoint = CGPoint(x: 0.25, y: 0.78)
    layer?.addSublayer(glowLayer)
    applyColors()
  }

  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    glowLayer.frame = bounds
    CATransaction.commit()
  }

  override func updateLayer() { applyColors() }
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    applyColors()
  }

  private func applyColors() {
    layer?.backgroundColor = LibraryPalette.canvas.cgColor
    glowLayer.colors = [
      LibraryPalette.ringViolet.withAlphaComponent(0.075).cgColor,
      LibraryPalette.accent.withAlphaComponent(0.03).cgColor,
      NSColor.clear.cgColor,
    ]
    glowLayer.locations = [0.0, 0.45, 1.0]
  }
}

/// Displays a `CGImage` directly via `CALayer.contents` so CoreGraphics RIP software rasterization
/// (`ripc_AcquireRIPImageData`) is bypassed completely.
private final class CGImageLayerView: NSView {
  private let gravity: CALayerContentsGravity

  override var wantsUpdateLayer: Bool { true }

  init(gravity: CALayerContentsGravity, cornerRadius: CGFloat = 0, border: NSColor? = nil) {
    self.gravity = gravity
    super.init(frame: .zero)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    layer?.contentsGravity = gravity
    layer?.masksToBounds = true
    layer?.cornerRadius = cornerRadius
    layer?.cornerCurve = .continuous
    if let border {
      layer?.borderColor = border.cgColor
      layer?.borderWidth = 1
    }
  }

  required init?(coder: NSCoder) { nil }

  func setImage(_ cgImage: CGImage?, background: NSColor? = nil) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer?.contents = cgImage
    layer?.contentsGravity = gravity
    layer?.backgroundColor = background?.cgColor
    CATransaction.commit()
  }
}

/// Pure vector Saturn-rings brand mark (`MenuBarIcon` template asset when bundled, or `CAShapeLayer` fallback).
private final class OrbitBrandMarkView: NSView {
  private let imageView = NSImageView()
  private let backRing = CAShapeLayer()
  private let cutout = CAShapeLayer()
  private let planet = CAShapeLayer()
  private let frontRing = CAShapeLayer()
  private let moon = CAShapeLayer()
  private let useBundledAsset: Bool

  override init(frame frameRect: NSRect) {
    let bundled = NSImage(named: NSImage.Name("MenuBarIcon"))
    self.useBundledAsset = bundled != nil
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .never

    if let bundled {
      bundled.isTemplate = true
      imageView.image = bundled
      imageView.contentTintColor = LibraryPalette.accent
      imageView.imageScaling = .scaleProportionallyDown
      addSubview(imageView)
    } else {
      for sub in [backRing, cutout, planet, frontRing, moon] {
        layer?.addSublayer(sub)
      }
    }
  }

  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    if useBundledAsset {
      imageView.frame = bounds
      return
    }
    let w = bounds.width
    let h = bounds.height
    guard w > 0, h > 0 else { return }
    let cx = w * 0.5
    let cy = h * 0.5
    let s = min(w / 1.55, h)

    var tilt = CGAffineTransform(translationX: cx, y: cy)
      .rotated(by: -22 * .pi / 180)
      .translatedBy(x: -cx, y: -cy)

    let ringRect = CGRect(x: cx - s * 0.74, y: cy - s * 0.25, width: s * 1.48, height: s * 0.50)
    let fullRing = CGPath(ellipseIn: ringRect, transform: &tilt)

    backRing.path = fullRing
    backRing.fillColor = nil
    backRing.strokeColor = LibraryPalette.accent.withAlphaComponent(0.75).cgColor
    backRing.lineWidth = max(1.3, s * 0.085)

    let cutR = s * 0.36
    cutout.path = CGPath(ellipseIn: CGRect(x: cx - cutR, y: cy - cutR, width: cutR * 2, height: cutR * 2), transform: nil)
    cutout.fillColor = LibraryPalette.sidebar.cgColor

    let planetR = s * 0.28
    planet.path = CGPath(ellipseIn: CGRect(x: cx - planetR, y: cy - planetR, width: planetR * 2, height: planetR * 2), transform: nil)
    planet.fillColor = NSColor.white.withAlphaComponent(0.95).cgColor

    frontRing.path = fullRing
    frontRing.strokeStart = 0.04
    frontRing.strokeEnd = 0.48
    frontRing.fillColor = nil
    frontRing.strokeColor = LibraryPalette.accent.cgColor
    frontRing.lineWidth = max(1.5, s * 0.10)
    frontRing.lineCap = .round

    let moonR = max(1.5, s * 0.085)
    let mx = cx + s * 0.54
    let my = cy + s * 0.26
    moon.path = CGPath(ellipseIn: CGRect(x: mx - moonR, y: my - moonR, width: moonR * 2, height: moonR * 2), transform: nil)
    moon.fillColor = LibraryPalette.ringViolet.cgColor
  }
}

private final class PillButton: NSButton {
  var onPress: (() -> Void)?
  private var fillColor: NSColor
  private var strokeColor: NSColor
  private var cornerRadius: CGFloat

  init(
    title: String,
    symbol: String? = nil,
    fontSize: CGFloat = 12,
    weight: NSFont.Weight = .medium,
    textColor: NSColor = NSColor.white.withAlphaComponent(0.92),
    fill: NSColor = LibraryPalette.cardElevated,
    border: NSColor = LibraryPalette.border,
    cornerRadius: CGFloat = 8
  ) {
    self.fillColor = fill
    self.strokeColor = border
    self.cornerRadius = cornerRadius
    super.init(frame: .zero)
    isBordered = false
    bezelStyle = .regularSquare
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    setButtonType(.momentaryChange)
    contentTintColor = textColor
    font = .systemFont(ofSize: fontSize, weight: weight)
    if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
      image = img
      imagePosition = title.isEmpty ? .imageOnly : .imageLeft
    }
    if !title.isEmpty {
      attributedTitle = NSAttributedString(
        string: title,
        attributes: [.foregroundColor: textColor, .font: NSFont.systemFont(ofSize: fontSize, weight: weight)]
      )
    }
    target = self
    action = #selector(pressed)
    applyStyle()
  }

  required init?(coder: NSCoder) { nil }
  override var wantsUpdateLayer: Bool { true }
  override func updateLayer() { applyStyle() }

  func setTitleText(_ title: String, symbol: String? = nil, textColor: NSColor? = nil) {
    let color = textColor ?? contentTintColor ?? .white
    if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
      image = img
      imagePosition = title.isEmpty ? .imageOnly : .imageLeft
    }
    attributedTitle = NSAttributedString(
      string: title,
      attributes: [.foregroundColor: color, .font: font ?? NSFont.systemFont(ofSize: 12, weight: .medium)]
    )
  }

  func setColors(fill: NSColor, border: NSColor) {
    fillColor = fill
    strokeColor = border
    applyStyle()
  }

  private func applyStyle() {
    layer?.backgroundColor = fillColor.cgColor
    layer?.borderColor = strokeColor.cgColor
    layer?.borderWidth = strokeColor == .clear ? 0 : 1
    layer?.cornerRadius = cornerRadius
    layer?.cornerCurve = .continuous
  }

  @objc private func pressed() {
    onPress?()
  }
}

private final class SidebarNavButton: NSView {
  var onPress: (() -> Void)?
  private let iconView = NSImageView()
  private let appIconLayer = CGImageLayerView(gravity: .resizeAspect, cornerRadius: 3)
  private let titleField = NSTextField(labelWithString: "")
  private let countField = NSTextField(labelWithString: "")
  private var isSelected = false

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }

  init(title: String, symbol: String? = nil, appIcon: CGImage? = nil, count: Int? = nil, selected: Bool) {
    self.isSelected = selected
    super.init(frame: .zero)
    wantsLayer = true
    layerContentsRedrawPolicy = .never

    if let appIcon {
      appIconLayer.setImage(appIcon)
      addSubview(appIconLayer)
    } else if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
      iconView.image = img
      iconView.contentTintColor = selected ? LibraryPalette.accent : LibraryPalette.subtleText
      iconView.imageScaling = .scaleProportionallyDown
      addSubview(iconView)
    }

    titleField.stringValue = title
    titleField.font = .systemFont(ofSize: 13, weight: selected ? .semibold : .regular)
    titleField.textColor = selected ? .white : NSColor.white.withAlphaComponent(0.82)
    titleField.lineBreakMode = .byTruncatingTail
    titleField.usesSingleLineMode = true
    addSubview(titleField)

    if let count, count > 0 {
      countField.stringValue = "\(count)"
      countField.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
      countField.textColor = selected ? LibraryPalette.accent : LibraryPalette.mutedText
      countField.alignment = .right
      addSubview(countField)
    }

    applyStyle()
  }

  required init?(coder: NSCoder) { nil }
  override func updateLayer() { applyStyle() }

  private func applyStyle() {
    layer?.backgroundColor = (isSelected ? LibraryPalette.selectedFill : .clear).cgColor
    layer?.borderColor = (isSelected ? LibraryPalette.selectedBorder : .clear).cgColor
    layer?.borderWidth = isSelected ? 1 : 0
    layer?.cornerRadius = 8
    layer?.cornerCurve = .continuous
  }

  override func layout() {
    super.layout()
    let w = bounds.width
    let h = bounds.height
    iconView.frame = NSRect(x: 10, y: floor((h - 15) / 2), width: 15, height: 15)
    appIconLayer.frame = NSRect(x: 10, y: floor((h - 15) / 2), width: 15, height: 15)
    let countW: CGFloat = countField.superview != nil ? 38 : 0
    if countW > 0 {
      countField.frame = NSRect(x: w - 10 - countW, y: floor((h - 14) / 2), width: countW, height: 14)
    }
    titleField.frame = NSRect(x: 34, y: floor((h - 17) / 2), width: max(40, w - 44 - countW), height: 17)
  }

  override func mouseDown(with event: NSEvent) {
    onPress?()
  }
}

// MARK: - Feed Table View & Row Cells

private final class LibraryFeedTableView: NSTableView {
  var onHoverRow: ((Int?) -> Void)?
  var onContextMenuForRow: ((Int) -> NSMenu?)?
  private var trackingAreaRef: NSTrackingArea?
  private var lastHoveredRow: Int?

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
    let area = NSTrackingArea(
      rect: .zero,
      options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    trackingAreaRef = area
    addTrackingArea(area)
  }

  override func mouseMoved(with event: NSEvent) {
    super.mouseMoved(with: event)
    updateHover(atWindowPoint: event.locationInWindow)
  }

  override func mouseEntered(with event: NSEvent) {
    super.mouseEntered(with: event)
    updateHover(atWindowPoint: event.locationInWindow)
  }

  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    if lastHoveredRow != nil {
      lastHoveredRow = nil
      onHoverRow?(nil)
    }
  }

  override func scrollWheel(with event: NSEvent) {
    super.scrollWheel(with: event)
    if let window {
      updateHover(atWindowPoint: window.mouseLocationOutsideOfEventStream)
    }
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    let row = row(at: convert(event.locationInWindow, from: nil))
    guard row >= 0 else { return nil }
    return onContextMenuForRow?(row)
  }

  private func updateHover(atWindowPoint point: NSPoint) {
    let local = convert(point, from: nil)
    let nextRow: Int? = visibleRect.contains(local) ? {
      let idx = row(at: local)
      return idx >= 0 ? idx : nil
    }() : nil
    if nextRow != lastHoveredRow {
      lastHoveredRow = nextRow
      onHoverRow?(nextRow)
    }
  }
}

private final class FeedClipCellView: NSTableCellView {
  private let selectionBar = NSView()
  private let timeLabel = NSTextField(labelWithString: "")
  private let thumbView = CGImageLayerView(gravity: .resizeAspectFill, cornerRadius: 7, border: LibraryPalette.borderStrong)
  private let titleLabel = NSTextField(labelWithString: "")
  private let appIconView = CGImageLayerView(gravity: .resizeAspect, cornerRadius: 2)
  private let appNameLabel = NSTextField(labelWithString: "")
  private let categoryPill = FlippedLayerView(fill: NSColor.white.withAlphaComponent(0.06), cornerRadius: 8)
  private let categoryLabel = NSTextField(labelWithString: "")
  private let pinIcon = NSImageView()
  private let separator = NSView()
  private let actionBar = FlippedLayerView(
    fill: LibraryPalette.floatingPill,
    border: LibraryPalette.borderStrong,
    borderWidth: 1,
    cornerRadius: 8
  )
  private let copyBtn = PillButton(title: "", symbol: "doc.on.doc", fill: NSColor.white.withAlphaComponent(0.05), border: .clear, cornerRadius: 5)
  private let saveBtn = PillButton(title: "", symbol: "lock.doc", fill: NSColor.white.withAlphaComponent(0.05), border: .clear, cornerRadius: 5)
  private let pinBtn = PillButton(title: "", symbol: "pin", fill: NSColor.white.withAlphaComponent(0.05), border: .clear, cornerRadius: 5)
  private let moreBtn = PillButton(title: "", symbol: "ellipsis", fill: .clear, border: .clear, cornerRadius: 5)

  var itemID: ItemID?
  private var isImageItem = false
  private var hasAppIcon = false
  private var hasAppName = false
  private var isPinnedItem = false
  private var isSelectedRow = false
  private var isHoveredRow = false

  var onCopy: (() -> Void)?
  var onSave: (() -> Void)?
  var onTogglePin: (() -> Void)?
  var onMoreMenu: ((NSView) -> Void)?

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .never

    selectionBar.wantsLayer = true
    selectionBar.layerContentsRedrawPolicy = .never
    selectionBar.layer?.backgroundColor = LibraryPalette.accent.cgColor
    addSubview(selectionBar)

    timeLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
    timeLabel.usesSingleLineMode = true
    timeLabel.lineBreakMode = .byClipping
    addSubview(timeLabel)

    addSubview(thumbView)

    titleLabel.font = .systemFont(ofSize: 13.5, weight: .regular)
    titleLabel.textColor = NSColor.white.withAlphaComponent(0.93)
    titleLabel.usesSingleLineMode = true
    titleLabel.maximumNumberOfLines = 1
    titleLabel.lineBreakMode = .byTruncatingTail
    addSubview(titleLabel)

    addSubview(appIconView)

    appNameLabel.font = .systemFont(ofSize: 11)
    appNameLabel.textColor = LibraryPalette.mutedText
    appNameLabel.usesSingleLineMode = true
    appNameLabel.lineBreakMode = .byTruncatingTail
    addSubview(appNameLabel)

    categoryLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
    categoryLabel.textColor = LibraryPalette.subtleText
    categoryLabel.usesSingleLineMode = true
    categoryLabel.alignment = .center
    categoryPill.addSubview(categoryLabel)
    addSubview(categoryPill)

    pinIcon.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "Pinned")
    pinIcon.contentTintColor = LibraryPalette.accent
    pinIcon.imageScaling = .scaleProportionallyDown
    addSubview(pinIcon)

    separator.wantsLayer = true
    separator.layerContentsRedrawPolicy = .never
    separator.layer?.backgroundColor = LibraryPalette.border.cgColor
    addSubview(separator)

    copyBtn.toolTip = "Copy to clipboard"
    copyBtn.onPress = { [weak self] in self?.onCopy?() }
    saveBtn.onPress = { [weak self] in self?.onSave?() }
    pinBtn.onPress = { [weak self] in self?.onTogglePin?() }
    moreBtn.onPress = { [weak self] in
      guard let self else { return }
      self.onMoreMenu?(self.moreBtn)
    }
    for b in [copyBtn, saveBtn, pinBtn, moreBtn] {
      actionBar.addSubview(b)
    }
    addSubview(actionBar)
  }

  required init?(coder: NSCoder) { nil }

  func configure(
    item: ItemSummary,
    appName: String?,
    appIcon: CGImage?,
    thumbnail: CGImage?,
    selected: Bool,
    hovered: Bool,
    showSeparator: Bool
  ) {
    itemID = item.id
    isImageItem = item.panel == .images
    isPinnedItem = item.isPinned
    isSelectedRow = selected
    isHoveredRow = hovered

    timeLabel.stringValue = item.lastCopiedAt.formatted(date: .omitted, time: .shortened).lowercased()
    timeLabel.textColor = selected ? LibraryPalette.accent : LibraryPalette.subtleText

    let titleText = isImageItem ? item.title : item.title.trimmingCharacters(in: .whitespacesAndNewlines)
    titleLabel.stringValue = titleText
    titleLabel.font = .systemFont(ofSize: isImageItem ? 13 : 13.5, weight: isImageItem ? .medium : .regular)

    thumbView.isHidden = !isImageItem
    if isImageItem {
      thumbView.setImage(thumbnail, background: LibraryPalette.cardElevated)
    } else {
      thumbView.setImage(nil)
    }

    hasAppName = appName != nil
    hasAppIcon = appIcon != nil
    appIconView.isHidden = !hasAppIcon
    appIconView.setImage(appIcon)
    appNameLabel.isHidden = !hasAppName
    appNameLabel.stringValue = appName ?? ""

    let category = LibraryCategory.classify(item)
    categoryLabel.stringValue = category.displayName

    pinIcon.isHidden = !item.isPinned
    separator.isHidden = !showSeparator
    selectionBar.isHidden = !selected

    saveBtn.setTitleText(
      "",
      symbol: isImageItem ? "square.and.arrow.down" : "lock.doc"
    )
    saveBtn.toolTip = isImageItem ? "Save image to folder" : "Save text to secure .txt"
    pinBtn.setTitleText("", symbol: item.isPinned ? "pin.fill" : "pin")
    pinBtn.toolTip = item.isPinned ? "Unpin" : "Pin"

    actionBar.isHidden = !(selected || hovered)
    applyRowBackground()
    needsLayout = true
  }

  func updateThumbnail(_ image: CGImage?) {
    guard isImageItem else { return }
    thumbView.setImage(image, background: LibraryPalette.cardElevated)
  }

  func updateInteraction(selected: Bool, hovered: Bool) {
    isSelectedRow = selected
    isHoveredRow = hovered
    timeLabel.textColor = selected ? LibraryPalette.accent : LibraryPalette.subtleText
    selectionBar.isHidden = !selected
    actionBar.isHidden = !(selected || hovered)
    applyRowBackground()
  }

  func clearResources() {
    thumbView.setImage(nil)
    appIconView.setImage(nil)
  }

  private func applyRowBackground() {
    let bg: NSColor = isSelectedRow ? LibraryPalette.selectedFill : (isHoveredRow ? LibraryPalette.hoverFill : LibraryPalette.card)
    layer?.backgroundColor = bg.cgColor
  }

  override func layout() {
    super.layout()
    let w = bounds.width
    let h = bounds.height
    selectionBar.frame = NSRect(x: 0, y: 0, width: 2.5, height: h)
    timeLabel.frame = NSRect(x: 14, y: 12, width: 58, height: 16)

    var contentX: CGFloat = 80
    if isImageItem {
      thumbView.frame = NSRect(x: contentX, y: floor((h - 50) / 2), width: 74, height: 50)
      contentX += 85
    }

    let contentW = max(80, w - contentX - 14)
    let titleY: CGFloat = isImageItem ? 12 : 11
    titleLabel.frame = NSRect(x: contentX, y: titleY, width: contentW, height: 18)

    let metaY = titleY + 23
    var mx = contentX
    if hasAppIcon {
      appIconView.frame = NSRect(x: mx, y: metaY + 2, width: 12, height: 12)
      mx += 16
    }
    if hasAppName {
      let nameW = min(140, ceil(appNameLabel.fittingSize.width) + 6)
      appNameLabel.frame = NSRect(x: mx, y: metaY + 1, width: nameW, height: 14)
      mx += nameW + 7
    }
    let pillW = ceil(categoryLabel.fittingSize.width) + 16
    categoryPill.frame = NSRect(x: mx, y: metaY, width: pillW, height: 16)
    categoryLabel.frame = NSRect(x: 0, y: 1, width: pillW, height: 14)
    mx += pillW + 6

    if isPinnedItem {
      pinIcon.frame = NSRect(x: mx, y: metaY + 2, width: 11, height: 11)
    }

    let barW: CGFloat = 114
    let barH: CGFloat = 28
    actionBar.frame = NSRect(x: max(contentX, w - barW - 10), y: h - barH - 7, width: barW, height: barH)
    copyBtn.frame = NSRect(x: 4, y: 2, width: 24, height: 24)
    saveBtn.frame = NSRect(x: 31, y: 2, width: 24, height: 24)
    pinBtn.frame = NSRect(x: 58, y: 2, width: 24, height: 24)
    moreBtn.frame = NSRect(x: 85, y: 2, width: 24, height: 24)

    separator.frame = NSRect(x: 14, y: h - 1, width: max(0, w - 14), height: 1)
  }
}

private final class FeedHeaderCellView: NSTableCellView {
  private let label = NSTextField(labelWithString: "")

  override var isFlipped: Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    label.font = .systemFont(ofSize: 10.5, weight: .semibold)
    label.textColor = LibraryPalette.mutedText
    addSubview(label)
  }

  required init?(coder: NSCoder) { nil }

  func configure(title: String) {
    label.attributedStringValue = NSAttributedString(
      string: title,
      attributes: [
        .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
        .foregroundColor: LibraryPalette.mutedText,
        .kern: 1.0,
      ]
    )
  }

  override func layout() {
    super.layout()
    label.frame = NSRect(x: 4, y: bounds.height - 18, width: max(0, bounds.width - 8), height: 14)
  }
}

private final class FeedLoadMoreCellView: NSTableCellView {
  private let button = PillButton(title: "Load more clips", fill: LibraryPalette.card, border: LibraryPalette.borderStrong, cornerRadius: 8)
  var onLoadMore: (() -> Void)?

  override var isFlipped: Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    button.onPress = { [weak self] in self?.onLoadMore?() }
    addSubview(button)
  }

  required init?(coder: NSCoder) { nil }

  func configure(loading: Bool) {
    button.isEnabled = !loading
    button.setTitleText(loading ? "Loading…" : "Load more clips")
  }

  override func layout() {
    super.layout()
    let bw: CGFloat = 140
    let bh: CGFloat = 30
    button.frame = NSRect(x: floor((bounds.width - bw) / 2), y: floor((bounds.height - bh) / 2), width: bw, height: bh)
  }
}

// MARK: - Main Pure AppKit Library View Controller

@MainActor
final class OrbitLibraryViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
  private enum FeedRow {
    case header(String)
    case item(ItemSummary, isLastInGroup: Bool)
    case loadMore
  }

  private let model: LibraryViewModel

  // Root containers
  private let sidebarView = FlippedLayerView(fill: LibraryPalette.sidebar)
  private let sidebarDivider = FlippedLayerView(fill: LibraryPalette.border)
  private let workspaceBackdrop = OrbitalBackdropView()

  // Sidebar controls
  private let brandMark = OrbitBrandMarkView()
  private let brandTitle = NSTextField(labelWithString: "Orbit")
  private let brandBadge = FlippedLayerView(fill: LibraryPalette.selectedFill, border: LibraryPalette.selectedBorder, borderWidth: 1, cornerRadius: 9)
  private let brandBadgeLabel = NSTextField(labelWithString: "Library")
  private let sidebarScroll = NSScrollView()
  private let sidebarDoc = FlippedLayerView()
  private let sidebarFooterDivider = FlippedLayerView(fill: LibraryPalette.border)
  private let sidebarFooter = FlippedLayerView()

  // Library workspace header + banner
  private let libraryContainer = FlippedLayerView()
  private let headingLabel = NSTextField(labelWithString: "All Clipboard History")
  private let statsLabel = NSTextField(labelWithString: "")
  private let exportViewBtn = PillButton(title: " Export .txt", symbol: "lock.doc", fill: LibraryPalette.card, border: LibraryPalette.borderStrong, cornerRadius: 8)
  private let bannerView = FlippedLayerView(fill: LibraryPalette.cardElevated, border: LibraryPalette.borderStrong, borderWidth: 1, cornerRadius: 9)
  private let bannerIcon = NSImageView()
  private let bannerText = NSTextField(labelWithString: "")
  private let bannerRevealBtn = PillButton(title: "Reveal in Finder", textColor: LibraryPalette.accent, fill: .clear, border: .clear, cornerRadius: 4)

  // Left 50%: search + feed table
  private let searchBox = FlippedLayerView(fill: LibraryPalette.card, border: LibraryPalette.border, borderWidth: 1, cornerRadius: 10)
  private let searchIcon = NSImageView()
  private let searchField = NSTextField()
  private let searchClearBtn = PillButton(title: "", symbol: "xmark.circle.fill", textColor: LibraryPalette.subtleText, fill: .clear, border: .clear, cornerRadius: 8)
  private let feedScroll = NSScrollView()
  private let feedTable = LibraryFeedTableView()
  private let feedEmptyView = FlippedLayerView()
  private let feedEmptyMark = OrbitBrandMarkView()
  private let feedEmptyLabel = NSTextField(labelWithString: "No saved clips in this view")

  // Right 50%: full-height preview card
  private let previewCard = FlippedLayerView(fill: LibraryPalette.card, border: LibraryPalette.border, borderWidth: 1, cornerRadius: 14)
  private let previewHeader = FlippedLayerView()
  private let previewAccentDot = FlippedLayerView(fill: LibraryPalette.accent, cornerRadius: 3)
  private let previewTypeLabel = NSTextField(labelWithString: "Text Preview")
  private let previewCatPill = FlippedLayerView(fill: LibraryPalette.selectedFill, cornerRadius: 8)
  private let previewCatLabel = NSTextField(labelWithString: "")
  private let previewAppIcon = CGImageLayerView(gravity: .resizeAspect, cornerRadius: 2)
  private let previewAppLabel = NSTextField(labelWithString: "")
  private let previewHeaderLine = FlippedLayerView(fill: LibraryPalette.border)
  private let previewTextScroll = NSScrollView()
  private let previewTextView = NSTextView(usingTextLayoutManager: false)
  private let previewImageView = CGImageLayerView(gravity: .resizeAspect, cornerRadius: 10, border: LibraryPalette.borderStrong)
  private let previewSpinner = NSProgressIndicator()
  private let previewFooterLine = FlippedLayerView(fill: LibraryPalette.border)
  private let previewFooter = FlippedLayerView(fill: LibraryPalette.sidebar.withAlphaComponent(0.45))
  private let previewMetaLabel = NSTextField(labelWithString: "")
  private let primarySaveBtn = PillButton(title: " Save Secure .txt", symbol: "lock.doc", fontSize: 12.5, weight: .semibold, textColor: LibraryPalette.darkInk, fill: .white, border: .clear, cornerRadius: 8)
  private let saveAsBtn = PillButton(title: "Save As…")
  private let copyPreviewBtn = PillButton(title: "Copy")
  private let plainTextBtn = PillButton(title: "Plain Text")
  private let folderIcon = NSImageView()
  private let folderPathLabel = NSTextField(labelWithString: "")
  private let folderChangeBtn = PillButton(title: "Change…", fontSize: 11, textColor: LibraryPalette.accent, fill: .clear, border: .clear, cornerRadius: 4)
  private let folderRevealBtn = PillButton(title: "Reveal", fontSize: 11, textColor: LibraryPalette.subtleText, fill: .clear, border: .clear, cornerRadius: 4)

  // Empty preview placeholder
  private let previewEmptyView = FlippedLayerView()
  private let previewEmptyMark = OrbitBrandMarkView()
  private let previewEmptyTitle = NSTextField(labelWithString: "Hover any clip to preview")
  private let previewEmptySubtitle = NSTextField(wrappingLabelWithString: "Full text, high-resolution images, and one-click secure exports appear here")

  // Embedded Settings child VC (created lazily on demand, torn down on close)
  private var settingsVC: OrbitSettingsViewController?
  var previewTextScrollView: NSScrollView { previewTextScroll }

  private var feedRows: [FeedRow] = []
  private var hoveredRowIndex: Int?

  init(model: LibraryViewModel) {
    self.model = model
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { nil }

  override func loadView() {
    let root = FlippedLayerView(fill: LibraryPalette.canvas)
    root.frame = NSRect(origin: .zero, size: LibraryWindow.defaultWindowSize())
    view = root

    root.addSubview(sidebarView)
    root.addSubview(sidebarDivider)
    root.addSubview(workspaceBackdrop)

    setupSidebar()
    setupLibraryWorkspace()

    model.onChange = { [weak self] kind in
      self?.handleModelChange(kind)
    }

    syncAll()
  }

  private func setupSidebar() {
    sidebarView.addSubview(brandMark)

    brandTitle.font = .systemFont(ofSize: 17, weight: .bold)
    brandTitle.textColor = .white
    sidebarView.addSubview(brandTitle)

    brandBadgeLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
    brandBadgeLabel.textColor = LibraryPalette.accent
    brandBadgeLabel.alignment = .center
    brandBadge.addSubview(brandBadgeLabel)
    sidebarView.addSubview(brandBadge)

    sidebarScroll.drawsBackground = false
    sidebarScroll.hasVerticalScroller = true
    sidebarScroll.autohidesScrollers = true
    sidebarScroll.borderType = .noBorder
    sidebarScroll.documentView = sidebarDoc
    sidebarView.addSubview(sidebarScroll)

    sidebarView.addSubview(sidebarFooterDivider)
    sidebarView.addSubview(sidebarFooter)
  }

  private func setupLibraryWorkspace() {
    workspaceBackdrop.addSubview(libraryContainer)

    headingLabel.font = .systemFont(ofSize: 23, weight: .semibold)
    headingLabel.textColor = .white
    headingLabel.usesSingleLineMode = true
    headingLabel.lineBreakMode = .byTruncatingTail
    libraryContainer.addSubview(headingLabel)

    statsLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    statsLabel.textColor = LibraryPalette.subtleText
    statsLabel.usesSingleLineMode = true
    libraryContainer.addSubview(statsLabel)

    exportViewBtn.toolTip = "Export all loaded text clips in this view into a 0600 secure .txt file"
    exportViewBtn.onPress = { [weak self] in
      guard let self else { return }
      Task { _ = await self.model.exportCurrentViewToSecureText() }
    }
    libraryContainer.addSubview(exportViewBtn)

    // Status toast banner
    bannerView.isHidden = true
    bannerIcon.imageScaling = .scaleProportionallyDown
    bannerText.font = .systemFont(ofSize: 12.5)
    bannerText.textColor = .white
    bannerText.usesSingleLineMode = true
    bannerText.lineBreakMode = .byTruncatingTail
    bannerRevealBtn.onPress = { [weak self] in
      guard let url = self?.model.statusBanner?.revealURL else { return }
      self?.model.revealInFinder(url)
    }
    bannerView.addSubview(bannerIcon)
    bannerView.addSubview(bannerText)
    bannerView.addSubview(bannerRevealBtn)
    libraryContainer.addSubview(bannerView)

    // Search bar
    searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search")
    searchIcon.contentTintColor = LibraryPalette.subtleText
    searchIcon.imageScaling = .scaleProportionallyDown
    searchField.placeholderString = "Search clipboard history…"
    searchField.isBordered = false
    searchField.drawsBackground = false
    searchField.focusRingType = .none
    searchField.font = .systemFont(ofSize: 13.5)
    searchField.textColor = .white
    searchField.delegate = self
    searchClearBtn.isHidden = true
    searchClearBtn.onPress = { [weak self] in
      guard let self else { return }
      self.searchField.stringValue = ""
      self.searchClearBtn.isHidden = true
      self.model.updateQuery("")
    }
    searchBox.addSubview(searchIcon)
    searchBox.addSubview(searchField)
    searchBox.addSubview(searchClearBtn)
    libraryContainer.addSubview(searchBox)

    // Feed table
    let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("feed"))
    col.resizingMask = .autoresizingMask
    feedTable.addTableColumn(col)
    feedTable.headerView = nil
    feedTable.backgroundColor = .clear
    feedTable.style = .plain
    feedTable.selectionHighlightStyle = .none
    feedTable.intercellSpacing = .zero
    feedTable.dataSource = self
    feedTable.delegate = self
    feedTable.target = self
    feedTable.action = #selector(clickedFeedRow)
    feedTable.onHoverRow = { [weak self] row in self?.handleFeedHover(row) }
    feedTable.onContextMenuForRow = { [weak self] row in self?.contextMenu(forRow: row) }

    feedScroll.drawsBackground = false
    feedScroll.hasVerticalScroller = true
    feedScroll.autohidesScrollers = true
    feedScroll.borderType = .noBorder
    feedScroll.documentView = feedTable
    libraryContainer.addSubview(feedScroll)

    feedEmptyView.isHidden = true
    feedEmptyMark.alphaValue = 0.55
    feedEmptyLabel.font = .systemFont(ofSize: 14, weight: .medium)
    feedEmptyLabel.textColor = LibraryPalette.subtleText
    feedEmptyLabel.alignment = .center
    feedEmptyView.addSubview(feedEmptyMark)
    feedEmptyView.addSubview(feedEmptyLabel)
    libraryContainer.addSubview(feedEmptyView)

    // Right 50% Preview Card
    libraryContainer.addSubview(previewCard)
    previewHeader.addSubview(previewAccentDot)
    previewTypeLabel.font = .systemFont(ofSize: 13, weight: .semibold)
    previewTypeLabel.textColor = .white
    previewHeader.addSubview(previewTypeLabel)
    previewCatLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
    previewCatLabel.textColor = LibraryPalette.accent
    previewCatLabel.alignment = .center
    previewCatPill.addSubview(previewCatLabel)
    previewHeader.addSubview(previewCatPill)
    previewHeader.addSubview(previewAppIcon)
    previewAppLabel.font = .systemFont(ofSize: 12)
    previewAppLabel.textColor = LibraryPalette.subtleText
    previewAppLabel.alignment = .right
    previewAppLabel.usesSingleLineMode = true
    previewAppLabel.lineBreakMode = .byTruncatingTail
    previewHeader.addSubview(previewAppLabel)
    previewCard.addSubview(previewHeader)
    previewCard.addSubview(previewHeaderLine)

    // Plain TextKit 1 contiguous layout + non-auto-hiding scroller prevents the scroller-width
    // oscillation loop (issue 220) when previewing long wrapping text.
    previewTextScroll.drawsBackground = false
    previewTextScroll.hasVerticalScroller = true
    previewTextScroll.hasHorizontalScroller = false
    previewTextScroll.autohidesScrollers = false
    previewTextScroll.borderType = .noBorder
    previewTextView.isEditable = false
    previewTextView.isSelectable = true
    previewTextView.drawsBackground = false
    previewTextView.isRichText = false
    previewTextView.textColor = NSColor.white.withAlphaComponent(0.92)
    previewTextView.textContainerInset = NSSize(width: 14, height: 14)
    previewTextView.minSize = .zero
    previewTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    previewTextView.isVerticallyResizable = true
    previewTextView.isHorizontallyResizable = false
    previewTextView.autoresizingMask = [.width]
    previewTextView.textContainer?.widthTracksTextView = true
    previewTextView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
    previewTextView.layoutManager?.allowsNonContiguousLayout = false
    previewTextScroll.documentView = previewTextView
    previewCard.addSubview(previewTextScroll)

    previewCard.addSubview(previewImageView)

    previewSpinner.style = .spinning
    previewSpinner.controlSize = .small
    previewSpinner.isDisplayedWhenStopped = false
    previewCard.addSubview(previewSpinner)

    previewCard.addSubview(previewFooterLine)
    previewCard.addSubview(previewFooter)

    previewMetaLabel.font = .systemFont(ofSize: 11.5)
    previewMetaLabel.textColor = LibraryPalette.subtleText
    previewMetaLabel.usesSingleLineMode = true
    previewMetaLabel.lineBreakMode = .byTruncatingTail
    previewFooter.addSubview(previewMetaLabel)

    primarySaveBtn.onPress = { [weak self] in
      guard let self, let item = self.model.selectedItem else { return }
      Task {
        if item.panel == .images {
          _ = await self.model.saveImageToFolder(item)
        } else {
          _ = await self.model.saveTextToSecureFolder(item)
        }
      }
    }
    saveAsBtn.onPress = { [weak self] in
      guard let self, let item = self.model.selectedItem else { return }
      if item.panel == .images { self.model.saveImageAs(item) } else { self.model.saveTextAs(item) }
    }
    copyPreviewBtn.onPress = { [weak self] in
      guard let self, let item = self.model.selectedItem else { return }
      self.model.copy(item)
    }
    plainTextBtn.onPress = { [weak self] in
      guard let self, let item = self.model.selectedItem else { return }
      self.model.copy(item, plainText: true)
    }
    for b in [primarySaveBtn, saveAsBtn, copyPreviewBtn, plainTextBtn] {
      previewFooter.addSubview(b)
    }

    folderIcon.imageScaling = .scaleProportionallyDown
    folderIcon.contentTintColor = LibraryPalette.mutedText
    folderPathLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
    folderPathLabel.textColor = LibraryPalette.mutedText
    folderPathLabel.usesSingleLineMode = true
    folderPathLabel.lineBreakMode = .byTruncatingMiddle
    folderChangeBtn.onPress = { [weak self] in
      guard let self else { return }
      self.model.chooseFolder(isImages: self.model.selectedItem?.panel == .images)
    }
    folderRevealBtn.onPress = { [weak self] in
      guard let self else { return }
      let isImages = self.model.selectedItem?.panel == .images
      let url = isImages
        ? self.model.settings.resolvedImageExportDirectory
        : ClipboardExporter.ownedSecureDirectory(for: self.model.settings.resolvedSecureTextExportDirectory)
      self.model.revealInFinder(url)
    }
    previewFooter.addSubview(folderIcon)
    previewFooter.addSubview(folderPathLabel)
    previewFooter.addSubview(folderChangeBtn)
    previewFooter.addSubview(folderRevealBtn)

    // Empty preview placeholder
    previewEmptyMark.alphaValue = 0.65
    previewEmptyTitle.font = .systemFont(ofSize: 15, weight: .semibold)
    previewEmptyTitle.textColor = NSColor.white.withAlphaComponent(0.88)
    previewEmptyTitle.alignment = .center
    previewEmptySubtitle.font = .systemFont(ofSize: 12.5)
    previewEmptySubtitle.textColor = LibraryPalette.subtleText
    previewEmptySubtitle.alignment = .center
    previewEmptyView.addSubview(previewEmptyMark)
    previewEmptyView.addSubview(previewEmptyTitle)
    previewEmptyView.addSubview(previewEmptySubtitle)
    previewCard.addSubview(previewEmptyView)
  }

  override func viewDidLayout() {
    super.viewDidLayout()
    layoutAll()
  }

  private func handleModelChange(_ kind: LibraryViewModel.ChangeKind) {
    switch kind {
    case .layout:
      syncSectionVisibility()
      rebuildSidebar()
      layoutAll()
    case .sidebar:
      rebuildSidebar()
      syncHeaderStats()
    case .feed:
      rebuildFeedRows()
      syncHeaderStats()
    case .preview:
      syncPreviewPane()
      refreshFeedSelectionHighlights()
    case .banner:
      syncBanner()
      layoutAll()
    case .thumbnail(let id):
      updateVisibleThumbnail(for: id)
    }
  }

  private func syncAll() {
    syncSectionVisibility()
    rebuildSidebar()
    syncHeaderStats()
    syncBanner()
    rebuildFeedRows()
    syncPreviewPane()
    layoutAll()
  }

  private func syncSectionVisibility() {
    let showingSettings = model.activeSection == .settings
    libraryContainer.isHidden = showingSettings
    if showingSettings {
      if settingsVC == nil {
        let vc = OrbitSettingsViewController(settings: model.settings) { [weak self] url in
          self?.model.revealInFinder(url)
        }
        addChild(vc)
        workspaceBackdrop.addSubview(vc.view)
        settingsVC = vc
      }
      settingsVC?.view.isHidden = false
      settingsVC?.refresh()
    } else {
      settingsVC?.view.isHidden = true
    }
  }

  private func rebuildSidebar() {
    sidebarDoc.subviews.forEach { $0.removeFromSuperview() }
    sidebarFooter.subviews.forEach { $0.removeFromSuperview() }

    let w: CGFloat = 204
    var y: CGFloat = 0

    func addNav(_ title: String, symbol: String, count: Int?, target: LibraryScope) {
      let selected = model.activeSection == .library && model.scope == target
      let row = SidebarNavButton(title: title, symbol: symbol, count: count, selected: selected)
      row.frame = NSRect(x: 0, y: y, width: w, height: 30)
      row.onPress = { [weak self] in self?.model.selectScope(target) }
      sidebarDoc.addSubview(row)
      y += 32
    }

    func addSectionHeading(_ title: String) {
      y += 12
      let lbl = NSTextField(labelWithString: title)
      lbl.attributedStringValue = NSAttributedString(
        string: title,
        attributes: [
          .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
          .foregroundColor: LibraryPalette.mutedText,
          .kern: 0.9,
        ]
      )
      lbl.frame = NSRect(x: 10, y: y, width: w - 20, height: 14)
      sidebarDoc.addSubview(lbl)
      y += 18
    }

    addNav("Home", symbol: "square.grid.2x2", count: model.stats?.totalItems, target: .all)
    addNav("Texts", symbol: "doc.text", count: model.stats?.textItems, target: .texts)
    addNav("Images", symbol: "photo", count: model.stats?.imageItems, target: .images)
    addNav("Pinned", symbol: "pin", count: model.stats?.pinnedItems, target: .pinned)

    addSectionHeading("CATEGORIES")
    for category in LibraryCategory.allCases where category != .images {
      addNav(category.displayName, symbol: category.symbolName, count: nil, target: .category(category))
    }

    if let apps = model.stats?.topApps, !apps.isEmpty {
      addSectionHeading("APPLICATIONS")
      for bucket in apps {
        let target = LibraryScope.app(bucket.bundleID)
        let selected = model.activeSection == .library && model.scope == target
        let row = SidebarNavButton(
          title: model.appDisplayName(for: bucket.bundleID),
          symbol: "app",
          appIcon: model.appInfos[bucket.bundleID]?.icon,
          count: bucket.count,
          selected: selected
        )
        row.frame = NSRect(x: 0, y: y, width: w, height: 29)
        row.onPress = { [weak self] in self?.model.selectScope(target) }
        sidebarDoc.addSubview(row)
        y += 31
      }
    }

    sidebarDoc.frame = NSRect(x: 0, y: 0, width: w, height: max(y + 12, sidebarScroll.bounds.height))

    var fy: CGFloat = 10
    func addFooter(_ title: String, symbol: String, selected: Bool, action: @escaping () -> Void) {
      let row = SidebarNavButton(title: title, symbol: symbol, selected: selected)
      row.frame = NSRect(x: 10, y: fy, width: w, height: 29)
      row.onPress = action
      sidebarFooter.addSubview(row)
      fy += 32
    }

    addFooter("Secure Text Folder…", symbol: "lock.doc", selected: false) { [weak self] in
      self?.model.chooseFolder(isImages: false)
    }
    addFooter("Saved Images Folder…", symbol: "folder.badge.plus", selected: false) { [weak self] in
      self?.model.chooseFolder(isImages: true)
    }
    addFooter("Settings", symbol: "gearshape", selected: model.activeSection == .settings) { [weak self] in
      self?.model.openSettingsSection()
    }
  }

  private func syncHeaderStats() {
    headingLabel.stringValue = model.scopeHeading
    let total = model.stats?.totalItems ?? 0
    let today = model.stats?.todayItems ?? 0
    let pinned = model.stats?.pinnedItems ?? 0
    var parts = ["\(total) clips", "\(today) today", "\(pinned) pinned"]
    if let bytes = model.stats?.storageBytes {
      parts.append("\(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)) on disk")
    }
    statsLabel.stringValue = parts.joined(separator: "  ·  ")
  }

  private func syncBanner() {
    guard let banner = model.statusBanner else {
      bannerView.isHidden = true
      return
    }
    bannerView.isHidden = false
    bannerIcon.image = NSImage(
      systemSymbolName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
      accessibilityDescription: nil
    )
    bannerIcon.contentTintColor = banner.isError ? .systemOrange : .systemGreen
    bannerText.stringValue = banner.message
    bannerRevealBtn.isHidden = banner.revealURL == nil
  }

  private func rebuildFeedRows() {
    var rows: [FeedRow] = []
    for group in model.groupedItems {
      rows.append(.header(group.title))
      for (index, item) in group.items.enumerated() {
        rows.append(.item(item, isLastInGroup: index + 1 == group.items.count))
      }
    }
    if model.nextCursor != nil {
      rows.append(.loadMore)
    }
    feedRows = rows
    feedEmptyView.isHidden = !model.items.isEmpty || model.isLoadingPage
    feedScroll.isHidden = model.items.isEmpty && !model.isLoadingPage
    feedTable.reloadData()
  }

  private func syncPreviewPane() {
    guard let item = model.selectedItem else {
      previewEmptyView.isHidden = false
      previewHeader.isHidden = true
      previewHeaderLine.isHidden = true
      previewTextScroll.isHidden = true
      previewImageView.isHidden = true
      previewImageView.setImage(nil)
      previewSpinner.stopAnimation(nil)
      previewFooterLine.isHidden = true
      previewFooter.isHidden = true
      return
    }

    previewEmptyView.isHidden = true
    previewHeader.isHidden = false
    previewHeaderLine.isHidden = false
    previewFooterLine.isHidden = false
    previewFooter.isHidden = false

    let isImage = item.panel == .images
    let category = LibraryCategory.classify(item)
    previewTypeLabel.stringValue = isImage ? "Image Preview" : "Text Preview"
    previewCatLabel.stringValue = category.displayName

    if let bundleID = item.sourceApp {
      previewAppIcon.isHidden = model.appInfos[bundleID]?.icon == nil
      previewAppIcon.setImage(model.appInfos[bundleID]?.icon)
      previewAppLabel.isHidden = false
      previewAppLabel.stringValue = model.appDisplayName(for: bundleID)
    } else {
      previewAppIcon.isHidden = true
      previewAppIcon.setImage(nil)
      previewAppLabel.isHidden = true
    }

    if model.isLoadingDetail && model.selectedTextPreview == nil && model.selectedImagePreview == nil {
      previewTextScroll.isHidden = true
      previewImageView.isHidden = true
      previewImageView.setImage(nil)
      previewSpinner.startAnimation(nil)
    } else if isImage {
      previewTextScroll.isHidden = true
      previewTextView.string = ""
      if let cgImage = model.selectedImagePreview {
        previewSpinner.stopAnimation(nil)
        previewImageView.isHidden = false
        previewImageView.setImage(cgImage)
      } else {
        previewImageView.isHidden = true
        previewImageView.setImage(nil)
        previewSpinner.startAnimation(nil)
      }
    } else {
      previewSpinner.stopAnimation(nil)
      previewImageView.isHidden = true
      previewImageView.setImage(nil)
      previewTextScroll.isHidden = false
      let text = model.selectedTextPreview ?? item.title
      let font: NSFont = category == .code
        ? .monospacedSystemFont(ofSize: 13, weight: .regular)
        : .systemFont(ofSize: 13.5)
      let paragraph = NSMutableParagraphStyle()
      paragraph.lineSpacing = 4
      previewTextView.textStorage?.setAttributedString(NSAttributedString(
        string: text,
        attributes: [
          .font: font,
          .foregroundColor: NSColor.white.withAlphaComponent(0.92),
          .paragraphStyle: paragraph,
        ]
      ))
      previewTextScroll.contentView.scroll(to: .zero)
    }

    var metaParts = [
      "Copied \(item.lastCopiedAt.formatted(date: .abbreviated, time: .shortened))",
      "Copies \(item.numberOfCopies)",
    ]
    if !isImage, let text = model.selectedTextPreview {
      metaParts.append("\(text.count) chars")
    }
    previewMetaLabel.stringValue = metaParts.joined(separator: "   ·   ")

    primarySaveBtn.setTitleText(
      isImage ? " Save Image" : " Save Secure .txt",
      symbol: isImage ? "square.and.arrow.down" : "lock.doc",
      textColor: LibraryPalette.darkInk
    )
    plainTextBtn.isHidden = isImage

    let folderURL = isImage
      ? model.settings.resolvedImageExportDirectory
      : ClipboardExporter.ownedSecureDirectory(for: model.settings.resolvedSecureTextExportDirectory)
    folderIcon.image = NSImage(systemSymbolName: isImage ? "photo.on.rectangle" : "lock.shield", accessibilityDescription: nil)
    folderPathLabel.stringValue = (folderURL.path as NSString).abbreviatingWithTildeInPath

    layoutPreviewCard()
  }

  private func refreshFeedSelectionHighlights() {
    for rowIndex in 0..<feedRows.count {
      guard case .item(let item, _) = feedRows[rowIndex],
            let cell = feedTable.view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? FeedClipCellView else {
        continue
      }
      cell.updateInteraction(selected: model.selectedID == item.id, hovered: hoveredRowIndex == rowIndex)
    }
  }

  private func updateVisibleThumbnail(for id: ItemID) {
    for rowIndex in 0..<feedRows.count {
      guard case .item(let item, _) = feedRows[rowIndex], item.id == id,
            let cell = feedTable.view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? FeedClipCellView else {
        continue
      }
      cell.updateThumbnail(model.thumbnail(for: item))
    }
  }

  private func layoutAll() {
    let bounds = view.bounds
    let sidebarW: CGFloat = 224
    sidebarView.frame = NSRect(x: 0, y: 0, width: sidebarW, height: bounds.height)
    sidebarDivider.frame = NSRect(x: sidebarW, y: 0, width: 1, height: bounds.height)
    workspaceBackdrop.frame = NSRect(x: sidebarW + 1, y: 0, width: max(0, bounds.width - sidebarW - 1), height: bounds.height)

    // Sidebar internal layout (leaves top room for macOS traffic lights)
    brandMark.frame = NSRect(x: 16, y: 38, width: 28, height: 19)
    brandTitle.frame = NSRect(x: 50, y: 36, width: 52, height: 22)
    brandBadge.frame = NSRect(x: 105, y: 38, width: 54, height: 19)
    brandBadgeLabel.frame = NSRect(x: 0, y: 2, width: 54, height: 15)

    let footerH: CGFloat = 116
    sidebarFooter.frame = NSRect(x: 0, y: bounds.height - footerH, width: sidebarW, height: footerH)
    sidebarFooterDivider.frame = NSRect(x: 0, y: bounds.height - footerH - 1, width: sidebarW, height: 1)
    let scrollTop: CGFloat = 74
    sidebarScroll.frame = NSRect(x: 10, y: scrollTop, width: sidebarW - 20, height: max(0, bounds.height - scrollTop - footerH - 8))

    // Settings child layout
    let padX: CGFloat = 24
    let padTop: CGFloat = 26
    let padBottom: CGFloat = 20
    let workBounds = workspaceBackdrop.bounds
    if let settingsVC {
      settingsVC.view.frame = NSRect(
        x: padX + 4,
        y: padTop,
        width: max(0, workBounds.width - (padX + 4) * 2),
        height: max(0, workBounds.height - padTop - padBottom)
      )
    }

    // Library workspace layout
    libraryContainer.frame = NSRect(
      x: padX,
      y: padTop,
      width: max(0, workBounds.width - padX * 2),
      height: max(0, workBounds.height - padTop - padBottom)
    )
    let lw = libraryContainer.bounds.width
    let lh = libraryContainer.bounds.height

    let exportW: CGFloat = 104
    exportViewBtn.frame = NSRect(x: max(0, lw - exportW), y: 6, width: exportW, height: 30)
    headingLabel.frame = NSRect(x: 0, y: 0, width: max(120, lw - exportW - 12), height: 28)
    statsLabel.frame = NSRect(x: 0, y: 31, width: max(120, lw - exportW - 12), height: 17)

    var splitTop: CGFloat = 62
    if !bannerView.isHidden {
      bannerView.frame = NSRect(x: 0, y: splitTop, width: lw, height: 36)
      bannerIcon.frame = NSRect(x: 12, y: 10, width: 16, height: 16)
      let revealW: CGFloat = bannerRevealBtn.isHidden ? 0 : 108
      if revealW > 0 {
        bannerRevealBtn.frame = NSRect(x: lw - revealW - 10, y: 6, width: revealW, height: 24)
      }
      bannerText.frame = NSRect(x: 36, y: 9, width: max(80, lw - 48 - revealW), height: 18)
      splitTop += 46
    }

    // Exact 50/50 split between feed (left) and preview (right)
    let gutter: CGFloat = 18
    let splitH = max(120, lh - splitTop)
    let leftW = max(320, floor((lw - gutter) / 2))
    let rightX = leftW + gutter
    let rightW = max(320, lw - rightX)

    searchBox.frame = NSRect(x: 0, y: splitTop, width: leftW, height: 36)
    searchIcon.frame = NSRect(x: 12, y: 10, width: 15, height: 15)
    searchClearBtn.frame = NSRect(x: leftW - 28, y: 8, width: 20, height: 20)
    searchField.frame = NSRect(x: 34, y: 9, width: max(80, leftW - 66), height: 19)

    let feedTop = splitTop + 48
    let feedRect = NSRect(x: 0, y: feedTop, width: leftW, height: max(80, lh - feedTop))
    feedScroll.frame = feedRect
    feedTable.tableColumns.first?.width = max(120, leftW - 2)
    feedEmptyView.frame = feedRect
    feedEmptyMark.frame = NSRect(x: floor((feedRect.width - 42) / 2), y: floor(feedRect.height / 2) - 34, width: 42, height: 28)
    feedEmptyLabel.frame = NSRect(x: 16, y: floor(feedRect.height / 2) + 4, width: max(0, feedRect.width - 32), height: 20)

    previewCard.frame = NSRect(x: rightX, y: splitTop, width: rightW, height: splitH)
    layoutPreviewCard()
  }

  private func layoutPreviewCard() {
    let pw = previewCard.bounds.width
    let ph = previewCard.bounds.height
    guard pw > 0, ph > 0 else { return }

    previewEmptyView.frame = previewCard.bounds
    previewEmptyMark.frame = NSRect(x: floor((pw - 62) / 2), y: floor(ph / 2) - 56, width: 62, height: 40)
    previewEmptyTitle.frame = NSRect(x: 24, y: floor(ph / 2) - 4, width: pw - 48, height: 20)
    previewEmptySubtitle.frame = NSRect(x: 40, y: floor(ph / 2) + 22, width: max(80, pw - 80), height: 40)

    let headerH: CGFloat = 48
    let footerH: CGFloat = 114
    previewHeader.frame = NSRect(x: 0, y: 0, width: pw, height: headerH)
    previewAccentDot.frame = NSRect(x: 18, y: 21, width: 6, height: 6)
    let typeW = ceil(previewTypeLabel.intrinsicContentSize.width) + 2
    previewTypeLabel.frame = NSRect(x: 31, y: 15, width: typeW, height: 18)
    let catW = ceil(previewCatLabel.intrinsicContentSize.width) + 16
    previewCatPill.frame = NSRect(x: 31 + typeW + 10, y: 15, width: catW, height: 18)
    previewCatLabel.frame = NSRect(x: 0, y: 2, width: catW, height: 14)

    let appNameW = min(160, ceil(previewAppLabel.intrinsicContentSize.width) + 4)
    previewAppLabel.frame = NSRect(x: pw - 18 - appNameW, y: 16, width: appNameW, height: 16)
    previewAppIcon.frame = NSRect(x: previewAppLabel.frame.minX - 19, y: 17, width: 14, height: 14)

    previewHeaderLine.frame = NSRect(x: 0, y: headerH, width: pw, height: 1)

    let bodyY = headerH + 1
    let bodyH = max(80, ph - bodyY - footerH - 1)
    let bodyRect = NSRect(x: 0, y: bodyY, width: pw, height: bodyH)
    if previewTextScroll.frame != bodyRect { previewTextScroll.frame = bodyRect }
    let contentWidth = previewTextScroll.contentSize.width
    if previewTextView.frame.width != contentWidth {
      previewTextView.setFrameSize(NSSize(width: contentWidth, height: previewTextView.frame.height))
      previewTextView.textContainer?.containerSize = NSSize(width: contentWidth, height: CGFloat.greatestFiniteMagnitude)
    }
    previewImageView.frame = NSRect(x: 18, y: bodyY + 18, width: max(40, pw - 36), height: max(40, bodyH - 36))
    previewSpinner.frame = NSRect(x: floor((pw - 16) / 2), y: bodyY + floor((bodyH - 16) / 2), width: 16, height: 16)

    previewFooterLine.frame = NSRect(x: 0, y: ph - footerH - 1, width: pw, height: 1)
    previewFooter.frame = NSRect(x: 0, y: ph - footerH, width: pw, height: footerH)

    previewMetaLabel.frame = NSRect(x: 18, y: 13, width: max(80, pw - 36), height: 16)

    let btnY: CGFloat = 39
    let btnH: CGFloat = 34
    let spacing: CGFloat = 8
    var rightEdge = pw - 18
    if !plainTextBtn.isHidden {
      let w: CGFloat = 82
      plainTextBtn.frame = NSRect(x: rightEdge - w, y: btnY, width: w, height: btnH)
      rightEdge -= w + spacing
    }
    let copyW: CGFloat = 62
    copyPreviewBtn.frame = NSRect(x: rightEdge - copyW, y: btnY, width: copyW, height: btnH)
    rightEdge -= copyW + spacing
    let saveAsW: CGFloat = 80
    saveAsBtn.frame = NSRect(x: rightEdge - saveAsW, y: btnY, width: saveAsW, height: btnH)
    rightEdge -= saveAsW + spacing
    primarySaveBtn.frame = NSRect(x: 18, y: btnY, width: max(120, rightEdge - 18), height: btnH)

    let folderY: CGFloat = 85
    folderIcon.frame = NSRect(x: 18, y: folderY + 2, width: 13, height: 13)
    folderRevealBtn.frame = NSRect(x: pw - 18 - 44, y: folderY, width: 44, height: 18)
    folderChangeBtn.frame = NSRect(x: folderRevealBtn.frame.minX - 58, y: folderY, width: 54, height: 18)
    folderPathLabel.frame = NSRect(x: 36, y: folderY + 1, width: max(60, folderChangeBtn.frame.minX - 42), height: 16)
  }

  // MARK: - Search Field Delegate

  func controlTextDidChange(_ obj: Notification) {
    let text = searchField.stringValue
    searchClearBtn.isHidden = text.isEmpty
    model.updateQuery(text)
  }

  // MARK: - Feed Table DataSource & Delegate

  func numberOfRows(in tableView: NSTableView) -> Int {
    feedRows.count
  }

  func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
    switch feedRows[row] {
    case .header: return 28
    case .item(let item, _): return item.panel == .images ? 68 : 60
    case .loadMore: return 46
    }
  }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    switch feedRows[row] {
    case .header(let title):
      let id = NSUserInterfaceItemIdentifier("HeaderCell")
      let cell = (tableView.makeView(withIdentifier: id, owner: self) as? FeedHeaderCellView) ?? {
        let v = FeedHeaderCellView()
        v.identifier = id
        return v
      }()
      cell.configure(title: title)
      return cell

    case .item(let item, let isLast):
      let id = NSUserInterfaceItemIdentifier("ClipCell")
      let cell = (tableView.makeView(withIdentifier: id, owner: self) as? FeedClipCellView) ?? {
        let v = FeedClipCellView()
        v.identifier = id
        return v
      }()
      let appInfo = item.sourceApp.flatMap { model.appInfos[$0] }
      let appName = item.sourceApp.map { model.appDisplayName(for: $0) }
      cell.configure(
        item: item,
        appName: appName,
        appIcon: appInfo?.icon,
        thumbnail: model.thumbnail(for: item),
        selected: model.selectedID == item.id,
        hovered: hoveredRowIndex == row,
        showSeparator: !isLast
      )
      cell.onCopy = { [weak self] in self?.model.copy(item) }
      cell.onSave = { [weak self] in
        guard let self else { return }
        Task {
          if item.panel == .images {
            _ = await self.model.saveImageToFolder(item)
          } else {
            _ = await self.model.saveTextToSecureFolder(item)
          }
        }
      }
      cell.onTogglePin = { [weak self] in self?.model.togglePin(item) }
      cell.onMoreMenu = { [weak self] anchor in
        guard let self else { return }
        let menu = self.buildMenu(for: item)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 2), in: anchor)
      }
      return cell

    case .loadMore:
      let id = NSUserInterfaceItemIdentifier("LoadMoreCell")
      let cell = (tableView.makeView(withIdentifier: id, owner: self) as? FeedLoadMoreCellView) ?? {
        let v = FeedLoadMoreCellView()
        v.identifier = id
        return v
      }()
      cell.configure(loading: model.isLoadingMore)
      cell.onLoadMore = { [weak self] in self?.model.loadMore() }
      return cell
    }
  }

  @objc private func clickedFeedRow() {
    let row = feedTable.clickedRow
    guard row >= 0, row < feedRows.count else { return }
    if case .item(let item, _) = feedRows[row] {
      model.selectItem(item)
    }
  }

  private func handleFeedHover(_ row: Int?) {
    let previous = hoveredRowIndex
    hoveredRowIndex = row
    for idx in [previous, row].compactMap({ $0 }) where idx >= 0 && idx < feedRows.count {
      if case .item(let item, _) = feedRows[idx],
         let cell = feedTable.view(atColumn: 0, row: idx, makeIfNecessary: false) as? FeedClipCellView {
        cell.updateInteraction(selected: model.selectedID == item.id, hovered: hoveredRowIndex == idx)
      }
    }
    if let row, row >= 0, row < feedRows.count, case .item(let item, _) = feedRows[row] {
      model.hoverItem(item)
    }
  }

  private func contextMenu(forRow row: Int) -> NSMenu? {
    guard row >= 0, row < feedRows.count, case .item(let item, _) = feedRows[row] else { return nil }
    return buildMenu(for: item)
  }

  private func buildMenu(for item: ItemSummary) -> NSMenu {
    let menu = NSMenu()
    menu.addItem(makeMenuItem("Copy") { [weak self] in self?.model.copy(item) })
    if item.panel == .text {
      menu.addItem(makeMenuItem("Copy as Plain Text") { [weak self] in self?.model.copy(item, plainText: true) })
      menu.addItem(.separator())
      menu.addItem(makeMenuItem("Save to Secure .txt Folder") { [weak self] in
        guard let self else { return }
        Task { _ = await self.model.saveTextToSecureFolder(item) }
      })
      menu.addItem(makeMenuItem("Save Text As…") { [weak self] in self?.model.saveTextAs(item) })
    } else {
      menu.addItem(.separator())
      menu.addItem(makeMenuItem("Save Image to Default Folder") { [weak self] in
        guard let self else { return }
        Task { _ = await self.model.saveImageToFolder(item) }
      })
      menu.addItem(makeMenuItem("Save Image As…") { [weak self] in self?.model.saveImageAs(item) })
    }
    menu.addItem(.separator())
    menu.addItem(makeMenuItem(item.isPinned ? "Unpin" : "Pin") { [weak self] in self?.model.togglePin(item) })
    menu.addItem(makeMenuItem("Delete") { [weak self] in self?.model.delete(item) })
    return menu
  }

  private func makeMenuItem(_ title: String, action: @escaping () -> Void) -> NSMenuItem {
    let box = MenuActionBox(action)
    let item = NSMenuItem(title: title, action: #selector(MenuActionBox.invoke), keyEquivalent: "")
    item.target = box
    item.representedObject = box
    return item
  }

  func teardown() {
    model.onChange = nil
    feedTable.onHoverRow = nil
    feedTable.onContextMenuForRow = nil
    feedTable.dataSource = nil
    feedTable.delegate = nil
    feedTable.enumerateAvailableRowViews { rowView, _ in
      (rowView.view(atColumn: 0) as? FeedClipCellView)?.clearResources()
    }
    feedRows.removeAll()
    previewImageView.setImage(nil)
    previewAppIcon.setImage(nil)
    previewTextView.string = ""
    sidebarDoc.subviews.forEach { $0.removeFromSuperview() }
    sidebarFooter.subviews.forEach { $0.removeFromSuperview() }
    settingsVC?.view.removeFromSuperview()
    settingsVC?.removeFromParent()
    settingsVC = nil
  }
}

@MainActor
private final class MenuActionBox: NSObject {
  private let block: () -> Void
  init(_ block: @escaping () -> Void) { self.block = block }
  @objc func invoke() { block() }
}
