import AppKit
import ClipCore
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Top-level section displayed in the Orbit Library window.
enum LibrarySection: Equatable {
  case library
  case settings
}

/// Full-window Orbit Library (minimal orbital dark theme, 50/50 chronological feed & live hover
/// preview, category & app browsing, embedded Settings, and one-click secure `.txt` / image export).
///
/// The entire window, SwiftUI hierarchy, view model, and local caches are destroyed in
/// `windowWillClose` so Orbit keeps its low idle footprint when closed.
@MainActor
final class LibraryWindow: NSObject, NSWindowDelegate {
  static let minimumContentSize = NSSize(width: 1020, height: 640)
  static let targetContentSize = NSSize(width: 1340, height: 820)

  private var window: NSWindow?
  private var model: LibraryViewModel?

  var isOpen: Bool { window?.isVisible == true }
  var activeWindow: NSWindow? { window }
  var activeModel: LibraryViewModel? { model }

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
      let hosting = NSHostingController(rootView: OrbitLibraryRootView(model: viewModel))
      // Prevent SwiftUI's intrinsic sizing from shrinking the NSWindow down to its minimum size.
      hosting.sizingOptions = []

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
      window.backgroundColor = NSColor(srgbRed: 0.055, green: 0.060, blue: 0.082, alpha: 1)
      window.contentMinSize = Self.minimumContentSize
      window.isReleasedWhenClosed = false
      window.delegate = self
      window.contentViewController = hosting
      window.setContentSize(initialSize)
      window.center()

