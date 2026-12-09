import AppKit
import ClipCore
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Full-window Orbit Library (Flow-inspired dark sidebar, chronological feed, category & app
/// browsing, stats card, and one-click secure `.txt` / image export).
///
/// The entire window, SwiftUI hierarchy, view model, and local thumbnail cache are destroyed
/// in `windowWillClose` so Orbit keeps its low idle footprint when closed.
@MainActor
final class LibraryWindow: NSObject, NSWindowDelegate {
  private var window: NSWindow?
  private var model: LibraryViewModel?

  var isOpen: Bool { window?.isVisible == true }
  var activeWindow: NSWindow? { window }
  var activeModel: LibraryViewModel? { model }

  func show(
    store: ClipStore,
    settings: AppSettings,
    onCopy: @escaping (ItemID, WriteMode) -> Void,
    onStoreMutated: @escaping () -> Void,
    onOpenSettings: @escaping () -> Void
  ) {
    if window == nil {
      let viewModel = LibraryViewModel(
        store: store,
        settings: settings,
        onCopy: onCopy,
        onStoreMutated: onStoreMutated,
        onOpenSettings: onOpenSettings
      )
      let hosting = NSHostingController(rootView: OrbitLibraryRootView(model: viewModel))
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 1140, height: 740),
        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
        backing: .buffered,
        defer: false
      )
      window.title = "Orbit Library"
      window.titleVisibility = .hidden
      window.titlebarAppearsTransparent = true
      window.appearance = NSAppearance(named: .darkAqua)
      window.backgroundColor = NSColor(srgbRed: 0.09, green: 0.09, blue: 0.10, alpha: 1)
      window.contentMinSize = NSSize(width: 900, height: 560)
      window.isReleasedWhenClosed = false
      window.delegate = self
      window.contentViewController = hosting
      window.center()
      self.model = viewModel
      self.window = window
      viewModel.reloadAll()
    } else {
      model?.reloadAll()
    }
    NSApp.activate()
    window?.makeKeyAndOrderFront(nil)
  }

  func refreshIfOpen() {
    guard window != nil else { return }
    model?.reloadAll()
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
  private let onCopy: (ItemID, WriteMode) -> Void
  private let onStoreMutated: () -> Void
  let onOpenSettings: () -> Void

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
  @ObservationIgnored private var thumbnailTasks: [ItemID: Task<Void, Never>] = [:]
  @ObservationIgnored private var thumbnailVersion = 0
  var thumbnailSignal = 0

  @ObservationIgnored private var pageTask: Task<Void, Never>?
  @ObservationIgnored private var statsTask: Task<Void, Never>?
  @ObservationIgnored private var detailTask: Task<Void, Never>?
  @ObservationIgnored private var searchDebounceTask: Task<Void, Never>?
  @ObservationIgnored private var appLookupTask: Task<Void, Never>?
  @ObservationIgnored private var bannerTask: Task<Void, Never>?

  init(
    store: ClipStore,
    settings: AppSettings,
    onCopy: @escaping (ItemID, WriteMode) -> Void,
    onStoreMutated: @escaping () -> Void,
    onOpenSettings: @escaping () -> Void
  ) {
    self.store = store
    self.settings = settings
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

  func selectScope(_ newScope: LibraryScope) {
    guard newScope != scope else { return }
    scope = newScope
    selectedID = nil
    selectedTextPreview = nil
    selectedImagePreview = nil
    loadFirstPage()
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

  func loadFirstPage() {
    pageTask?.cancel()
    isLoadingPage = true
    isLoadingMore = false
    let filter = LibraryFilter(scope: scope, query: query)
    let store = self.store
    pageTask = Task { [weak self] in
      let loaded: LibraryPage? = await Task.detached(priority: .userInitiated) {
        try? store.libraryPage(filter: filter, after: nil, limit: 50)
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

  func selectItem(_ item: ItemSummary?) {
    detailTask?.cancel()
    guard let item else {
      selectedID = nil
      selectedTextPreview = nil
      selectedImagePreview = nil
      isLoadingDetail = false
      return
    }
    selectedID = item.id
    selectedTextPreview = nil
    selectedImagePreview = nil
    isLoadingDetail = true
    let store = self.store
    let id = item.id
    let isImage = item.panel == .images
    detailTask = Task { [weak self] in
      if isImage {
        let cgImage: CGImage? = await Task.detached(priority: .userInitiated) {
          guard let exportable = try? store.exportableImage(for: id) else { return nil }
          return Self.downsampleImage(exportable.data, maxPixelSize: 640)
        }.value
        guard !Task.isCancelled, let self, self.selectedID == id else { return }
        isLoadingDetail = false
        selectedImagePreview = cgImage.map {
          NSImage(cgImage: $0, size: NSSize(width: CGFloat($0.width) / 2, height: CGFloat($0.height) / 2))
        }
      } else {
        let text: String? = await Task.detached(priority: .userInitiated) {
          guard let full = try? store.exportableText(for: id) else { return nil }
          return full.utf8.count > 32_768 ? String(full.prefix(32_768)) + "\n…" : full
        }.value
        guard !Task.isCancelled, let self, self.selectedID == id else { return }
        isLoadingDetail = false
        selectedTextPreview = text ?? item.title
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
    onCopy(item.id, plainText ? .plainText : .copyOnly)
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
    Task { [weak self] in
      let ok = await Task.detached(priority: .userInitiated) {
        (try? store.delete(id)) != nil
      }.value
      guard let self else { return }
      if ok {
        if selectedID == id { selectItem(nil) }
        onStoreMutated()
        reloadAll()
        showBanner("Deleted clip", revealURL: nil, isError: false)
      } else {
        showBanner("Couldn't delete clip", revealURL: nil, isError: true)
      }
    }
  }

  /// One-click save to the configured secure `.txt` folder (`0700`, non-indexed, `0600` file).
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
    detailTask?.cancel()
    searchDebounceTask?.cancel()
    appLookupTask?.cancel()
    bannerTask?.cancel()
    thumbnailTasks.values.forEach { $0.cancel() }
    thumbnailTasks.removeAll()
    thumbnailCache.removeAllObjects()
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

  private nonisolated static func downsampleImage(_ data: Data, maxPixelSize: Int) -> CGImage? {
    autoreleasepool {
      let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
      guard let source = CGImageSourceCreateWithData(data as CFData, uncached) else { return nil }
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

// MARK: - Flow-Inspired Dark SwiftUI View

private enum LibraryTheme {
  static let sidebar = Color(red: 0.075, green: 0.075, blue: 0.085)
  static let canvas = Color(red: 0.10, green: 0.10, blue: 0.115)
  static let card = Color(red: 0.13, green: 0.13, blue: 0.148)
  static let border = Color.white.opacity(0.085)
  static let subtleText = Color.white.opacity(0.52)
  static let mutedText = Color.white.opacity(0.38)
  static let selectedFill = Color.white.opacity(0.10)
  static let hoverFill = Color.white.opacity(0.045)
  static let accentPill = Color(red: 0.64, green: 0.78, blue: 1.0)
}

private struct OrbitLibraryRootView: View {
  @Bindable var model: LibraryViewModel

  var body: some View {
    HStack(spacing: 0) {
      LibrarySidebar(model: model)
        .frame(width: 224)
        .background(LibraryTheme.sidebar)

      Rectangle()
        .fill(LibraryTheme.border)
        .frame(width: 1)

      HStack(alignment: .top, spacing: 20) {
        LibraryFeedColumn(model: model)
          .frame(maxWidth: .infinity, maxHeight: .infinity)

        LibraryRightRail(model: model)
          .frame(width: 268)
      }
      .padding(.top, 26)
      .padding(.horizontal, 26)
      .padding(.bottom, 20)
      .background(LibraryTheme.canvas)
    }
    .preferredColorScheme(.dark)
  }
}

private struct LibrarySidebar: View {
  @Bindable var model: LibraryViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // Brand header (leaves room for macOS traffic lights)
      HStack(spacing: 8) {
        Image(systemName: "circle.dotted")
          .font(.system(size: 16, weight: .semibold))
          .foregroundStyle(.white)
        Text("Orbit")
          .font(.system(size: 17, weight: .bold))
          .foregroundStyle(.white)
        Text("Library")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.black)
          .padding(.horizontal, 7)
          .padding(.vertical, 2)
          .background(Capsule().fill(LibraryTheme.accentPill))
        Spacer()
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

      Divider().overlay(LibraryTheme.border)

      VStack(alignment: .leading, spacing: 4) {
        footerButton(title: "Secure Text Folder…", symbol: "lock.doc") {
          model.chooseFolder(isImages: false)
        }
        footerButton(title: "Saved Images Folder…", symbol: "folder.badge.plus") {
          model.chooseFolder(isImages: true)
        }
        footerButton(title: "Settings", symbol: "gearshape") {
          model.onOpenSettings()
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 12)
    }
  }

  private func sectionTitle(_ text: String) -> some View {
    Text(text)
      .font(.system(size: 10, weight: .semibold))
      .tracking(0.8)
      .foregroundStyle(LibraryTheme.mutedText)
      .padding(.horizontal, 10)
      .padding(.bottom, 2)
  }

  private func sidebarRow(title: String, symbol: String, count: Int?, target: LibraryScope) -> some View {
    let selected = model.scope == target
    return Button {
      model.selectScope(target)
    } label: {
      HStack(spacing: 9) {
        Image(systemName: symbol)
          .font(.system(size: 13))
          .frame(width: 16)
          .foregroundStyle(selected ? .white : LibraryTheme.subtleText)
        Text(title)
          .font(.system(size: 13, weight: selected ? .semibold : .regular))
          .foregroundStyle(selected ? .white : Color.white.opacity(0.82))
          .lineLimit(1)
        Spacer()
        if let count, count > 0 {
          Text("\(count)")
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(LibraryTheme.mutedText)
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(selected ? LibraryTheme.selectedFill : .clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private func appSidebarRow(bucket: LibraryAppBucket) -> some View {
    let target = LibraryScope.app(bucket.bundleID)
    let selected = model.scope == target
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
        Spacer()
        Text("\(bucket.count)")
          .font(.system(size: 11, design: .monospaced))
          .foregroundStyle(LibraryTheme.mutedText)
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .background(
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(selected ? LibraryTheme.selectedFill : .clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private func footerButton(title: String, symbol: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 9) {
        Image(systemName: symbol)
          .font(.system(size: 13))
          .frame(width: 16)
          .foregroundStyle(LibraryTheme.subtleText)
        Text(title)
          .font(.system(size: 12.5))
          .foregroundStyle(Color.white.opacity(0.78))
          .lineLimit(1)
        Spacer()
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }
}

private struct LibraryFeedColumn: View {
  @Bindable var model: LibraryViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      // Header + actions
      HStack(alignment: .center, spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
          Text(model.scopeHeading)
            .font(.system(size: 23, weight: .semibold))
            .foregroundStyle(.white)
          Text("Browse by category or app, or save clips directly to disk")
            .font(.system(size: 12.5))
            .foregroundStyle(LibraryTheme.subtleText)
        }
        Spacer()
        Button {
          Task { _ = await model.exportCurrentViewToSecureText() }
        } label: {
          Label("Export .txt", systemImage: "lock.doc")
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(LibraryTheme.card))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help("Export all loaded text clips in this view into a 0600 secure .txt file")
      }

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
            .foregroundStyle(LibraryTheme.accentPill)
          }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(LibraryTheme.card))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
      }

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
        VStack(spacing: 8) {
          Image(systemName: "tray")
            .font(.system(size: 26))
            .foregroundStyle(LibraryTheme.mutedText)
          Text("No saved clips in this view")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(LibraryTheme.subtleText)
        }
        .frame(maxWidth: .infinity)
        Spacer()
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 20) {
            ForEach(model.groupedItems) { group in
              VStack(alignment: .leading, spacing: 8) {
                Text(group.title)
                  .font(.system(size: 11, weight: .semibold))
                  .tracking(0.9)
                  .foregroundStyle(LibraryTheme.mutedText)
                  .padding(.leading, 4)

                VStack(spacing: 0) {
                  ForEach(Array(group.items.enumerated()), id: \.element.id) { index, item in
                    LibraryFeedRow(model: model, item: item)
                    if index + 1 < group.items.count {
                      Rectangle()
                        .fill(LibraryTheme.border)
                        .frame(height: 1)
                        .padding(.leading, 14)
                    }
                  }
                }
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(LibraryTheme.card))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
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
                      .foregroundStyle(.white.opacity(0.85))
                      .padding(.horizontal, 14)
                      .padding(.vertical, 7)
                      .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(LibraryTheme.card))
                      .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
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

private struct LibraryFeedRow: View {
  @Bindable var model: LibraryViewModel
  let item: ItemSummary
  @State private var hovered = false

  private var isSelected: Bool { model.selectedID == item.id }

  var body: some View {
    let _ = model.thumbnailSignal
    let category = LibraryCategory.classify(item)
    HStack(alignment: .top, spacing: 14) {
      // Flow-style left timestamp column
      Text(item.lastCopiedAt.formatted(date: .omitted, time: .shortened).lowercased())
        .font(.system(size: 12, design: .monospaced))
        .foregroundStyle(LibraryTheme.subtleText)
        .frame(width: 62, alignment: .leading)
        .padding(.top, 2)

      // Content preview (image thumbnail or 2-3 line readable text)
      VStack(alignment: .leading, spacing: 6) {
        if item.panel == .images {
          HStack(spacing: 10) {
            if let thumb = model.thumbnail(for: item) {
              Image(nsImage: thumb)
                .resizable()
                .scaledToFill()
                .frame(width: 72, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
            } else {
              RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.white.opacity(0.06))
                .frame(width: 72, height: 52)
                .overlay(Image(systemName: "photo").foregroundStyle(LibraryTheme.mutedText))
            }
            VStack(alignment: .leading, spacing: 3) {
              Text(item.title)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(2)
              metadataLine(category: category)
            }
          }
        } else {
          Text(item.title.trimmingCharacters(in: .whitespacesAndNewlines))
            .font(.system(size: 13.5))
            .foregroundStyle(.white.opacity(0.92))
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
          metadataLine(category: category)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      // Flow-style right hover action icons
      HStack(spacing: 6) {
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
            .font(.system(size: 13))
            .foregroundStyle(LibraryTheme.subtleText)
            .frame(width: 26, height: 26)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
      }
      .opacity(hovered || isSelected ? 1 : 0.0)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 12)
    .background(isSelected ? LibraryTheme.selectedFill : (hovered ? LibraryTheme.hoverFill : .clear))
    .contentShape(Rectangle())
    .onHover { hovered = $0 }
    .onTapGesture { model.selectItem(item) }
  }

  private func metadataLine(category: LibraryCategory) -> some View {
    HStack(spacing: 8) {
      if let bundleID = item.sourceApp {
        HStack(spacing: 4) {
          if let icon = model.appInfos[bundleID]?.icon {
            Image(nsImage: icon).resizable().frame(width: 12, height: 12)
          }
          Text(model.appDisplayName(for: bundleID))
            .font(.system(size: 11))
            .foregroundStyle(LibraryTheme.mutedText)
        }
      }
      Text(category.displayName)
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(LibraryTheme.subtleText)
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(Capsule().fill(Color.white.opacity(0.06)))
      if item.isPinned {
        Image(systemName: "pin.fill")
          .font(.system(size: 9.5))
          .foregroundStyle(LibraryTheme.accentPill)
      }
    }
  }

  private func rowActionButton(symbol: String, help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 13))
        .foregroundStyle(.white.opacity(0.78))
        .frame(width: 26, height: 26)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.06)))
    }
    .buttonStyle(.plain)
    .help(help)
  }
}

private struct LibraryRightRail: View {
  @Bindable var model: LibraryViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      // Flow-style editorial stats card
      VStack(alignment: .leading, spacing: 12) {
        statRow(value: "\(model.stats?.totalItems ?? 0)", label: "saved clips")
        statRow(value: "\(model.stats?.todayItems ?? 0)", label: "copied today")
        statRow(value: "\(model.stats?.pinnedItems ?? 0)", label: "pinned")
        if let bytes = model.stats?.storageBytes {
          statRow(
            value: ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file),
            label: "stored on disk"
          )
        }
      }
      .padding(16)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(LibraryTheme.card))
      .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))

      // Inspector card (selected clip) OR Quick Export Folders card
      if let selected = model.selectedItem {
        inspectorCard(for: selected)
      } else {
        exportFoldersCard
      }

      Spacer(minLength: 0)
    }
  }

  private func statRow(value: String, label: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Text(value)
        .font(.system(size: 21, weight: .regular, design: .serif))
        .foregroundStyle(.white)
      Text(label)
        .font(.system(size: 12.5))
        .foregroundStyle(LibraryTheme.subtleText)
    }
  }

  private func inspectorCard(for item: ItemSummary) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text(item.panel == .images ? "Image Preview" : "Text Preview")
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(.white)
        Spacer()
        Button {
          model.selectItem(nil)
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(LibraryTheme.subtleText)
        }
        .buttonStyle(.plain)
      }

      if model.isLoadingDetail {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 100)
      } else if let image = model.selectedImagePreview {
        Image(nsImage: image)
          .resizable()
          .scaledToFit()
          .frame(maxWidth: .infinity, maxHeight: 200)
          .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
      } else if let text = model.selectedTextPreview {
        ScrollView {
          Text(text)
            .font(.system(size: 12.5))
            .foregroundStyle(.white.opacity(0.9))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 210)
      }

      Divider().overlay(LibraryTheme.border)

      VStack(alignment: .leading, spacing: 4) {
        if let app = item.sourceApp {
          metaLine("App", model.appDisplayName(for: app))
        }
        metaLine("Category", LibraryCategory.classify(item).displayName)
        metaLine("Copied", item.lastCopiedAt.formatted(date: .abbreviated, time: .shortened))
        metaLine("Copies", "\(item.numberOfCopies)")
      }

      VStack(spacing: 8) {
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
          .foregroundStyle(.black)
          .frame(maxWidth: .infinity)
          .padding(.vertical, 8)
          .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.white))
        }
        .buttonStyle(.plain)

        HStack(spacing: 8) {
          Button("Save As…") {
            if item.panel == .images { model.saveImageAs(item) } else { model.saveTextAs(item) }
          }
          .font(.system(size: 12, weight: .medium))
          .frame(maxWidth: .infinity)
          .padding(.vertical, 6)
          .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.08)))
          .buttonStyle(.plain)

          Button("Copy") { model.copy(item) }
            .font(.system(size: 12, weight: .medium))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.08)))
            .buttonStyle(.plain)
        }
      }
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(LibraryTheme.card))
    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
  }

  private var exportFoldersCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Quick Save Destinations")
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.white)

      folderBlock(
        title: "Secure .txt (0600, no Spotlight)",
        url: model.settings.resolvedSecureTextExportDirectory,
        isImages: false
      )

      Divider().overlay(LibraryTheme.border)

      folderBlock(
        title: "Saved Images",
        url: model.settings.resolvedImageExportDirectory,
        isImages: true
      )
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(LibraryTheme.card))
    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
  }

  private func folderBlock(title: String, url: URL, isImages: Bool) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(title)
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(LibraryTheme.subtleText)
      Text((url.path as NSString).abbreviatingWithTildeInPath)
        .font(.system(size: 11.5, design: .monospaced))
        .foregroundStyle(.white.opacity(0.85))
        .lineLimit(2)
        .truncationMode(.middle)
      HStack(spacing: 10) {
        Button("Change…") { model.chooseFolder(isImages: isImages) }
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(LibraryTheme.accentPill)
          .buttonStyle(.plain)
        Button("Reveal") { model.revealInFinder(url) }
          .font(.system(size: 11.5))
          .foregroundStyle(LibraryTheme.subtleText)
          .buttonStyle(.plain)
      }
    }
  }

  private func metaLine(_ label: String, _ value: String) -> some View {
    HStack {
      Text(label)
        .font(.system(size: 11))
        .foregroundStyle(LibraryTheme.mutedText)
      Spacer()
      Text(value)
        .font(.system(size: 11))
        .foregroundStyle(.white.opacity(0.85))
        .lineLimit(1)
    }
  }
}