      self.model = viewModel
      self.window = window
      if section == .settings {
        viewModel.openSettingsSection()
      }
      viewModel.reloadAll()
    } else {
      if section == .settings {
        model?.openSettingsSection()
      } else {
        model?.activeSection = .library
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
    model?.teardown()
    window?.contentViewController = nil
    window?.contentView = nil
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
@Observable
final class LibraryViewModel {
  struct AppBadgeInfo: Sendable {
    let name: String
    let icon: NSImage?
  }

  struct StatusBanner: Equatable {
    let message: String
    let revealURL: URL?
    let isError: Bool
  }

  struct DayGroup: Identifiable {
    let id: String
    let title: String
    let items: [ItemSummary]
  }

  private let store: ClipStore
  let settings: AppSettings
  private let onCopy: (ItemID, Bool) -> Void
  private let onStoreMutated: () -> Void
  let onOpenSettings: () -> Void

  var activeSection: LibrarySection
  var scope: LibraryScope = .all
  var query = ""
  var items: [ItemSummary] = []
  var nextCursor: PageCursor?
  var stats: LibraryStats?
  var selectedID: ItemID?
  var selectedTextPreview: String?
  var selectedImagePreview: NSImage?
  var isLoadingPage = false
  var isLoadingMore = false
  var isLoadingDetail = false
  var statusBanner: StatusBanner?
  var appInfos: [String: AppBadgeInfo] = [:]

  @ObservationIgnored private let thumbnailCache: NSCache<NSString, NSImage> = {
    let cache = NSCache<NSString, NSImage>()
    cache.totalCostLimit = 12 * 1_024 * 1_024
    return cache
  }()
  @ObservationIgnored private let textPreviewCache: NSCache<NSString, NSString> = {
    let cache = NSCache<NSString, NSString>()
    cache.countLimit = 24
    return cache
  }()
  @ObservationIgnored private let imagePreviewCache: NSCache<NSString, NSImage> = {
    let cache = NSCache<NSString, NSImage>()
    cache.countLimit = 8
    cache.totalCostLimit = 8 * 1_024 * 1_024
    return cache
  }()
  @ObservationIgnored private var thumbnailTasks: [ItemID: Task<Void, Never>] = [:]
  @ObservationIgnored private var thumbnailVersion = 0
  var thumbnailSignal = 0

  @ObservationIgnored private var pageTask: Task<Void, Never>?
  @ObservationIgnored private var statsTask: Task<Void, Never>?
  @ObservationIgnored private var refreshTask: Task<Void, Never>?
  @ObservationIgnored private var detailTask: Task<Void, Never>?
  @ObservationIgnored private var hoverDebounceTask: Task<Void, Never>?
  @ObservationIgnored private var searchDebounceTask: Task<Void, Never>?
  @ObservationIgnored private var appLookupTask: Task<Void, Never>?
  @ObservationIgnored private var bannerTask: Task<Void, Never>?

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
    activeSection = .settings
    settings.refreshRuleStatuses()
    settings.refreshLoginPreference()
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
        // Keep the 50% preview pane immediately useful by pre-selecting the top clip.
        if selectedID == nil, let first = loaded.items.first {
          selectItem(first)
        }
      }
    }
  }

  func loadMore() {
    guard !isLoadingPage, !isLoadingMore, let cursor = nextCursor else { return }
    isLoadingMore = true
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
      return
    }
    if applyCachedPreview(for: item) {
      isLoadingDetail = false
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
          let nsImage = NSImage(
            cgImage: cgImage,
            size: NSSize(width: CGFloat(cgImage.width) / 2, height: CGFloat(cgImage.height) / 2)
          )
          imagePreviewCache.setObject(nsImage, forKey: key, cost: cgImage.width * cgImage.height * 4)
          selectedImagePreview = nsImage
        } else {
          selectedImagePreview = nil
        }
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
      }
    }
  }

  func thumbnail(for item: ItemSummary) -> NSImage? {
    guard item.panel == .images else { return nil }
    let key = item.id.rawValue as NSString
    if let cached = thumbnailCache.object(forKey: key) { return cached }
    if thumbnailTasks[item.id] == nil {
      let id = item.id
      let store = self.store
      thumbnailTasks[id] = Task { [weak self] in
        let image: CGImage? = await Task.detached(priority: .utility) {
          guard let url = try? store.thumbnailURL(id) else { return nil }
          return Self.decodeThumbnail(at: url)
        }.value
        guard !Task.isCancelled, let self else { return }
        thumbnailTasks.removeValue(forKey: id)
        if let image {
          let nsImage = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
          thumbnailCache.setObject(nsImage, forKey: key, cost: image.width * image.height * 4)
          thumbnailVersion &+= 1
          thumbnailSignal = thumbnailVersion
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
    bannerTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(5))
      guard !Task.isCancelled else { return }
      self?.statusBanner = nil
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
    }
  }

  /// Resolves app display name + rasterizes a tiny 16×16 (@2x = 32 px) standalone bitmap icon
  /// off the main thread so multi-resolution IconServices images are never retained in memory.
  private nonisolated static func lookupAppInfo(bundleID: String) -> AppBadgeInfo {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
      let fallback = bundleID.split(separator: ".").last.map(String.init) ?? bundleID
      return AppBadgeInfo(name: fallback, icon: nil)
    }
    let name = (FileManager.default.displayName(atPath: url.path) as NSString).deletingPathExtension
    let rawIcon = NSWorkspace.shared.icon(forFile: url.path)
    let small = rasterizeIcon(rawIcon, points: 16, scale: 2)
    return AppBadgeInfo(name: name.isEmpty ? bundleID : name, icon: small)
  }

  private nonisolated static func rasterizeIcon(_ image: NSImage, points: CGFloat, scale: Int) -> NSImage? {
    let px = Int(points) * scale
    guard let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: px,
      pixelsHigh: px,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: px * 4,
      bitsPerPixel: 32
    ) else { return nil }
    rep.size = NSSize(width: points, height: points)
    NSGraphicsContext.saveGraphicsState()
    if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
      NSGraphicsContext.current = ctx
      ctx.imageInterpolation = .high
      image.draw(in: NSRect(x: 0, y: 0, width: points, height: points), from: .zero, operation: .copy, fraction: 1)
    }
    NSGraphicsContext.restoreGraphicsState()
    let output = NSImage(size: NSSize(width: points, height: points))
    output.addRepresentation(rep)
    return output
  }

  private nonisolated static func decodeThumbnail(at url: URL) -> CGImage? {
    autoreleasepool {
      let options = [kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true] as CFDictionary
      guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
      return CGImageSourceCreateImageAtIndex(source, 0, options)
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

// MARK: - Minimal Orbital Dark Theme

enum LibraryTheme {
  static let sidebar = Color(red: 0.043, green: 0.047, blue: 0.066)
  static let canvas = Color(red: 0.055, green: 0.060, blue: 0.082)
  static let card = Color(red: 0.082, green: 0.089, blue: 0.120)
  static let cardElevated = Color(red: 0.108, green: 0.117, blue: 0.156)
  static let floatingPill = Color(red: 0.075, green: 0.082, blue: 0.114).opacity(0.95)
  static let border = Color(red: 0.68, green: 0.74, blue: 0.96).opacity(0.11)
  static let borderStrong = Color(red: 0.68, green: 0.74, blue: 0.96).opacity(0.20)
  static let subtleText = Color(red: 0.80, green: 0.84, blue: 0.95).opacity(0.62)
  static let mutedText = Color(red: 0.74, green: 0.79, blue: 0.92).opacity(0.42)
  static let selectedFill = Color(red: 0.56, green: 0.66, blue: 1.0).opacity(0.15)
  static let selectedBorder = Color(red: 0.64, green: 0.74, blue: 1.0).opacity(0.32)
  static let hoverFill = Color(red: 0.66, green: 0.74, blue: 1.0).opacity(0.065)
  static let accent = Color(red: 0.66, green: 0.76, blue: 1.0)
  static let ringViolet = Color(red: 0.75, green: 0.66, blue: 0.98)
}

/// Brand emblem for Orbit: automatically adopts Bunny's bundled `MenuBarIcon` template asset
/// when present in the app bundle, and falls back to a crisp vector Saturn-rings mark.
private struct OrbitBrandMark: View {
  var size: CGFloat = 20

  var body: some View {
    if let bundled = NSImage(named: NSImage.Name("MenuBarIcon")) {
      Image(nsImage: bundled)
        .renderingMode(.template)
        .resizable()
        .scaledToFit()
        .frame(height: size * 0.78)
        .foregroundStyle(
          LinearGradient(
            colors: [.white, LibraryTheme.accent],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
          )
        )
    } else {
      OrbitSaturnGlyph(size: size)
    }
  }
}

/// Pure-SwiftUI vector Saturn-rings mark (zero image allocations, zero animation overhead).
private struct OrbitSaturnGlyph: View {
  let size: CGFloat

  var body: some View {
    ZStack {
      // Back orbital ring arc
      Ellipse()
        .stroke(
          LinearGradient(
            colors: [LibraryTheme.accent.opacity(0.85), LibraryTheme.ringViolet.opacity(0.65)],
            startPoint: .leading,
            endPoint: .trailing
          ),
          lineWidth: max(1.3, size * 0.085)
        )
        .frame(width: size * 1.48, height: size * 0.50)
        .rotationEffect(.degrees(-22))

      // Planet core with subtle cutout rim
      Circle()
        .fill(LibraryTheme.sidebar)
        .frame(width: size * 0.72, height: size * 0.72)

      Circle()
        .fill(
          LinearGradient(
            colors: [.white, LibraryTheme.accent.opacity(0.9)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
          )
        )
        .frame(width: size * 0.56, height: size * 0.56)

      // Foreground Saturn ring sweep across the planet
      Ellipse()
        .trim(from: 0.04, to: 0.46)
        .stroke(
          LinearGradient(
            colors: [LibraryTheme.accent, .white.opacity(0.95)],
            startPoint: .leading,
            endPoint: .trailing
          ),
          style: StrokeStyle(lineWidth: max(1.5, size * 0.10), lineCap: .round)
        )
        .frame(width: size * 1.48, height: size * 0.50)
        .rotationEffect(.degrees(-22))

      // Small orbiting moon dot
      Circle()
        .fill(LibraryTheme.ringViolet)
        .frame(width: max(2.6, size * 0.16), height: max(2.6, size * 0.16))
        .offset(x: size * 0.56, y: -size * 0.28)
    }
    .frame(width: size * 1.55, height: size)
  }
}

/// Quiet, static deep-space ambient backdrop (zero timers, zero continuous redraws).
private struct OrbitalCanvasBackdrop: View {
  var body: some View {
    ZStack {
      LibraryTheme.canvas
      RadialGradient(
        colors: [
          LibraryTheme.ringViolet.opacity(0.065),
          LibraryTheme.accent.opacity(0.03),
          Color.clear,
        ],
        center: UnitPoint(x: 0.88, y: 0.06),
        startRadius: 20,
        endRadius: 520
      )
      RadialGradient(
        colors: [
          LibraryTheme.accent.opacity(0.035),
          Color.clear,
        ],
        center: UnitPoint(x: 0.12, y: 0.92),
        startRadius: 10,
        endRadius: 380
      )
    }
    .ignoresSafeArea(.all)
    .allowsHitTesting(false)
  }
}

// MARK: - Root Layout

private struct OrbitLibraryRootView: View {
  @Bindable var model: LibraryViewModel

  var body: some View {
    HStack(spacing: 0) {
      LibrarySidebar(model: model)
        .frame(width: 224)
        .background(LibraryTheme.sidebar.ignoresSafeArea())

      Rectangle()
        .fill(LibraryTheme.border)
        .frame(width: 1)
        .ignoresSafeArea()

      ZStack {
        OrbitalCanvasBackdrop()

        Group {
          if model.activeSection == .settings {
            OrbitSettingsSectionView(
              settings: model.settings,
              onRevealFolder: model.revealInFinder
            )
            .padding(.top, 26)
            .padding(.horizontal, 28)
            .padding(.bottom, 20)
          } else {
            LibrarySplitWorkspace(model: model)
              .padding(.top, 24)
              .padding(.horizontal, 24)
              .padding(.bottom, 20)
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .background(LibraryTheme.canvas.ignoresSafeArea())
    .frame(minWidth: LibraryWindow.minimumContentSize.width, minHeight: LibraryWindow.minimumContentSize.height)
    .preferredColorScheme(.dark)
  }
}

// MARK: - Sidebar

private struct LibrarySidebar: View {
  @Bindable var model: LibraryViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // Brand header (leaves room for macOS traffic lights)
      HStack(spacing: 9) {
        OrbitBrandMark(size: 19)
        Text("Orbit")
          .font(.system(size: 17, weight: .bold))
          .foregroundStyle(.white)
          .lineLimit(1)
        Text("Library")
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundStyle(LibraryTheme.accent)
          .padding(.horizontal, 7)
          .padding(.vertical, 2)
          .background(Capsule().fill(LibraryTheme.selectedFill))
          .overlay(Capsule().stroke(LibraryTheme.selectedBorder, lineWidth: 1))
          .lineLimit(1)
          .fixedSize(horizontal: true, vertical: false)
        Spacer(minLength: 0)
      }
      .padding(.top, 38)
      .padding(.horizontal, 16)
      .padding(.bottom, 16)

      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          VStack(spacing: 2) {
            sidebarRow(title: "Home", symbol: "square.grid.2x2", count: model.stats?.totalItems, target: .all)
            sidebarRow(title: "Texts", symbol: "doc.text", count: model.stats?.textItems, target: .texts)
            sidebarRow(title: "Images", symbol: "photo", count: model.stats?.imageItems, target: .images)
            sidebarRow(title: "Pinned", symbol: "pin", count: model.stats?.pinnedItems, target: .pinned)
          }

          VStack(alignment: .leading, spacing: 4) {
            sectionTitle("CATEGORIES")
            ForEach(LibraryCategory.allCases.filter { $0 != .images }) { category in
              sidebarRow(
                title: category.displayName,
                symbol: category.symbolName,
                count: nil,
                target: .category(category)
              )
            }
          }

          if let apps = model.stats?.topApps, !apps.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
              sectionTitle("APPLICATIONS")
              ForEach(apps) { bucket in
                appSidebarRow(bucket: bucket)
              }
            }
          }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 16)
      }

      Rectangle()
        .fill(LibraryTheme.border)
        .frame(height: 1)

      VStack(alignment: .leading, spacing: 3) {
        footerButton(title: "Secure Text Folder…", symbol: "lock.doc", isSelected: false) {
          model.chooseFolder(isImages: false)
        }
        footerButton(title: "Saved Images Folder…", symbol: "folder.badge.plus", isSelected: false) {
          model.chooseFolder(isImages: true)
        }
        footerButton(title: "Settings", symbol: "gearshape", isSelected: model.activeSection == .settings) {
          model.openSettingsSection()
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 12)
    }
  }

  private func sectionTitle(_ text: String) -> some View {
    Text(text)
      .font(.system(size: 10, weight: .semibold))
      .tracking(0.9)
      .foregroundStyle(LibraryTheme.mutedText)
      .padding(.horizontal, 10)
      .padding(.bottom, 2)
  }

  private func sidebarRow(title: String, symbol: String, count: Int?, target: LibraryScope) -> some View {
    let selected = model.activeSection == .library && model.scope == target
    return Button {
      model.selectScope(target)
    } label: {
      HStack(spacing: 9) {
        Image(systemName: symbol)
          .font(.system(size: 13))
          .frame(width: 16)
          .foregroundStyle(selected ? LibraryTheme.accent : LibraryTheme.subtleText)
        Text(title)
          .font(.system(size: 13, weight: selected ? .semibold : .regular))
          .foregroundStyle(selected ? .white : Color.white.opacity(0.82))
          .lineLimit(1)
          .truncationMode(.tail)
        Spacer(minLength: 4)
        if let count, count > 0 {
          Text("\(count)")
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(selected ? LibraryTheme.accent : LibraryTheme.mutedText)
            .fixedSize(horizontal: true, vertical: false)
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(selected ? LibraryTheme.selectedFill : .clear)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .stroke(selected ? LibraryTheme.selectedBorder : .clear, lineWidth: 1)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private func appSidebarRow(bucket: LibraryAppBucket) -> some View {
    let target = LibraryScope.app(bucket.bundleID)
    let selected = model.activeSection == .library && model.scope == target
    let info = model.appInfos[bucket.bundleID]
    return Button {
      model.selectScope(target)
    } label: {
      HStack(spacing: 9) {
        if let icon = info?.icon {
          Image(nsImage: icon)
            .resizable()
            .frame(width: 15, height: 15)
        } else {
          Image(systemName: "app")
            .font(.system(size: 12))
            .frame(width: 15, height: 15)
            .foregroundStyle(LibraryTheme.subtleText)
        }
        Text(model.appDisplayName(for: bucket.bundleID))
          .font(.system(size: 13, weight: selected ? .semibold : .regular))
          .foregroundStyle(selected ? .white : Color.white.opacity(0.82))
          .lineLimit(1)
          .truncationMode(.tail)
        Spacer(minLength: 4)
        Text("\(bucket.count)")
          .font(.system(size: 11, design: .monospaced))
          .foregroundStyle(selected ? LibraryTheme.accent : LibraryTheme.mutedText)
          .fixedSize(horizontal: true, vertical: false)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(selected ? LibraryTheme.selectedFill : .clear)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .stroke(selected ? LibraryTheme.selectedBorder : .clear, lineWidth: 1)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private func footerButton(title: String, symbol: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 9) {
        Image(systemName: symbol)
          .font(.system(size: 13))
          .frame(width: 16)
          .foregroundStyle(isSelected ? LibraryTheme.accent : LibraryTheme.subtleText)
        Text(title)
          .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
          .foregroundStyle(isSelected ? .white : Color.white.opacity(0.78))
          .lineLimit(1)
          .truncationMode(.tail)
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6.5)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(isSelected ? LibraryTheme.selectedFill : .clear)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .stroke(isSelected ? LibraryTheme.selectedBorder : .clear, lineWidth: 1)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }
}

// MARK: - 50/50 Split Workspace

private struct LibrarySplitWorkspace: View {
  @Bindable var model: LibraryViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      // Top header bar with inline orbital stats strip
      HStack(alignment: .center, spacing: 12) {
        VStack(alignment: .leading, spacing: 4) {
          Text(model.scopeHeading)
            .font(.system(size: 23, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)

          HStack(spacing: 12) {
            statBadge(value: "\(model.stats?.totalItems ?? 0)", label: "clips")
            statDot
            statBadge(value: "\(model.stats?.todayItems ?? 0)", label: "today")
            statDot
            statBadge(value: "\(model.stats?.pinnedItems ?? 0)", label: "pinned")
            if let bytes = model.stats?.storageBytes {
              statDot
              statBadge(
                value: ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file),
                label: "on disk"
              )
            }
          }
        }

        Spacer(minLength: 12)

        Button {
          Task { _ = await model.exportCurrentViewToSecureText() }
        } label: {
          Label("Export .txt", systemImage: "lock.doc")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(0.92))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(LibraryTheme.card))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(LibraryTheme.borderStrong, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .help("Export all loaded text clips in this view into a 0600 secure .txt file")
      }

      // Status toast banner
      if let banner = model.statusBanner {
        HStack(spacing: 10) {
          Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
            .foregroundStyle(banner.isError ? .orange : .green)
          Text(banner.message)
            .font(.system(size: 12.5))
            .foregroundStyle(.white)
            .lineLimit(1)
          Spacer()
          if let url = banner.revealURL {
            Button("Reveal in Finder") {
              model.revealInFinder(url)
            }
            .font(.system(size: 12, weight: .medium))
            .buttonStyle(.plain)
            .foregroundStyle(LibraryTheme.accent)
          }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(LibraryTheme.cardElevated))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(LibraryTheme.borderStrong, lineWidth: 1))
      }

      // True 50/50 split: left half = copied feed, right half = spacious hover preview
      GeometryReader { geo in
        let gutter: CGFloat = 18
        let halfWidth = max(320, floor((geo.size.width - gutter) / 2))
        HStack(alignment: .top, spacing: gutter) {
          LibraryFeedColumn(model: model)
            .frame(width: halfWidth, height: geo.size.height, alignment: .topLeading)

          LibraryPreviewPane(model: model)
            .frame(width: max(320, geo.size.width - halfWidth - gutter), height: geo.size.height, alignment: .topLeading)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  private func statBadge(value: String, label: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 4) {
      Text(value)
        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
        .foregroundStyle(.white.opacity(0.9))
      Text(label)
        .font(.system(size: 12))
        .foregroundStyle(LibraryTheme.subtleText)
    }
    .lineLimit(1)
    .fixedSize(horizontal: true, vertical: false)
  }

  private var statDot: some View {
    Circle()
      .fill(LibraryTheme.mutedText)
      .frame(width: 2.5, height: 2.5)
  }
}

// MARK: - Left 50%: Search & Chronological Feed

private struct LibraryFeedColumn: View {
  @Bindable var model: LibraryViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      // Search input
      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass")
          .font(.system(size: 13))
          .foregroundStyle(LibraryTheme.subtleText)
        TextField("Search clipboard history…", text: Binding(
          get: { model.query },
          set: { model.updateQuery($0) }
        ))
        .textFieldStyle(.plain)
        .font(.system(size: 13.5))
        .foregroundStyle(.white)
        if !model.query.isEmpty {
          Button {
            model.updateQuery("")
          } label: {
            Image(systemName: "xmark.circle.fill")
              .foregroundStyle(LibraryTheme.subtleText)
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 9)
      .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(LibraryTheme.card))
      .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))

      // Chronological grouped feed
      if model.isLoadingPage && model.items.isEmpty {
        Spacer()
        HStack {
          Spacer()
          ProgressView().controlSize(.small)
          Spacer()
        }
        Spacer()
      } else if model.items.isEmpty {
        Spacer()
        VStack(spacing: 10) {
          OrbitSaturnGlyph(size: 28)
            .opacity(0.5)
          Text("No saved clips in this view")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(LibraryTheme.subtleText)
        }
        .frame(maxWidth: .infinity)
        Spacer()
      } else {
        ScrollView {
          // Rows sit directly in the lazy stack (each draws its own segment of the group's
          // rounded card), so only visible rows are built and only they request thumbnails.
          // A nested VStack per group built every row of a large group, e.g. all of "Older".
          LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(model.groupedItems.enumerated()), id: \.element.id) { groupIndex, group in
              Text(group.title)
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(1.0)
                .foregroundStyle(LibraryTheme.mutedText)
                .padding(.leading, 4)
                .padding(.top, groupIndex == 0 ? 0 : 18)
                .padding(.bottom, 7)

              ForEach(Array(group.items.enumerated()), id: \.element.id) { index, item in
                let segment = Self.cardSegment(isFirst: index == 0, isLast: index + 1 == group.items.count)
                LibraryFeedRow(model: model, item: item)
                  .background(segment.fill(LibraryTheme.card))
                  .clipShape(segment)
                  .overlay(segment.stroke(LibraryTheme.border, lineWidth: 1))
              }
            }

            if model.nextCursor != nil {
              HStack {
                Spacer()
                Button {
                  model.loadMore()
                } label: {
                  if model.isLoadingMore {
                    ProgressView().controlSize(.small)
                  } else {
                    Text("Load more clips")
                      .font(.system(size: 12.5, weight: .medium))
                      .foregroundStyle(.white.opacity(0.88))
                      .padding(.horizontal, 14)
                      .padding(.vertical, 7)
                      .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(LibraryTheme.card))
                      .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(LibraryTheme.borderStrong, lineWidth: 1))
                  }
                }
                .buttonStyle(.plain)
                Spacer()
              }
              .padding(.vertical, 6)
            }
          }
          .padding(.bottom, 12)
        }
      }
    }
  }
}

extension LibraryFeedColumn {
  /// One row's slice of a group card: outer corners rounded on the first and last rows.
  static func cardSegment(isFirst: Bool, isLast: Bool) -> UnevenRoundedRectangle {
    UnevenRoundedRectangle(
      topLeadingRadius: isFirst ? 12 : 0, bottomLeadingRadius: isLast ? 12 : 0,
      bottomTrailingRadius: isLast ? 12 : 0, topTrailingRadius: isFirst ? 12 : 0,
      style: .continuous)
  }
}

private struct LibraryFeedRow: View {
  @Bindable var model: LibraryViewModel
  let item: ItemSummary
  @State private var hovered = false

  private var isSelected: Bool { model.selectedID == item.id }

  var body: some View {
    let _ = model.thumbnailSignal
    let category = LibraryCategory.classify(item)
    HStack(alignment: .top, spacing: 12) {
      // Compact single-line timestamp
      Text(item.lastCopiedAt.formatted(date: .omitted, time: .shortened).lowercased())
        .font(.system(size: 11.5, design: .monospaced))
        .foregroundStyle(isSelected ? LibraryTheme.accent : LibraryTheme.subtleText)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .frame(width: 56, alignment: .leading)
        .padding(.top, 2)

      // Full-width content (actions float as an overlay so content never gets squeezed)
      VStack(alignment: .leading, spacing: 6) {
        if item.panel == .images {
          HStack(alignment: .center, spacing: 11) {
            if let thumb = model.thumbnail(for: item) {
              Image(nsImage: thumb)
                .resizable()
                .scaledToFill()
                .frame(width: 74, height: 50)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(LibraryTheme.borderStrong, lineWidth: 1))
            } else {
              RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(LibraryTheme.cardElevated)
                .frame(width: 74, height: 50)
                .overlay(Image(systemName: "photo").foregroundStyle(LibraryTheme.mutedText))
            }
            VStack(alignment: .leading, spacing: 4) {
              Text(item.title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(0.94))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
              metadataLine(category: category)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }
        } else {
          Text(item.title.trimmingCharacters(in: .whitespacesAndNewlines))
            .font(.system(size: 13.5))
            .foregroundStyle(.white.opacity(0.93))
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
          metadataLine(category: category)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 11)
    .background(isSelected ? LibraryTheme.selectedFill : (hovered ? LibraryTheme.hoverFill : .clear))
    .overlay(alignment: .leading) {
      if isSelected {
        Rectangle()
          .fill(LibraryTheme.accent)
          .frame(width: 2.5)
      }
    }
    .overlay(alignment: .bottomTrailing) {
      if hovered || isSelected {
        floatingActions
          .padding(.bottom, 7)
          .padding(.trailing, 10)
      }
    }
    .contentShape(Rectangle())
    .onHover { isHovering in
      hovered = isHovering
      if isHovering {
        model.hoverItem(item)
      }
    }
    .onTapGesture {
      model.selectItem(item)
    }
  }

  private var floatingActions: some View {
    HStack(spacing: 4) {
      rowActionButton(symbol: "doc.on.doc", help: "Copy to clipboard") {
        model.copy(item)
      }
      rowActionButton(
        symbol: item.panel == .images ? "square.and.arrow.down" : "lock.doc",
        help: item.panel == .images ? "Save image to folder" : "Save text to secure .txt"
      ) {
        Task {
          if item.panel == .images {
            _ = await model.saveImageToFolder(item)
          } else {
            _ = await model.saveTextToSecureFolder(item)
          }
        }
      }
      rowActionButton(symbol: item.isPinned ? "pin.fill" : "pin", help: item.isPinned ? "Unpin" : "Pin") {
        model.togglePin(item)
      }
      Menu {
        Button("Copy") { model.copy(item) }
        if item.panel == .text {
          Button("Copy as Plain Text") { model.copy(item, plainText: true) }
          Divider()
          Button("Save to Secure .txt Folder") { Task { _ = await model.saveTextToSecureFolder(item) } }
          Button("Save Text As…") { model.saveTextAs(item) }
        } else {
          Divider()
          Button("Save Image to Default Folder") { Task { _ = await model.saveImageToFolder(item) } }
          Button("Save Image As…") { model.saveImageAs(item) }
        }
        Divider()
        Button(item.isPinned ? "Unpin" : "Pin") { model.togglePin(item) }
        Button("Delete", role: .destructive) { model.delete(item) }
      } label: {
        Image(systemName: "ellipsis")
          .font(.system(size: 12))
          .foregroundStyle(LibraryTheme.subtleText)
          .frame(width: 24, height: 24)
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
    }
    .padding(.horizontal, 5)
    .padding(.vertical, 3)
    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(LibraryTheme.floatingPill))
    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(LibraryTheme.borderStrong, lineWidth: 1))
  }

  private func metadataLine(category: LibraryCategory) -> some View {
    HStack(spacing: 7) {
      if let bundleID = item.sourceApp {
        HStack(spacing: 4) {
          if let icon = model.appInfos[bundleID]?.icon {
            Image(nsImage: icon)
              .resizable()
              .frame(width: 12, height: 12)
          }
          Text(model.appDisplayName(for: bundleID))
            .font(.system(size: 11))
            .foregroundStyle(LibraryTheme.mutedText)
            .lineLimit(1)
            .truncationMode(.tail)
        }
        .layoutPriority(1)
      }
      Text(category.displayName)
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(LibraryTheme.subtleText)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 1.5)
        .background(Capsule().fill(Color.white.opacity(0.06)))
      if item.isPinned {
        Image(systemName: "pin.fill")
          .font(.system(size: 9.5))
          .foregroundStyle(LibraryTheme.accent)
      }
      Spacer(minLength: 0)
    }
  }

  private func rowActionButton(symbol: String, help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 12))
        .foregroundStyle(.white.opacity(0.84))
        .frame(width: 24, height: 24)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.white.opacity(0.05)))
    }
    .buttonStyle(.plain)
    .help(help)
  }
}

// MARK: - Right 50%: Live Hover Preview Pane

private struct LibraryPreviewPane: View {
  @Bindable var model: LibraryViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if let item = model.selectedItem {
        previewContent(for: item)
      } else {
        emptyPreviewState
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(LibraryTheme.card))
    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
  }

  private func previewContent(for item: ItemSummary) -> some View {
    let category = LibraryCategory.classify(item)
    return VStack(alignment: .leading, spacing: 0) {
      // Preview header bar
      HStack(spacing: 10) {
        HStack(spacing: 7) {
          Circle()
            .fill(LibraryTheme.accent)
            .frame(width: 6, height: 6)
          Text(item.panel == .images ? "Image Preview" : "Text Preview")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
          Text(category.displayName)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(LibraryTheme.accent)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(LibraryTheme.selectedFill))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        }

        Spacer(minLength: 8)

        if let bundleID = item.sourceApp {
          HStack(spacing: 5) {
            if let icon = model.appInfos[bundleID]?.icon {
              Image(nsImage: icon).resizable().frame(width: 14, height: 14)
            }
            Text(model.appDisplayName(for: bundleID))
              .font(.system(size: 12))
              .foregroundStyle(LibraryTheme.subtleText)
              .lineLimit(1)
          }
        }
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 14)

      Rectangle().fill(LibraryTheme.border).frame(height: 1)

      // Spacious preview body (expands to fill full available height)
      ZStack {
        if model.isLoadingDetail && model.selectedTextPreview == nil && model.selectedImagePreview == nil {
          ProgressView()
            .controlSize(.small)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if item.panel == .images {
          if let image = model.selectedImagePreview {
            Image(nsImage: image)
              .resizable()
              .scaledToFit()
              .frame(maxWidth: .infinity, maxHeight: .infinity)
              .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
              .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                  .stroke(LibraryTheme.borderStrong, lineWidth: 1)
              )
              .padding(18)
              .transition(.opacity)
          } else {
            VStack(spacing: 8) {
              ProgressView().controlSize(.small)
              Text("Loading image…")
                .font(.system(size: 12))
                .foregroundStyle(LibraryTheme.mutedText)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
          }
        } else {
          ScrollView {
            Text(model.selectedTextPreview ?? item.title)
              .font(
                category == .code
                  ? .system(size: 13, design: .monospaced)
                  : .system(size: 13.5)
              )
              .lineSpacing(4)
              .foregroundStyle(.white.opacity(0.92))
              .textSelection(.enabled)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(18)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .transition(.opacity)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .animation(.easeOut(duration: 0.14), value: model.selectedID)

      Rectangle().fill(LibraryTheme.border).frame(height: 1)

      // Metadata + primary export actions + quick destination strip
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 16) {
          metaChip(label: "Copied", value: item.lastCopiedAt.formatted(date: .abbreviated, time: .shortened))
          metaChip(label: "Copies", value: "\(item.numberOfCopies)")
          if item.panel == .text, let text = model.selectedTextPreview {
            metaChip(label: "Length", value: "\(text.count) chars")
          }
          Spacer(minLength: 0)
        }

        HStack(spacing: 8) {
          Button {
            Task {
              if item.panel == .images {
                _ = await model.saveImageToFolder(item)
              } else {
                _ = await model.saveTextToSecureFolder(item)
              }
            }
          } label: {
            Label(
              item.panel == .images ? "Save Image" : "Save Secure .txt",
              systemImage: item.panel == .images ? "square.and.arrow.down" : "lock.doc"
            )
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(Color(red: 0.05, green: 0.06, blue: 0.09))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8.5)
            .background(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(
                  LinearGradient(
                    colors: [.white, Color(red: 0.88, green: 0.92, blue: 1.0)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                  )
                )
            )
          }
          .buttonStyle(.plain)

          secondaryActionButton("Save As…") {
            if item.panel == .images { model.saveImageAs(item) } else { model.saveTextAs(item) }
          }
          secondaryActionButton("Copy") {
            model.copy(item)
          }
          if item.panel == .text {
            secondaryActionButton("Plain Text") {
              model.copy(item, plainText: true)
            }
          }
        }

        // Compact quick-save folder bar
        let isImages = item.panel == .images
        let folderURL = isImages
          ? model.settings.resolvedImageExportDirectory
          : ClipboardExporter.ownedSecureDirectory(for: model.settings.resolvedSecureTextExportDirectory)
        HStack(spacing: 8) {
          Image(systemName: isImages ? "photo.on.rectangle" : "lock.shield")
            .font(.system(size: 11))
            .foregroundStyle(LibraryTheme.mutedText)
          Text((folderURL.path as NSString).abbreviatingWithTildeInPath)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(LibraryTheme.mutedText)
            .lineLimit(1)
            .truncationMode(.middle)
          Spacer(minLength: 4)
          Button("Change…") { model.chooseFolder(isImages: isImages) }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(LibraryTheme.accent)
            .buttonStyle(.plain)
          Button("Reveal") { model.revealInFinder(folderURL) }
            .font(.system(size: 11))
            .foregroundStyle(LibraryTheme.subtleText)
            .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 14)
      .background(LibraryTheme.sidebar.opacity(0.45))
    }
  }

  private var emptyPreviewState: some View {
    VStack(spacing: 18) {
      Spacer()
      OrbitSaturnGlyph(size: 40)
        .opacity(0.65)
      VStack(spacing: 5) {
        Text("Hover any clip to preview")
          .font(.system(size: 15, weight: .semibold))
          .foregroundStyle(.white.opacity(0.88))
        Text("Full text, high-resolution images, and one-click secure exports appear here")
          .font(.system(size: 12.5))
          .foregroundStyle(LibraryTheme.subtleText)
          .multilineTextAlignment(.center)
          .frame(maxWidth: 320)
      }
      Spacer()
      Rectangle().fill(LibraryTheme.border).frame(height: 1)
      VStack(alignment: .leading, spacing: 10) {
        folderStrip(
          title: "Secure .txt (0600)",
          url: ClipboardExporter.ownedSecureDirectory(for: model.settings.resolvedSecureTextExportDirectory),
          isImages: false
        )
        folderStrip(
          title: "Saved Images",
          url: model.settings.resolvedImageExportDirectory,
          isImages: true
        )
      }
      .padding(18)
      .background(LibraryTheme.sidebar.opacity(0.45))
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func metaChip(label: String, value: String) -> some View {
    HStack(spacing: 5) {
      Text(label)
        .font(.system(size: 11))
        .foregroundStyle(LibraryTheme.mutedText)
      Text(value)
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(.white.opacity(0.86))
    }
    .lineLimit(1)
    .fixedSize(horizontal: true, vertical: false)
  }

  private func secondaryActionButton(_ title: String, action: @escaping () -> Void) -> some View {
    Button(title, action: action)
      .font(.system(size: 12, weight: .medium))
      .foregroundStyle(.white.opacity(0.9))
      .padding(.horizontal, 12)
      .padding(.vertical, 8.5)
      .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(LibraryTheme.cardElevated))
      .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
      .buttonStyle(.plain)
      .fixedSize(horizontal: true, vertical: false)
  }

  private func folderStrip(title: String, url: URL, isImages: Bool) -> some View {
    HStack(spacing: 8) {
      Text(title)
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(LibraryTheme.subtleText)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
      Text((url.path as NSString).abbreviatingWithTildeInPath)
        .font(.system(size: 11.5, design: .monospaced))
        .foregroundStyle(.white.opacity(0.82))
        .lineLimit(1)
        .truncationMode(.middle)
      Spacer(minLength: 4)
      Button("Change…") { model.chooseFolder(isImages: isImages) }
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(LibraryTheme.accent)
        .buttonStyle(.plain)
      Button("Reveal") { model.revealInFinder(url) }
        .font(.system(size: 11.5))
        .foregroundStyle(LibraryTheme.subtleText)
        .buttonStyle(.plain)
    }
  }
}
