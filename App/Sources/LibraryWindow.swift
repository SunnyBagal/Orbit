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

/// Shared Orbit dark palette: crisp obsidian graphite surfaces paired with warm champagne
/// accents and subtle GPU-animated orbital rings (zero violet, zero generic SaaS blue).
enum LibraryPalette {
  static let canvas = NSColor(srgbRed: 0.035, green: 0.036, blue: 0.043, alpha: 1)
  static let sidebar = NSColor(srgbRed: 0.052, green: 0.054, blue: 0.064, alpha: 0.94)
  static let feedGlass = NSColor(srgbRed: 0.055, green: 0.057, blue: 0.068, alpha: 0.68)
  static let card = NSColor(srgbRed: 0.062, green: 0.064, blue: 0.076, alpha: 0.72)
  static let settingsCard = NSColor(srgbRed: 0.066, green: 0.068, blue: 0.080, alpha: 0.84)
  static let previewFooter = NSColor(srgbRed: 0.044, green: 0.046, blue: 0.055, alpha: 0.90)
  static let cardElevated = NSColor(srgbRed: 0.96, green: 0.95, blue: 0.93, alpha: 0.065)
  static let cardHover = NSColor(srgbRed: 0.96, green: 0.95, blue: 0.93, alpha: 0.115)
  static let floatingPill = NSColor(srgbRed: 0.075, green: 0.077, blue: 0.090, alpha: 0.95)
  static let border = NSColor(srgbRed: 0.96, green: 0.95, blue: 0.92, alpha: 0.080)
  static let borderStrong = NSColor(srgbRed: 0.96, green: 0.95, blue: 0.92, alpha: 0.15)
  static let borderFocus = NSColor(srgbRed: 0.91, green: 0.82, blue: 0.65, alpha: 0.50)
  static let specular = NSColor(srgbRed: 0.98, green: 0.96, blue: 0.92, alpha: 0.18)
  static let primaryText = NSColor(srgbRed: 0.965, green: 0.960, blue: 0.948, alpha: 1)
  static let subtleText = NSColor(srgbRed: 0.93, green: 0.92, blue: 0.90, alpha: 0.64)
  static let mutedText = NSColor(srgbRed: 0.88, green: 0.87, blue: 0.85, alpha: 0.42)
  static let sidebarInactiveText = NSColor(srgbRed: 0.94, green: 0.94, blue: 0.95, alpha: 0.60)
  static let sidebarInactiveIcon = NSColor(srgbRed: 0.94, green: 0.94, blue: 0.95, alpha: 0.42)
  static let sidebarHoverText = NSColor(srgbRed: 0.98, green: 0.97, blue: 0.95, alpha: 0.94)
  static let sidebarSelectedFill = NSColor(srgbRed: 0.95, green: 0.91, blue: 0.83, alpha: 0.088)
  static let sidebarSelectedBorder = NSColor(srgbRed: 0.96, green: 0.93, blue: 0.86, alpha: 0.11)
  static let selectedFill = NSColor(srgbRed: 0.91, green: 0.82, blue: 0.65, alpha: 0.125)
  static let selectedBorder = NSColor(srgbRed: 0.91, green: 0.82, blue: 0.65, alpha: 0.28)
  static let hoverFill = NSColor(srgbRed: 0.96, green: 0.95, blue: 0.93, alpha: 0.048)
  static let accent = NSColor(srgbRed: 0.910, green: 0.820, blue: 0.655, alpha: 1)
  static let starlight = NSColor(srgbRed: 0.960, green: 0.918, blue: 0.835, alpha: 1)
  static let starlightHover = NSColor(srgbRed: 1.0, green: 0.970, blue: 0.905, alpha: 1)
  static let success = NSColor(srgbRed: 0.29, green: 0.87, blue: 0.50, alpha: 1)
  static let warning = NSColor(srgbRed: 0.98, green: 0.75, blue: 0.24, alpha: 1)
  static let darkInk = NSColor(srgbRed: 0.050, green: 0.048, blue: 0.044, alpha: 1)
}

/// Shared CoreAnimation motion tokens aligned with transitions.dev + Apple / Emil craft rules.
/// Pure GPU transform/opacity transitions only; honors macOS Reduce Motion automatically.
@MainActor
enum OrbitMotion {
  static var reduceMotion: Bool {
    NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
  }

  static let durationPress: CFTimeInterval = 0.10
  static let durationQuick: CFTimeInterval = 0.15
  static let durationFast: CFTimeInterval = 0.24
  static let scalePress: CGFloat = 0.97
  static let scaleEnter: CGFloat = 0.97

  static let easeSmoothOut = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
  static let easeOut = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)

  /// Scales a layer cleanly around its visual center without mutating `anchorPoint` or frame.
  static func centeredScaleTransform(for bounds: CGRect, scale: CGFloat) -> CATransform3D {
    guard scale != 1, bounds.width > 0, bounds.height > 0 else { return CATransform3DIdentity }
    let cx = bounds.midX
    let cy = bounds.midY
    var t = CATransform3DMakeTranslation(cx, cy, 0)
    t = CATransform3DScale(t, scale, scale, 1)
    return CATransform3DTranslate(t, -cx, -cy, 0)
  }

  static func animateScale(
    _ layer: CALayer?,
    to scale: CGFloat,
    duration: CFTimeInterval,
    timing: CAMediaTimingFunction = easeOut
  ) {
    guard let layer else { return }
    let target = reduceMotion ? CATransform3DIdentity : centeredScaleTransform(for: layer.bounds, scale: scale)
    if reduceMotion {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.transform = CATransform3DIdentity
      CATransaction.commit()
      return
    }
    let current = (layer.presentation()?.transform) ?? layer.transform
    let anim = CABasicAnimation(keyPath: "transform")
    anim.fromValue = NSValue(caTransform3D: current)
    anim.toValue = NSValue(caTransform3D: target)
    anim.duration = duration
    anim.timingFunction = timing
    anim.fillMode = .backwards
    layer.transform = target
    layer.add(anim, forKey: "orbit.scale")
  }

  /// Subtle GPU-only entrance (opacity + small translate/scale; opacity-only under Reduce Motion).
  static func animateEntrance(
    _ layer: CALayer?,
    fromOffsetY dy: CGFloat = 0,
    fromOffsetX dx: CGFloat = 0,
    fromScale: CGFloat = 1,
    fromOpacity: Float = 0,
    duration: CFTimeInterval = durationFast,
    timing: CAMediaTimingFunction = easeSmoothOut
  ) {
    guard let layer else { return }
    let opacity = CABasicAnimation(keyPath: "opacity")
    opacity.fromValue = fromOpacity
    opacity.toValue = layer.opacity
    opacity.duration = reduceMotion ? min(duration, durationQuick) : duration
    opacity.timingFunction = timing
    layer.add(opacity, forKey: "orbit.enter.opacity")

    guard !reduceMotion, (dx != 0 || dy != 0 || fromScale != 1) else { return }
    var start = centeredScaleTransform(for: layer.bounds, scale: fromScale)
    if dx != 0 || dy != 0 {
      start = CATransform3DConcat(start, CATransform3DMakeTranslation(dx, dy, 0))
    }
    let move = CABasicAnimation(keyPath: "transform")
    move.fromValue = NSValue(caTransform3D: start)
    move.toValue = NSValue(caTransform3D: CATransform3DIdentity)
    move.duration = duration
    move.timingFunction = timing
    layer.add(move, forKey: "orbit.enter.transform")
  }

  static func headingAttributed(_ text: String, size: CGFloat, weight: NSFont.Weight = .semibold) -> NSAttributedString {
    NSAttributedString(
      string: text,
      attributes: [
        .font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: LibraryPalette.primaryText,
        .kern: -0.028 * size,
      ]
    )
  }
}

/// Full-window Orbit Library built in pure AppKit + `CALayer` (zero SwiftUI / AttributeGraph
/// overhead, zero full-window CPU bitmap backings, and `CALayer.contents = cgImage` so
/// CoreGraphics RIP never retains multi-MB copies after the window closes).
///
/// The entire window, view controller, view model, and bounded caches are destroyed in
/// `windowWillClose` so Orbit keeps its low idle footprint when closed.
@MainActor
final class LibraryWindow: NSObject, NSWindowDelegate {
  /// Minimum size the user can freely drag-resize the Library window down to.
  static let minimumContentSize = NSSize(width: 860, height: 540)
  /// Floor used when computing the default launch size on compact screens.
  static let defaultFloorSize = NSSize(width: 1020, height: 640)
  /// Default opening content size when the application starts.
  static let targetContentSize = NSSize(width: 1340, height: 820)

  private var window: NSWindow?
  private var model: LibraryViewModel?
  private var viewController: OrbitLibraryViewController?
  /// In-memory preferred frame for the current app session only (not persisted across restarts,
  /// so a fresh launch always opens at the default size while reopen keeps the user's resize).
  private var sessionPreferredFrame: NSRect?

  var isOpen: Bool { window?.isVisible == true }
  var activeWindow: NSWindow? { window }
  var activeModel: LibraryViewModel? { model }
  /// The preview text scroll view (probes verify layout-loop guards).
  var previewTextScrollView: NSScrollView? { viewController?.previewTextScrollView }
  /// Current feed scroll frame (probes verify toast overlays cause zero layout shift).
  var feedScrollFrame: NSRect? { viewController?.feedScrollFrame }
  /// Current preview card frame (probes verify 50/50 split and zero layout shift).
  var previewCardFrame: NSRect? { viewController?.previewCardFrame }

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
      window.collectionBehavior.insert(.fullScreenPrimary)
      window.isReleasedWhenClosed = false
      window.delegate = self
      window.contentViewController = vc
      if let saved = sessionPreferredFrame, let clamped = Self.clampedFrame(saved) {
        window.setFrame(clamped, display: false)
      } else {
        window.setContentSize(initialSize)
        window.center()
      }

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

  func windowDidResize(_ notification: Notification) {
    guard let window, !window.styleMask.contains(.fullScreen) else { return }
    sessionPreferredFrame = window.frame
  }

  func windowDidMove(_ notification: Notification) {
    guard let window, !window.styleMask.contains(.fullScreen) else { return }
    sessionPreferredFrame = window.frame
  }

  func windowWillClose(_ notification: Notification) {
    if let window, !window.styleMask.contains(.fullScreen) {
      sessionPreferredFrame = window.frame
    }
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
    let width = min(targetContentSize.width, max(defaultFloorSize.width, floor(visible.width - 80)))
    let height = min(targetContentSize.height, max(defaultFloorSize.height, floor(visible.height - 80)))
    return NSSize(width: width, height: height)
  }

  private static func clampedFrame(_ frame: NSRect) -> NSRect? {
    let screens = NSScreen.screens
    guard let targetScreen = screens.first(where: { $0.visibleFrame.intersects(frame) }) ?? NSScreen.main ?? screens.first else {
      return nil
    }
    let visible = targetScreen.visibleFrame
    let width = min(visible.width, max(minimumContentSize.width, frame.width))
    let height = min(visible.height, max(minimumContentSize.height, frame.height))
    let x = min(max(visible.minX, frame.origin.x), visible.maxX - width)
    let y = min(max(visible.minY, frame.origin.y), visible.maxY - height)
    return NSRect(x: floor(x), y: floor(y), width: floor(width), height: floor(height))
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
  private let topSpecularLayer: CAGradientLayer?

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }

  init(
    fill: NSColor? = nil,
    border: NSColor? = nil,
    borderWidth: CGFloat = 0,
    cornerRadius: CGFloat = 0,
    topSpecular: Bool = false
  ) {
    self.fillColor = fill
    self.borderColor = border
    self.borderWidth = borderWidth
    self.cornerRadius = cornerRadius
    self.topSpecularLayer = topSpecular ? CAGradientLayer() : nil
    super.init(frame: .zero)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    if let topSpecularLayer {
      topSpecularLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
      topSpecularLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
      topSpecularLayer.colors = [
        NSColor.clear.cgColor,
        LibraryPalette.specular.cgColor,
        LibraryPalette.specular.withAlphaComponent(0.14).cgColor,
        NSColor.clear.cgColor,
      ]
      topSpecularLayer.locations = [0.0, 0.25, 0.72, 1.0]
      layer?.addSublayer(topSpecularLayer)
    }
    applyLayerStyle()
  }

  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    if let topSpecularLayer {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      let inset = min(cornerRadius, 12)
      topSpecularLayer.frame = CGRect(x: inset, y: 0, width: max(0, bounds.width - inset * 2), height: 1)
      CATransaction.commit()
    }
  }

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

/// Full-window Orbit backdrop rendered purely with GPU `CAGradientLayer` + `CAShapeLayer`
/// orbital tracks and `CAKeyframeAnimation` satellites (0 B image bitmaps, ~0% CPU, honors
/// macOS Reduce Motion, and stops/clears all animations immediately on window close).
private final class OrbitalBackdropView: NSView {
  private struct OrbitSpec {
    let radiusFactor: CGFloat
    let minRadius: CGFloat
    let trackAlpha: CGFloat
    let dotDiameter: CGFloat
    let dotAlpha: CGFloat
    let glowRadius: CGFloat
    let period: CFTimeInterval
    let startPhase: CGFloat
    let clockwise: Bool
  }

  private static let specs: [OrbitSpec] = [
    OrbitSpec(radiusFactor: 0.19, minRadius: 190, trackAlpha: 0.135, dotDiameter: 6.0, dotAlpha: 0.96, glowRadius: 10, period: 46, startPhase: 0.10, clockwise: true),
    OrbitSpec(radiusFactor: 0.32, minRadius: 310, trackAlpha: 0.088, dotDiameter: 4.5, dotAlpha: 0.80, glowRadius: 6, period: 84, startPhase: 0.61, clockwise: false),
    OrbitSpec(radiusFactor: 0.46, minRadius: 440, trackAlpha: 0.056, dotDiameter: 3.5, dotAlpha: 0.64, glowRadius: 4, period: 132, startPhase: 0.34, clockwise: true),
  ]

  private let primaryGlow = CAGradientLayer()
  private let secondaryGlow = CAGradientLayer()
  private let coreGlow = CAGradientLayer()
  private var trackLayers: [CAShapeLayer] = []
  private var satelliteLayers: [CALayer] = []
  private var lastLaidOutSize: CGSize = .zero
  private var isCleared = false

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    layer?.masksToBounds = true

    primaryGlow.type = .radial
    primaryGlow.startPoint = CGPoint(x: 0.78, y: 0.34)
    primaryGlow.endPoint = CGPoint(x: 0.24, y: 0.92)
    layer?.addSublayer(primaryGlow)

    secondaryGlow.type = .radial
    secondaryGlow.startPoint = CGPoint(x: 0.16, y: 0.88)
    secondaryGlow.endPoint = CGPoint(x: 0.68, y: 0.25)
    layer?.addSublayer(secondaryGlow)

    coreGlow.type = .radial
    coreGlow.startPoint = CGPoint(x: 0.5, y: 0.5)
    coreGlow.endPoint = CGPoint(x: 1.0, y: 1.0)
    layer?.addSublayer(coreGlow)

    for spec in Self.specs {
      let track = CAShapeLayer()
      track.fillColor = NSColor.clear.cgColor
      track.lineWidth = 1
      track.lineCap = .round
      layer?.addSublayer(track)
      trackLayers.append(track)

      let dot = CALayer()
      dot.bounds = CGRect(x: 0, y: 0, width: spec.dotDiameter, height: spec.dotDiameter)
      dot.cornerRadius = spec.dotDiameter / 2
      dot.shadowOffset = .zero
      dot.shadowRadius = spec.glowRadius
      dot.shadowOpacity = 0.85
      layer?.addSublayer(dot)
      satelliteLayers.append(dot)
    }

    applyColors()
  }

  required init?(coder: NSCoder) { nil }

  func clearBackdrop() {
    isCleared = true
    for dot in satelliteLayers {
      dot.removeAllAnimations()
    }
    for track in trackLayers {
      track.path = nil
    }
    lastLaidOutSize = .zero
  }

  override func layout() {
    super.layout()
    guard !isCleared, bounds.width > 0, bounds.height > 0 else { return }
    guard bounds.size != lastLaidOutSize else { return }
    lastLaidOutSize = bounds.size
    rebuildOrbits()
  }

  override func updateLayer() { applyColors() }
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    applyColors()
  }

  private func rebuildOrbits() {
    let w = bounds.width
    let h = bounds.height
    let center = CGPoint(x: w * 0.78, y: h * 0.35)
    let tilt: CGFloat = -17 * .pi / 180
    let aspect: CGFloat = 0.48
    let baseSpan = max(w, h)

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    primaryGlow.frame = bounds
    secondaryGlow.frame = bounds
    let coreSize: CGFloat = 140
    coreGlow.frame = CGRect(x: center.x - coreSize / 2, y: center.y - coreSize / 2, width: coreSize, height: coreSize)

    for (index, spec) in Self.specs.enumerated() {
      let rx = max(spec.minRadius, baseSpan * spec.radiusFactor)
      let ry = rx * aspect
      var transform = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: tilt)
      let rect = CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2)
      let path = CGPath(ellipseIn: rect, transform: &transform)

      let track = trackLayers[index]
      track.frame = bounds
      track.path = path

      // Place each satellite precisely on its ellipse at its staggered starting phase.
      let angle = spec.startPhase * 2 * .pi
      let startPoint = CGPoint(x: rx * cos(angle), y: ry * sin(angle)).applying(transform)
      let dot = satelliteLayers[index]
      dot.removeAnimation(forKey: "orbit.motion")
      dot.position = startPoint

      if !OrbitMotion.reduceMotion {
        // Construct a smooth elliptical loop starting at `startPhase` so the initial frame
        // and animated orbit match seamlessly with constant GPU-paced velocity.
        let loop = CGMutablePath()
        let steps = 96
        let dir: CGFloat = spec.clockwise ? 1 : -1
        for step in 0...steps {
          let theta = angle + dir * (CGFloat(step) / CGFloat(steps)) * 2 * .pi
          let pt = CGPoint(x: rx * cos(theta), y: ry * sin(theta)).applying(transform)
          if step == 0 { loop.move(to: pt) } else { loop.addLine(to: pt) }
        }
        loop.closeSubpath()

        let anim = CAKeyframeAnimation(keyPath: "position")
        anim.path = loop
        anim.duration = spec.period
        anim.calculationMode = .paced
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        dot.add(anim, forKey: "orbit.motion")
      }
    }
    CATransaction.commit()
  }

  private func applyColors() {
    layer?.backgroundColor = LibraryPalette.canvas.cgColor
    primaryGlow.colors = [
      LibraryPalette.accent.withAlphaComponent(0.082).cgColor,
      LibraryPalette.accent.withAlphaComponent(0.025).cgColor,
      NSColor.clear.cgColor,
    ]
    primaryGlow.locations = [0.0, 0.45, 1.0]

    secondaryGlow.colors = [
      LibraryPalette.starlight.withAlphaComponent(0.030).cgColor,
      NSColor.clear.cgColor,
    ]
    secondaryGlow.locations = [0.0, 1.0]

    coreGlow.colors = [
      LibraryPalette.accent.withAlphaComponent(0.14).cgColor,
      LibraryPalette.accent.withAlphaComponent(0.035).cgColor,
      NSColor.clear.cgColor,
    ]
    coreGlow.locations = [0.0, 0.45, 1.0]

    for (index, spec) in Self.specs.enumerated() {
      trackLayers[index].strokeColor = LibraryPalette.accent.withAlphaComponent(spec.trackAlpha).cgColor
      satelliteLayers[index].backgroundColor = LibraryPalette.starlight.withAlphaComponent(spec.dotAlpha).cgColor
      satelliteLayers[index].shadowColor = LibraryPalette.accent.cgColor
    }
  }
}

/// Displays a `CGImage` directly via `CALayer.contents` so CoreGraphics RIP software rasterization
/// (`ripc_AcquireRIPImageData`) is bypassed completely. Uses an inner sublayer so subtle hover zoom
/// stays cleanly clipped inside the view's rounded border with zero layout or bitmap overhead.
private final class CGImageLayerView: NSView {
  private let gravity: CALayerContentsGravity
  private let contentLayer = CALayer()
  private var isZoomed = false

  override var wantsUpdateLayer: Bool { true }

  init(gravity: CALayerContentsGravity, cornerRadius: CGFloat = 0, border: NSColor? = nil) {
    self.gravity = gravity
    super.init(frame: .zero)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    layer?.masksToBounds = true
    layer?.cornerRadius = cornerRadius
    layer?.cornerCurve = .continuous
    if let border {
      layer?.borderColor = border.cgColor
      layer?.borderWidth = 1
    }
    contentLayer.contentsGravity = gravity
    layer?.addSublayer(contentLayer)
  }

  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    contentLayer.frame = bounds
    if isZoomed && !OrbitMotion.reduceMotion {
      contentLayer.transform = OrbitMotion.centeredScaleTransform(for: bounds, scale: 1.03)
    }
    CATransaction.commit()
  }

  func setImage(_ cgImage: CGImage?, background: NSColor? = nil) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    contentLayer.contents = cgImage
    contentLayer.contentsGravity = gravity
    layer?.backgroundColor = background?.cgColor
    CATransaction.commit()
  }

  func setHoveredZoom(_ zoomed: Bool) {
    guard zoomed != isZoomed else { return }
    isZoomed = zoomed
    OrbitMotion.animateScale(
      contentLayer,
      to: zoomed ? 1.03 : 1.0,
      duration: zoomed ? 0.18 : OrbitMotion.durationQuick,
      timing: OrbitMotion.easeSmoothOut
    )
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
      imageView.contentTintColor = LibraryPalette.starlight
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
    moon.fillColor = LibraryPalette.starlight.cgColor
  }
}

/// Pure AppKit tactile button with optically centered `[icon + label]` layout, instant pointer-down
/// `scale(0.97)` feedback, drag-out press cancel, hover elevation, and `flashSuccess()` checkmark swap.
@MainActor
final class OrbitPillButton: NSView {
  var onPress: (() -> Void)?
  var isEnabled = true {
    didSet {
      alphaValue = isEnabled ? 1.0 : 0.45
      if !isEnabled { resetInteraction() }
    }
  }

  private let iconView = NSImageView()
  private let labelField = NSTextField(labelWithString: "")
  private var baseTitle: String
  private var baseSymbol: String?
  private var baseTextColor: NSColor
  private var baseFont: NSFont
  private var fillColor: NSColor
  private var hoverFillColor: NSColor?
  private var strokeColor: NSColor
  private var hoverStrokeColor: NSColor?
  private var cornerRadius: CGFloat
  private var iconSize: CGFloat
  private var horizontalPadding: CGFloat
  private var isHovered = false
  private var isPressed = false
  private var trackingAreaRef: NSTrackingArea?
  private var successResetTask: Task<Void, Never>?

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  init(
    title: String,
    symbol: String? = nil,
    fontSize: CGFloat = 12,
    weight: NSFont.Weight = .medium,
    textColor: NSColor = NSColor.white.withAlphaComponent(0.92),
    fill: NSColor = LibraryPalette.cardElevated,
    hoverFill: NSColor? = nil,
    border: NSColor = LibraryPalette.border,
    hoverBorder: NSColor? = nil,
    cornerRadius: CGFloat = 8,
    iconSize: CGFloat = 13,
    horizontalPadding: CGFloat = 12
  ) {
    self.baseTitle = title.trimmingCharacters(in: .whitespaces)
    self.baseSymbol = symbol
    self.baseTextColor = textColor
    self.baseFont = .systemFont(ofSize: fontSize, weight: weight)
    self.fillColor = fill
    self.hoverFillColor = hoverFill
    self.strokeColor = border
    self.hoverStrokeColor = hoverBorder
    self.cornerRadius = cornerRadius
    self.iconSize = iconSize
    self.horizontalPadding = horizontalPadding
    super.init(frame: .zero)
    wantsLayer = true
    layerContentsRedrawPolicy = .never

    iconView.imageScaling = .scaleProportionallyDown
    iconView.wantsLayer = true
    addSubview(iconView)

    labelField.usesSingleLineMode = true
    labelField.lineBreakMode = .byTruncatingTail
    labelField.alignment = .center
    addSubview(labelField)

    applyContent(title: baseTitle, symbol: baseSymbol, textColor: baseTextColor, font: baseFont)
    applyColors(animated: false)
  }

  required init?(coder: NSCoder) { nil }

  var fittingWidth: CGFloat {
    let hasIcon = iconView.image != nil
    let hasText = !labelField.stringValue.isEmpty
    let textW = hasText ? ceil(labelField.fittingSize.width) : 0
    let gap: CGFloat = (hasIcon && hasText) ? 6 : 0
    let iconW: CGFloat = hasIcon ? iconSize : 0
    return horizontalPadding * 2 + iconW + gap + textW
  }

  override func updateLayer() { applyColors(animated: false) }
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    applyColors(animated: false)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
    let area = NSTrackingArea(
      rect: .zero,
      options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    trackingAreaRef = area
    addTrackingArea(area)
  }

  func setTitleText(_ title: String, symbol: String? = nil, textColor: NSColor? = nil, weight: NSFont.Weight? = nil) {
    cancelFeedback()
    baseTitle = title.trimmingCharacters(in: .whitespaces)
    if let symbol { baseSymbol = symbol }
    if let textColor { baseTextColor = textColor }
    if let weight { baseFont = .systemFont(ofSize: baseFont.pointSize, weight: weight) }
    applyContent(title: baseTitle, symbol: baseSymbol, textColor: baseTextColor, font: baseFont)
    needsLayout = true
  }

  func setColors(fill: NSColor, hoverFill: NSColor? = nil, border: NSColor, hoverBorder: NSColor? = nil) {
    fillColor = fill
    hoverFillColor = hoverFill
    strokeColor = border
    hoverStrokeColor = hoverBorder
    applyColors(animated: false)
  }

  /// Swaps the button's icon to a crisp emerald checkmark for 1.15 s (`transitions-dev` icon-swap).
  func flashSuccess(title: String? = nil) {
    successResetTask?.cancel()
    let isLightFill = fillColor == .white || fillColor == LibraryPalette.starlight
    let checkColor: NSColor = isLightFill ? NSColor(srgbRed: 0.04, green: 0.50, blue: 0.32, alpha: 1) : LibraryPalette.success
    let displayTitle = title ?? baseTitle
    applyContent(title: displayTitle, symbol: "checkmark", textColor: title != nil ? checkColor : baseTextColor, iconTint: checkColor, font: baseFont)
    OrbitMotion.animateEntrance(iconView.layer, fromScale: 0.84, fromOpacity: 0.15, duration: OrbitMotion.durationFast)
    needsLayout = true

    successResetTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(1_150))
      guard !Task.isCancelled, let self else { return }
      self.applyContent(title: self.baseTitle, symbol: self.baseSymbol, textColor: self.baseTextColor, font: self.baseFont)
      OrbitMotion.animateEntrance(self.iconView.layer, fromScale: 0.90, fromOpacity: 0.25, duration: OrbitMotion.durationQuick)
      self.needsLayout = true
    }
  }

  func cancelFeedback() {
    successResetTask?.cancel()
    successResetTask = nil
  }

  private func applyContent(
    title: String,
    symbol: String?,
    textColor: NSColor,
    iconTint: NSColor? = nil,
    font: NSFont
  ) {
    if let symbol, let raw = NSImage(systemSymbolName: symbol, accessibilityDescription: title.isEmpty ? symbol : title) {
      let config = NSImage.SymbolConfiguration(pointSize: max(11, iconSize - 1), weight: .medium)
      iconView.image = raw.withSymbolConfiguration(config) ?? raw
      iconView.contentTintColor = iconTint ?? textColor
      iconView.isHidden = false
    } else {
      iconView.image = nil
      iconView.isHidden = true
    }
    labelField.stringValue = title
    labelField.font = font
    labelField.textColor = textColor
    labelField.isHidden = title.isEmpty
  }

  private func effectiveFill() -> NSColor {
    if isHovered || isPressed {
      if let hoverFillColor { return hoverFillColor }
      if fillColor == .clear { return LibraryPalette.hoverFill }
      if fillColor == .white || fillColor == LibraryPalette.starlight { return LibraryPalette.starlightHover }
      return LibraryPalette.cardHover
    }
    return fillColor
  }

  private func effectiveBorder() -> NSColor {
    if isHovered || isPressed {
      if let hoverStrokeColor { return hoverStrokeColor }
      return strokeColor == .clear ? .clear : LibraryPalette.borderStrong
    }
    return strokeColor
  }

  private func applyColors(animated: Bool) {
    let bg = effectiveFill().cgColor
    let border = effectiveBorder().cgColor
    let bw: CGFloat = (effectiveBorder() == .clear) ? 0 : 1
    CATransaction.begin()
    CATransaction.setDisableActions(!animated || OrbitMotion.reduceMotion)
    CATransaction.setAnimationDuration(isHovered ? 0.14 : 0.11)
    CATransaction.setAnimationTimingFunction(OrbitMotion.easeOut)
    layer?.backgroundColor = bg
    layer?.borderColor = border
    layer?.borderWidth = bw
    layer?.cornerRadius = cornerRadius
    layer?.cornerCurve = .continuous
    CATransaction.commit()
  }

  private func resetInteraction() {
    isHovered = false
    isPressed = false
    applyColors(animated: false)
    OrbitMotion.animateScale(layer, to: 1.0, duration: OrbitMotion.durationQuick)
  }

  override func mouseEntered(with event: NSEvent) {
    guard isEnabled else { return }
    isHovered = true
    applyColors(animated: true)
  }

  override func mouseExited(with event: NSEvent) {
    isHovered = false
    if isPressed {
      isPressed = false
      OrbitMotion.animateScale(layer, to: 1.0, duration: OrbitMotion.durationQuick)
    }
    applyColors(animated: true)
  }

  override func mouseDown(with event: NSEvent) {
    guard isEnabled else { return }
    isPressed = true
    applyColors(animated: true)
    OrbitMotion.animateScale(layer, to: OrbitMotion.scalePress, duration: OrbitMotion.durationPress)
  }

  override func mouseDragged(with event: NSEvent) {
    guard isEnabled else { return }
    let inside = bounds.contains(convert(event.locationInWindow, from: nil))
    if inside != isPressed {
      isPressed = inside
      OrbitMotion.animateScale(
        layer,
        to: inside ? OrbitMotion.scalePress : 1.0,
        duration: inside ? OrbitMotion.durationPress : OrbitMotion.durationQuick
      )
      applyColors(animated: true)
    }
  }

  override func mouseUp(with event: NSEvent) {
    guard isEnabled else { return }
    let inside = bounds.contains(convert(event.locationInWindow, from: nil))
    isPressed = false
    OrbitMotion.animateScale(layer, to: 1.0, duration: OrbitMotion.durationQuick, timing: OrbitMotion.easeSmoothOut)
    applyColors(animated: true)
    if inside {
      onPress?()
    }
  }

  override func layout() {
    super.layout()
    let w = bounds.width
    let h = bounds.height
    guard w > 0, h > 0 else { return }
    let hasIcon = !iconView.isHidden
    let hasText = !labelField.isHidden
    let pad = min(horizontalPadding, 6)
    let textW = hasText ? min(max(0, w - (hasIcon ? iconSize + pad * 2 + 6 : pad * 2)), ceil(labelField.fittingSize.width) + 2) : 0
    let textH = hasText ? ceil(labelField.fittingSize.height) : 0
    let gap: CGFloat = (hasIcon && hasText) ? 6 : 0
    let groupW = (hasIcon ? iconSize : 0) + gap + textW
    var x = floor((w - groupW) / 2)
    if hasIcon {
      iconView.frame = NSRect(x: x, y: floor((h - iconSize) / 2), width: iconSize, height: iconSize)
      x += iconSize + gap
    }
    if hasText {
      labelField.frame = NSRect(x: x, y: floor((h - textH) / 2), width: textW, height: textH)
    }
  }
}

/// Gliding active selection pill for the sidebar: subtle smoked glass fill paired with
/// a crisp 2.5 pt rounded champagne left accent bar.
private final class SidebarActivePillView: NSView {
  private let accentBar = CALayer()

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    accentBar.cornerRadius = 1.25
    layer?.addSublayer(accentBar)
    applyColors()
  }

  required init?(coder: NSCoder) { nil }
  override func updateLayer() { applyColors() }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let barH = min(18, max(12, bounds.height - 16))
    accentBar.frame = CGRect(x: 3.0, y: floor((bounds.height - barH) / 2), width: 2.5, height: barH)
    CATransaction.commit()
  }

  private func applyColors() {
    layer?.backgroundColor = LibraryPalette.sidebarSelectedFill.cgColor
    layer?.borderColor = LibraryPalette.sidebarSelectedBorder.cgColor
    layer?.borderWidth = 0.75
    layer?.cornerRadius = 9
    layer?.cornerCurve = .continuous
    accentBar.backgroundColor = LibraryPalette.accent.cgColor
  }
}

private final class SidebarNavButton: NSView {
  enum Tier {
    case primary
    case secondary
  }

  var onPress: (() -> Void)?
  private let iconView = NSImageView()
  private let appIconLayer = CGImageLayerView(gravity: .resizeAspect, cornerRadius: 4)
  private let titleField = NSTextField(labelWithString: "")
  private let countBadge = FlippedLayerView(fill: LibraryPalette.selectedFill, cornerRadius: 9)
  private let countField = NSTextField(labelWithString: "")
  private let shortcutField = NSTextField(labelWithString: "")
  private let selfAccentBar = CALayer()
  private let tier: Tier
  private let titleText: String
  private var isSelected = false
  private var usesSharedPill = false
  private var hasCountBadge = false
  private var hasShortcut = false
  private var isHovered = false
  private var isPressed = false
  private var trackingAreaRef: NSTrackingArea?

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  init(
    title: String,
    symbol: String? = nil,
    appIcon: CGImage? = nil,
    count: Int? = nil,
    shortcutHint: String? = nil,
    tier: Tier = .secondary,
    selected: Bool,
    usesSharedPill: Bool = false
  ) {
    self.tier = tier
    self.titleText = title
    self.isSelected = selected
    self.usesSharedPill = usesSharedPill
    super.init(frame: .zero)
    wantsLayer = true
    layerContentsRedrawPolicy = .never

    selfAccentBar.cornerRadius = 1.25
    selfAccentBar.backgroundColor = LibraryPalette.accent.cgColor
    selfAccentBar.isHidden = !(selected && !usesSharedPill)
    layer?.addSublayer(selfAccentBar)

    if let appIcon {
      appIconLayer.setImage(appIcon)
      addSubview(appIconLayer)
    } else if let symbol, let raw = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
      let ptSize: CGFloat = tier == .primary ? 14 : 13.5
      let weight: NSFont.Weight = selected ? .semibold : .medium
      let config = NSImage.SymbolConfiguration(pointSize: ptSize, weight: weight)
      iconView.image = raw.withSymbolConfiguration(config) ?? raw
      iconView.contentTintColor = selected ? LibraryPalette.accent : LibraryPalette.sidebarInactiveIcon
      iconView.imageScaling = .scaleProportionallyDown
      addSubview(iconView)
    }

    titleField.lineBreakMode = .byTruncatingTail
    titleField.usesSingleLineMode = true
    addSubview(titleField)
    applyTitleAttributes(hovered: false)

    if let count, count > 0 {
      hasCountBadge = true
      countField.stringValue = "\(count)"
      countField.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: selected ? .semibold : .medium)
      countField.textColor = selected ? LibraryPalette.accent : LibraryPalette.mutedText
      countField.alignment = selected ? .center : .right
      if selected {
        countBadge.addSubview(countField)
        addSubview(countBadge)
      } else {
        addSubview(countField)
      }
    } else if let shortcutHint, !shortcutHint.isEmpty {
      hasShortcut = true
      shortcutField.stringValue = shortcutHint
      shortcutField.font = .monospacedSystemFont(ofSize: 10.5, weight: .medium)
      shortcutField.textColor = selected ? LibraryPalette.accent.withAlphaComponent(0.85) : LibraryPalette.mutedText
      shortcutField.alignment = .right
      addSubview(shortcutField)
    }

    applyStyle(animated: false)
  }

  required init?(coder: NSCoder) { nil }
  override func updateLayer() { applyStyle(animated: false) }

  private func applyTitleAttributes(hovered: Bool) {
    let size: CGFloat = tier == .primary ? 14 : 13.5
    let weight: NSFont.Weight = isSelected
      ? (tier == .primary ? .semibold : .medium)
      : (tier == .primary ? .medium : .regular)
    let color: NSColor = isSelected
      ? LibraryPalette.primaryText
      : (hovered ? LibraryPalette.sidebarHoverText : LibraryPalette.sidebarInactiveText)
    let kern: CGFloat = tier == .primary ? -0.18 : -0.12
    titleField.attributedStringValue = NSAttributedString(
      string: titleText,
      attributes: [
        .font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: color,
        .kern: kern,
      ]
    )
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
    let area = NSTrackingArea(
      rect: .zero,
      options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
      owner: self,
      userInfo: nil
    )
    trackingAreaRef = area
    addTrackingArea(area)
  }

  private func applyStyle(animated: Bool) {
    let showSelfPill = isSelected && !usesSharedPill
    let bg: NSColor = showSelfPill
      ? LibraryPalette.sidebarSelectedFill
      : (isHovered && !isSelected ? LibraryPalette.hoverFill : .clear)
    let border: NSColor = showSelfPill ? LibraryPalette.sidebarSelectedBorder : .clear
    CATransaction.begin()
    CATransaction.setDisableActions(!animated || OrbitMotion.reduceMotion)
    CATransaction.setAnimationDuration(0.12)
    CATransaction.setAnimationTimingFunction(OrbitMotion.easeOut)
    layer?.backgroundColor = bg.cgColor
    layer?.borderColor = border.cgColor
    layer?.borderWidth = showSelfPill ? 0.75 : 0
    layer?.cornerRadius = 9
    layer?.cornerCurve = .continuous
    selfAccentBar.isHidden = !showSelfPill
    CATransaction.commit()
  }

  override func layout() {
    super.layout()
    let w = bounds.width
    let h = bounds.height
    let barH = min(18, max(12, h - 16))
    selfAccentBar.frame = CGRect(x: 3.0, y: floor((h - barH) / 2), width: 2.5, height: barH)

    let iconSide: CGFloat = appIconLayer.superview != nil ? 16 : 16
    iconView.frame = NSRect(x: 12, y: floor((h - iconSide) / 2), width: iconSide, height: iconSide)
    appIconLayer.frame = NSRect(x: 12, y: floor((h - iconSide) / 2), width: iconSide, height: iconSide)

    var trailingReserved: CGFloat = 10
    if hasCountBadge {
      if isSelected {
        let badgeW = max(24, ceil(countField.fittingSize.width) + 12)
        let badgeH: CGFloat = 19
        countBadge.frame = NSRect(x: w - 10 - badgeW, y: floor((h - badgeH) / 2), width: badgeW, height: badgeH)
        countField.frame = NSRect(x: 0, y: 2, width: badgeW, height: 15)
        trailingReserved = badgeW + 16
      } else {
        let countW: CGFloat = max(24, ceil(countField.fittingSize.width) + 4)
        countField.frame = NSRect(x: w - 12 - countW, y: floor((h - 15) / 2), width: countW, height: 15)
        trailingReserved = countW + 18
      }
    } else if hasShortcut {
      let scW: CGFloat = 28
      shortcutField.frame = NSRect(x: w - 12 - scW, y: floor((h - 14) / 2), width: scW, height: 14)
      trailingReserved = scW + 16
    }

    let titleH: CGFloat = 19
    titleField.frame = NSRect(x: 38, y: floor((h - titleH) / 2), width: max(40, w - 38 - trailingReserved), height: titleH)
  }

  override func mouseEntered(with event: NSEvent) {
    isHovered = true
    if !isSelected {
      applyTitleAttributes(hovered: true)
      if iconView.superview != nil {
        iconView.contentTintColor = LibraryPalette.sidebarHoverText.withAlphaComponent(0.82)
      }
    }
    applyStyle(animated: true)
  }

  override func mouseExited(with event: NSEvent) {
    isHovered = false
    if isPressed {
      isPressed = false
      OrbitMotion.animateScale(layer, to: 1.0, duration: OrbitMotion.durationQuick)
    }
    if !isSelected {
      applyTitleAttributes(hovered: false)
      if iconView.superview != nil {
        iconView.contentTintColor = LibraryPalette.sidebarInactiveIcon
      }
    }
    applyStyle(animated: true)
  }

  override func mouseDown(with event: NSEvent) {
    isPressed = true
    OrbitMotion.animateScale(layer, to: 0.98, duration: OrbitMotion.durationPress)
  }

  override func mouseUp(with event: NSEvent) {
    let inside = bounds.contains(convert(event.locationInWindow, from: nil))
    isPressed = false
    OrbitMotion.animateScale(layer, to: 1.0, duration: OrbitMotion.durationQuick, timing: OrbitMotion.easeSmoothOut)
    if inside {
      onPress?()
    }
  }
}

// MARK: - Feed Table View & Row Cells

private final class LibraryFeedTableView: NSTableView {
  var onHoverRow: ((Int?) -> Void)?
  var onContextMenuForRow: ((Int) -> NSMenu?)?
  var onArrowStep: ((Int) -> Void)?
  private var trackingAreaRef: NSTrackingArea?
  private var lastHoveredRow: Int?

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func keyDown(with event: NSEvent) {
    switch event.keyCode {
    case 126: onArrowStep?(-1) // Up arrow (instant, no animation)
    case 125: onArrowStep?(1)  // Down arrow (instant, no animation)
    default: super.keyDown(with: event)
    }
  }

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
  private let rowHighlight = FlippedLayerView(fill: .clear, border: .clear, borderWidth: 1, cornerRadius: 11)
  private let selectionBar = FlippedLayerView(fill: LibraryPalette.accent, cornerRadius: 1.5)
  private let timeLabel = NSTextField(labelWithString: "")
  private let thumbView = CGImageLayerView(gravity: .resizeAspectFill, cornerRadius: 7, border: LibraryPalette.borderStrong)
  private let titleLabel = NSTextField(labelWithString: "")
  private let appIconView = CGImageLayerView(gravity: .resizeAspect, cornerRadius: 2)
  private let metaLineLabel = NSTextField(labelWithString: "")
  private let pinIcon = NSImageView()
  private let separator = NSView()
  private let actionBar = FlippedLayerView(
    fill: LibraryPalette.floatingPill,
    border: LibraryPalette.borderStrong,
    borderWidth: 1,
    cornerRadius: 8
  )
  private let copyBtn = OrbitPillButton(title: "", symbol: "doc.on.doc", textColor: LibraryPalette.primaryText, fill: LibraryPalette.cardElevated, border: .clear, cornerRadius: 5, iconSize: 12, horizontalPadding: 0)
  private let saveBtn = OrbitPillButton(title: "", symbol: "lock.doc", textColor: LibraryPalette.primaryText, fill: LibraryPalette.cardElevated, border: .clear, cornerRadius: 5, iconSize: 12, horizontalPadding: 0)
  private let pinBtn = OrbitPillButton(title: "", symbol: "pin", textColor: LibraryPalette.primaryText, fill: LibraryPalette.cardElevated, border: .clear, cornerRadius: 5, iconSize: 12, horizontalPadding: 0)
  private let moreBtn = OrbitPillButton(title: "", symbol: "ellipsis", textColor: LibraryPalette.subtleText, fill: .clear, border: .clear, cornerRadius: 5, iconSize: 12, horizontalPadding: 0)

  var itemID: ItemID?
  private var isImageItem = false
  private var hasAppIcon = false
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

    addSubview(rowHighlight)
    addSubview(selectionBar)

    timeLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    timeLabel.usesSingleLineMode = true
    timeLabel.lineBreakMode = .byClipping
    addSubview(timeLabel)

    addSubview(thumbView)

    titleLabel.font = .systemFont(ofSize: 13.5, weight: .regular)
    titleLabel.textColor = LibraryPalette.primaryText
    titleLabel.usesSingleLineMode = true
    titleLabel.maximumNumberOfLines = 1
    titleLabel.lineBreakMode = .byTruncatingTail
    addSubview(titleLabel)

    addSubview(appIconView)

    metaLineLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
    metaLineLabel.textColor = LibraryPalette.mutedText
    metaLineLabel.usesSingleLineMode = true
    metaLineLabel.lineBreakMode = .byTruncatingTail
    addSubview(metaLineLabel)

    pinIcon.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "Pinned")
    pinIcon.contentTintColor = LibraryPalette.accent
    pinIcon.imageScaling = .scaleProportionallyDown
    addSubview(pinIcon)

    separator.wantsLayer = true
    separator.layerContentsRedrawPolicy = .never
    separator.layer?.backgroundColor = LibraryPalette.border.withAlphaComponent(0.065).cgColor
    addSubview(separator)

    actionBar.layer?.shadowColor = NSColor.black.cgColor
    actionBar.layer?.shadowOpacity = 0.45
    actionBar.layer?.shadowRadius = 10
    actionBar.layer?.shadowOffset = CGSize(width: 0, height: -2)
    actionBar.layer?.masksToBounds = false

    copyBtn.toolTip = "Copy to clipboard"
    copyBtn.onPress = { [weak self] in
      self?.copyBtn.flashSuccess()
      self?.onCopy?()
    }
    saveBtn.onPress = { [weak self] in
      self?.saveBtn.flashSuccess()
      self?.onSave?()
    }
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
    timeLabel.textColor = selected ? LibraryPalette.accent : LibraryPalette.mutedText

    let titleText = isImageItem ? item.title : item.title.trimmingCharacters(in: .whitespacesAndNewlines)
    titleLabel.stringValue = titleText
    titleLabel.font = .systemFont(ofSize: isImageItem ? 13 : 13.5, weight: selected ? .medium : .regular)
    titleLabel.textColor = selected ? LibraryPalette.starlight : LibraryPalette.primaryText

    thumbView.isHidden = !isImageItem
    if isImageItem {
      thumbView.setImage(thumbnail, background: LibraryPalette.cardElevated)
      thumbView.setHoveredZoom(hovered)
    } else {
      thumbView.setImage(nil)
      thumbView.setHoveredZoom(false)
    }

    hasAppIcon = appIcon != nil
    appIconView.isHidden = !hasAppIcon
    appIconView.setImage(appIcon)

    let category = LibraryCategory.classify(item)
    if let appName, !appName.isEmpty {
      metaLineLabel.stringValue = "\(appName)  ·  \(category.displayName)"
    } else {
      metaLineLabel.stringValue = category.displayName
    }
    metaLineLabel.textColor = selected ? LibraryPalette.subtleText : LibraryPalette.mutedText

    pinIcon.isHidden = !item.isPinned
    separator.isHidden = !showSeparator || selected
    selectionBar.isHidden = !selected

    saveBtn.setTitleText(
      "",
      symbol: isImageItem ? "square.and.arrow.down" : "lock.doc"
    )
    saveBtn.toolTip = isImageItem ? "Save image to folder" : "Save text to secure .txt"
    pinBtn.setTitleText("", symbol: item.isPinned ? "pin.fill" : "pin")
    pinBtn.toolTip = item.isPinned ? "Unpin" : "Pin"

    let showBar = selected || hovered
    actionBar.isHidden = !showBar
    actionBar.layer?.opacity = showBar ? 1 : 0
    applyRowBackground(animated: false)
    needsLayout = true
  }

  func updateThumbnail(_ image: CGImage?) {
    guard isImageItem else { return }
    thumbView.setImage(image, background: LibraryPalette.cardElevated)
  }

  func updateInteraction(selected: Bool, hovered: Bool) {
    let wasShowingBar = !actionBar.isHidden
    let shouldShowBar = selected || hovered
    isSelectedRow = selected
    isHoveredRow = hovered
    timeLabel.textColor = selected ? LibraryPalette.accent : LibraryPalette.mutedText
    titleLabel.font = .systemFont(ofSize: isImageItem ? 13 : 13.5, weight: selected ? .medium : .regular)
    titleLabel.textColor = selected ? LibraryPalette.starlight : LibraryPalette.primaryText
    metaLineLabel.textColor = selected ? LibraryPalette.subtleText : LibraryPalette.mutedText
    selectionBar.isHidden = !selected
    if isImageItem {
      thumbView.setHoveredZoom(hovered)
    }

    if shouldShowBar && !wasShowingBar {
      actionBar.isHidden = false
      actionBar.layer?.opacity = 1
      OrbitMotion.animateEntrance(
        actionBar.layer,
        fromOffsetY: 2,
        fromScale: 0.96,
        fromOpacity: 0,
        duration: 0.14,
        timing: OrbitMotion.easeSmoothOut
      )
    } else if !shouldShowBar && wasShowingBar {
      actionBar.isHidden = true
      actionBar.layer?.opacity = 0
    }
    applyRowBackground(animated: true)
  }

  func clearResources() {
    copyBtn.cancelFeedback()
    saveBtn.cancelFeedback()
    thumbView.setImage(nil)
    appIconView.setImage(nil)
  }

  private func applyRowBackground(animated: Bool) {
    let bg: NSColor = isSelectedRow
      ? LibraryPalette.selectedFill
      : (isHoveredRow ? LibraryPalette.hoverFill : .clear)
    let border: NSColor = isSelectedRow ? LibraryPalette.selectedBorder : .clear
    rowHighlight.fillColor = bg
    rowHighlight.borderColor = border
    rowHighlight.borderWidth = isSelectedRow ? 1 : 0
    CATransaction.begin()
    CATransaction.setDisableActions(!animated || OrbitMotion.reduceMotion)
    CATransaction.setAnimationDuration(isHoveredRow ? 0.14 : 0.10)
    CATransaction.setAnimationTimingFunction(OrbitMotion.easeOut)
    rowHighlight.layer?.backgroundColor = bg.cgColor
    rowHighlight.layer?.borderColor = border.cgColor
    rowHighlight.layer?.borderWidth = isSelectedRow ? 1 : 0
    CATransaction.commit()
    layer?.backgroundColor = NSColor.clear.cgColor
  }

  override func layout() {
    super.layout()
    let w = bounds.width
    let h = bounds.height
    rowHighlight.frame = NSRect(x: 4, y: 2, width: max(0, w - 8), height: max(0, h - 4))
    selectionBar.frame = NSRect(x: 8, y: 14, width: 2.5, height: max(14, h - 28))
    timeLabel.frame = NSRect(x: 18, y: 14, width: 58, height: 16)

    var contentX: CGFloat = 82
    if isImageItem {
      thumbView.frame = NSRect(x: contentX, y: floor((h - 50) / 2), width: 74, height: 50)
      contentX += 86
    }

    let contentW = max(80, w - contentX - 18)
    let titleY: CGFloat = isImageItem ? 14 : 13
    titleLabel.frame = NSRect(x: contentX, y: titleY, width: contentW, height: 18)

    let metaY = titleY + 23
    var mx = contentX
    if hasAppIcon {
      appIconView.frame = NSRect(x: mx, y: metaY + 2, width: 12, height: 12)
      mx += 17
    }
    let barW: CGFloat = 114
    let barH: CGFloat = 28
    let barX = max(contentX, w - barW - 12)
    let showBar = isSelectedRow || isHoveredRow
    actionBar.frame = NSRect(x: barX, y: h - barH - 8, width: barW, height: barH)
    copyBtn.frame = NSRect(x: 4, y: 2, width: 24, height: 24)
    saveBtn.frame = NSRect(x: 31, y: 2, width: 24, height: 24)
    pinBtn.frame = NSRect(x: 58, y: 2, width: 24, height: 24)
    moreBtn.frame = NSRect(x: 85, y: 2, width: 24, height: 24)

    let metaRightLimit = showBar ? (barX - 8) : (w - 20)
    let metaMaxW = max(32, metaRightLimit - mx - (isPinnedItem && !showBar ? 16 : 0))
    let metaW = min(metaMaxW, ceil(metaLineLabel.fittingSize.width) + 4)
    metaLineLabel.frame = NSRect(x: mx, y: metaY + 1, width: metaW, height: 15)
    mx += metaW + 6

    let showPin = isPinnedItem && (!showBar || mx + 11 <= barX - 6)
    pinIcon.isHidden = !showPin
    if showPin {
      pinIcon.frame = NSRect(x: mx, y: metaY + 3, width: 10.5, height: 10.5)
    }

    separator.frame = NSRect(x: 18, y: h - 1, width: max(0, w - 36), height: 1)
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
    label.frame = NSRect(x: 16, y: bounds.height - 17, width: max(0, bounds.width - 32), height: 14)
  }
}

private final class FeedLoadMoreCellView: NSTableCellView {
  private let button = OrbitPillButton(title: "Load more clips", fill: LibraryPalette.card, border: LibraryPalette.borderStrong, cornerRadius: 8)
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

private final class LibraryRootKeyView: NSView {
  var onCommandFind: (() -> Void)?
  var onCommandSettings: (() -> Void)?
  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    layer?.backgroundColor = LibraryPalette.canvas.cgColor
  }

  required init?(coder: NSCoder) { nil }

  override func updateLayer() {
    layer?.backgroundColor = LibraryPalette.canvas.cgColor
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
      let key = event.charactersIgnoringModifiers?.lowercased()
      if key == "f" {
        onCommandFind?()
        return true
      }
      if key == "," {
        onCommandSettings?()
        return true
      }
    }
    return super.performKeyEquivalent(with: event)
  }
}

@MainActor
final class OrbitLibraryViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
  private enum FeedRow {
    case header(String)
    case item(ItemSummary, isLastInGroup: Bool)
    case loadMore
  }

  private let model: LibraryViewModel

  // Root containers — subtle GPU-animated orbital backdrop spans behind the whole window.
  private let workspaceBackdrop = OrbitalBackdropView()
  private let sidebarView = FlippedLayerView(fill: LibraryPalette.sidebar)
  private let sidebarDivider = FlippedLayerView(fill: LibraryPalette.border)

  // Sidebar controls + gliding active indicator (`transitions-dev` tabs-sliding)
  private let brandMark = OrbitBrandMarkView()
  private let brandTitle = NSTextField(labelWithString: "Orbit")
  private let sidebarScroll = NSScrollView()
  private let sidebarDoc = FlippedLayerView()
  private let sidebarActivePill = SidebarActivePillView()
  private var lastSidebarPillFrame: NSRect?
  private var lastSidebarWidth: CGFloat = 244
  private let sidebarFooterDivider = FlippedLayerView(fill: LibraryPalette.border)
  private let sidebarFooter = FlippedLayerView()

  // Library workspace header + floating toast (zero layout shift)
  private let libraryContainer = FlippedLayerView()
  private let headingLabel = NSTextField(labelWithString: "All Clipboard History")
  private let statsLabel = NSTextField(labelWithString: "")
  private let exportViewBtn = OrbitPillButton(title: "Export .txt", symbol: "lock.doc", textColor: LibraryPalette.primaryText, fill: LibraryPalette.card, border: LibraryPalette.borderStrong, cornerRadius: 9, iconSize: 12.5, horizontalPadding: 13)
  private let bannerView = FlippedLayerView(fill: LibraryPalette.floatingPill, border: LibraryPalette.borderStrong, borderWidth: 1, cornerRadius: 10, topSpecular: true)
  private let bannerIcon = NSImageView()
  private let bannerText = NSTextField(labelWithString: "")
  private let bannerRevealBtn = OrbitPillButton(title: "Reveal", fontSize: 11.5, weight: .semibold, textColor: LibraryPalette.accent, fill: LibraryPalette.selectedFill, border: LibraryPalette.selectedBorder, cornerRadius: 6, horizontalPadding: 8)
  private var isBannerVisible = false

  // Left 50%: smoked glass search + open borderless feed table
  private let searchBox = FlippedLayerView(fill: LibraryPalette.card, border: LibraryPalette.border, borderWidth: 1, cornerRadius: 11, topSpecular: true)
  private let searchIcon = NSImageView()
  private let searchField = NSTextField()
  private let searchHintPill = FlippedLayerView(fill: LibraryPalette.cardElevated, border: LibraryPalette.border, borderWidth: 0.75, cornerRadius: 5)
  private let searchHintLabel = NSTextField(labelWithString: "⌘F")
  private let searchClearBtn = OrbitPillButton(title: "", symbol: "xmark.circle.fill", textColor: LibraryPalette.subtleText, fill: .clear, hoverFill: .clear, border: .clear, cornerRadius: 8, iconSize: 13, horizontalPadding: 0)
  private var isSearchEditing = false
  private let feedBackdrop = FlippedLayerView(fill: LibraryPalette.feedGlass, border: LibraryPalette.border, borderWidth: 1, cornerRadius: 14, topSpecular: true)
  private let feedScroll = NSScrollView()
  private let feedTable = LibraryFeedTableView()
  private let feedEmptyView = FlippedLayerView()
  private let feedEmptyMark = OrbitBrandMarkView()
  private let feedEmptyLabel = NSTextField(labelWithString: "No saved clips in this view")

  // Right 50%: full-height smoked obsidian glass preview stage over Saturn's glowing rings
  private let previewCard = FlippedLayerView(fill: LibraryPalette.card, border: LibraryPalette.borderStrong, borderWidth: 1, cornerRadius: 16, topSpecular: true)
  private let previewHeader = FlippedLayerView(fill: LibraryPalette.previewFooter.withAlphaComponent(0.52))
  private let previewAccentDot = FlippedLayerView(fill: LibraryPalette.accent, cornerRadius: 3)
  private let previewTypeLabel = NSTextField(labelWithString: "Text Preview")
  private let previewCatPill = FlippedLayerView(fill: LibraryPalette.selectedFill, border: LibraryPalette.selectedBorder, borderWidth: 0.75, cornerRadius: 6)
  private let previewCatLabel = NSTextField(labelWithString: "")
  private let previewAppIcon = CGImageLayerView(gravity: .resizeAspect, cornerRadius: 2)
  private let previewAppLabel = NSTextField(labelWithString: "")
  private let previewHeaderLine = FlippedLayerView(fill: LibraryPalette.border)
  private let previewTextScroll = NSScrollView()
  private let previewTextView = NSTextView(usingTextLayoutManager: false)
  private let previewImageView = CGImageLayerView(gravity: .resizeAspect, cornerRadius: 10)
  private let previewSpinner = NSProgressIndicator()
  private let previewFooterLine = FlippedLayerView(fill: LibraryPalette.border)
  private let previewFooter = FlippedLayerView(fill: LibraryPalette.previewFooter)
  private let previewMetaLabel = NSTextField(labelWithString: "")
  private let primarySaveBtn = OrbitPillButton(title: "Save Secure .txt", symbol: "lock.doc", fontSize: 12.5, weight: .semibold, textColor: LibraryPalette.darkInk, fill: LibraryPalette.starlight, hoverFill: LibraryPalette.starlightHover, border: .clear, cornerRadius: 9, iconSize: 13, horizontalPadding: 14)
  private let saveAsBtn = OrbitPillButton(title: "Save As…", fontSize: 12, weight: .medium, textColor: LibraryPalette.primaryText)
  private let copyPreviewBtn = OrbitPillButton(title: "Copy", fontSize: 12, weight: .medium, textColor: LibraryPalette.primaryText)
  private let plainTextBtn = OrbitPillButton(title: "Plain Text", fontSize: 12, weight: .medium, textColor: LibraryPalette.primaryText)
  private let folderIcon = NSImageView()
  private let folderPathLabel = NSTextField(labelWithString: "")
  private let folderChangeBtn = OrbitPillButton(title: "Change…", fontSize: 11, textColor: LibraryPalette.accent, fill: .clear, border: .clear, cornerRadius: 5, horizontalPadding: 6)
  private let folderRevealBtn = OrbitPillButton(title: "Reveal", fontSize: 11, textColor: LibraryPalette.subtleText, fill: .clear, border: .clear, cornerRadius: 5, horizontalPadding: 6)

  // Empty preview placeholder
  private let previewEmptyView = FlippedLayerView()
  private let previewEmptyMark = OrbitBrandMarkView()
  private let previewEmptyTitle = NSTextField(labelWithString: "Hover any clip to preview")
  private let previewEmptySubtitle = NSTextField(wrappingLabelWithString: "Full text, high-resolution images, and one-click secure exports appear here")

  // Embedded Settings child VC (created lazily on demand, torn down on close)
  private var settingsVC: OrbitSettingsViewController?
  var previewTextScrollView: NSScrollView { previewTextScroll }
  var feedScrollFrame: NSRect { feedScroll.frame }
  var previewCardFrame: NSRect { previewCard.frame }

  private var feedRows: [FeedRow] = []
  private var hoveredRowIndex: Int?
  private var lastPreviewItemID: ItemID?
  private var lastPreviewFromHover = false

  init(model: LibraryViewModel) {
    self.model = model
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { nil }

  override func loadView() {
    let root = LibraryRootKeyView(frame: NSRect(origin: .zero, size: LibraryWindow.defaultWindowSize()))
    root.onCommandFind = { [weak self] in
      guard let self, self.model.activeSection == .library else { return }
      self.view.window?.makeFirstResponder(self.searchField)
    }
    root.onCommandSettings = { [weak self] in
      self?.model.openSettingsSection()
    }
    view = root

    root.addSubview(workspaceBackdrop)
    root.addSubview(sidebarView)
    root.addSubview(sidebarDivider)

    setupSidebar()
    setupLibraryWorkspace()

    model.onChange = { [weak self] kind in
      self?.handleModelChange(kind)
    }

    syncAll()
  }

  private func setupSidebar() {
    sidebarView.addSubview(brandMark)

    brandTitle.attributedStringValue = OrbitMotion.headingAttributed("Orbit", size: 19, weight: .semibold)
    sidebarView.addSubview(brandTitle)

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

    headingLabel.usesSingleLineMode = true
    headingLabel.lineBreakMode = .byTruncatingTail
    headingLabel.attributedStringValue = OrbitMotion.headingAttributed("All Clipboard History", size: 26, weight: .semibold)
    libraryContainer.addSubview(headingLabel)

    statsLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    statsLabel.textColor = LibraryPalette.subtleText
    statsLabel.usesSingleLineMode = true
    libraryContainer.addSubview(statsLabel)

    exportViewBtn.toolTip = "Export all loaded text clips in this view into a 0600 secure .txt file"
    exportViewBtn.onPress = { [weak self] in
      guard let self else { return }
      Task {
        if await self.model.exportCurrentViewToSecureText() != nil {
          self.exportViewBtn.flashSuccess(title: "Exported")
        }
      }
    }
    libraryContainer.addSubview(exportViewBtn)

    // Search bar with focus ring + ⌘F shortcut badge + animated clear button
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
    searchHintLabel.font = .monospacedSystemFont(ofSize: 10, weight: .medium)
    searchHintLabel.textColor = LibraryPalette.mutedText
    searchHintLabel.alignment = .center
    searchHintPill.addSubview(searchHintLabel)
    searchClearBtn.isHidden = true
    searchClearBtn.onPress = { [weak self] in
      guard let self else { return }
      self.searchField.stringValue = ""
      self.updateSearchChrome()
      self.model.updateQuery("")
    }
    searchBox.addSubview(searchIcon)
    searchBox.addSubview(searchField)
    searchBox.addSubview(searchHintPill)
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
    feedTable.onArrowStep = { [weak self] delta in self?.stepSelectionByKeyboard(delta) }

    libraryContainer.addSubview(feedBackdrop)
    feedScroll.drawsBackground = false
    feedScroll.hasVerticalScroller = true
    feedScroll.autohidesScrollers = true
    feedScroll.borderType = .noBorder
    feedScroll.documentView = feedTable
    feedBackdrop.addSubview(feedScroll)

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
    previewTextScroll.wantsLayer = true
    previewTextScroll.drawsBackground = false
    previewTextScroll.hasVerticalScroller = true
    previewTextScroll.hasHorizontalScroller = false
    previewTextScroll.autohidesScrollers = false
    previewTextScroll.borderType = .noBorder
    previewTextView.isEditable = false
    previewTextView.isSelectable = true
    previewTextView.drawsBackground = false
    previewTextView.isRichText = false
    previewTextView.textColor = LibraryPalette.primaryText
    previewTextView.textContainerInset = NSSize(width: 20, height: 18)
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

    previewMetaLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    previewMetaLabel.textColor = LibraryPalette.subtleText
    previewMetaLabel.usesSingleLineMode = true
    previewMetaLabel.lineBreakMode = .byTruncatingTail
    previewFooter.addSubview(previewMetaLabel)

    primarySaveBtn.onPress = { [weak self] in
      guard let self, let item = self.model.selectedItem else { return }
      Task {
        let saved: URL? = item.panel == .images
          ? await self.model.saveImageToFolder(item)
          : await self.model.saveTextToSecureFolder(item)
        if saved != nil {
          self.primarySaveBtn.flashSuccess(title: item.panel == .images ? "Saved Image" : "Saved .txt")
        }
      }
    }
    saveAsBtn.onPress = { [weak self] in
      guard let self, let item = self.model.selectedItem else { return }
      if item.panel == .images { self.model.saveImageAs(item) } else { self.model.saveTextAs(item) }
    }
    copyPreviewBtn.onPress = { [weak self] in
      guard let self, let item = self.model.selectedItem else { return }
      self.copyPreviewBtn.flashSuccess(title: "Copied")
      self.model.copy(item)
    }
    plainTextBtn.onPress = { [weak self] in
      guard let self, let item = self.model.selectedItem else { return }
      self.plainTextBtn.flashSuccess(title: "Copied")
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

    // Floating bottom-right toast overlay (zero layout shift on the 50/50 split)
    bannerView.isHidden = true
    bannerView.layer?.shadowColor = NSColor.black.cgColor
    bannerView.layer?.shadowOpacity = 0.42
    bannerView.layer?.shadowRadius = 14
    bannerView.layer?.shadowOffset = CGSize(width: 0, height: -4)
    bannerView.layer?.masksToBounds = false
    bannerIcon.imageScaling = .scaleProportionallyDown
    bannerText.font = .systemFont(ofSize: 12.5, weight: .medium)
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
  }

  override func viewDidLayout() {
    super.viewDidLayout()
    layoutAll()
  }

  private func handleModelChange(_ kind: LibraryViewModel.ChangeKind) {
    switch kind {
    case .layout:
      syncSectionVisibility()
      rebuildSidebar(animatedPill: true)
      layoutAll()
    case .sidebar:
      rebuildSidebar(animatedPill: true)
      syncHeaderStats()
    case .feed:
      rebuildFeedRows()
      syncHeaderStats()
    case .preview:
      syncPreviewPane()
      refreshFeedSelectionHighlights()
    case .banner:
      syncBanner()
      layoutToastOverlay()
    case .thumbnail(let id):
      updateVisibleThumbnail(for: id)
    }
  }

  private func syncAll() {
    syncSectionVisibility()
    rebuildSidebar(animatedPill: false)
    syncHeaderStats()
    syncBanner()
    rebuildFeedRows()
    syncPreviewPane()
    layoutAll()
  }

  private func syncSectionVisibility() {
    let showingSettings = model.activeSection == .settings
    let wasShowingSettings = libraryContainer.isHidden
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
      if !wasShowingSettings {
        OrbitMotion.animateEntrance(settingsVC?.view.layer, fromOffsetY: 6, fromOpacity: 0, duration: OrbitMotion.durationFast)
      }
    } else {
      settingsVC?.view.isHidden = true
      if wasShowingSettings {
        OrbitMotion.animateEntrance(libraryContainer.layer, fromOffsetY: 6, fromOpacity: 0, duration: OrbitMotion.durationFast)
      }
    }
  }

  private func currentSidebarWidth(for totalWidth: CGFloat) -> CGFloat {
    totalWidth < 1040 ? 216 : 244
  }

  private func rebuildSidebar(animatedPill: Bool) {
    sidebarDoc.subviews.forEach { if $0 !== sidebarActivePill { $0.removeFromSuperview() } }
    if sidebarActivePill.superview !== sidebarDoc {
      sidebarDoc.addSubview(sidebarActivePill)
    }
    sidebarFooter.subviews.forEach { $0.removeFromSuperview() }

    let sidebarW = lastSidebarWidth
    let insetX: CGFloat = 12
    let w: CGFloat = max(160, sidebarW - insetX * 2)
    var y: CGFloat = 2
    var activeRect: NSRect?

    func addNav(_ title: String, symbol: String, count: Int?, target: LibraryScope, tier: SidebarNavButton.Tier) {
      let selected = model.activeSection == .library && model.scope == target
      let rowH: CGFloat = tier == .primary ? 36 : 33
      let row = SidebarNavButton(
        title: title,
        symbol: symbol,
        count: count,
        tier: tier,
        selected: selected,
        usesSharedPill: true
      )
      let frame = NSRect(x: 0, y: y, width: w, height: rowH)
      row.frame = frame
      if selected { activeRect = frame }
      row.onPress = { [weak self] in self?.model.selectScope(target) }
      sidebarDoc.addSubview(row)
      y += rowH + 3
    }

    func addSectionHeading(_ title: String) {
      y += 18
      let lbl = NSTextField(labelWithString: title)
      lbl.attributedStringValue = NSAttributedString(
        string: title,
        attributes: [
          .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
          .foregroundColor: LibraryPalette.mutedText,
          .kern: 1.15,
        ]
      )
      lbl.frame = NSRect(x: 12, y: y, width: w - 24, height: 14)
      sidebarDoc.addSubview(lbl)
      y += 22
    }

    addNav("Home", symbol: "square.grid.2x2", count: model.stats?.totalItems, target: .all, tier: .primary)
    addNav("Texts", symbol: "doc.text", count: model.stats?.textItems, target: .texts, tier: .primary)
    addNav("Images", symbol: "photo", count: model.stats?.imageItems, target: .images, tier: .primary)
    addNav("Pinned", symbol: "pin", count: model.stats?.pinnedItems, target: .pinned, tier: .primary)

    addSectionHeading("CATEGORIES")
    for category in LibraryCategory.allCases where category != .images {
      addNav(category.displayName, symbol: category.symbolName, count: nil, target: .category(category), tier: .secondary)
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
          tier: .secondary,
          selected: selected,
          usesSharedPill: true
        )
        let frame = NSRect(x: 0, y: y, width: w, height: 33)
        row.frame = frame
        if selected { activeRect = frame }
        row.onPress = { [weak self] in self?.model.selectScope(target) }
        sidebarDoc.addSubview(row)
        y += 36
      }
    }

    if let targetFrame = activeRect {
      sidebarActivePill.isHidden = false
      let shouldGlide = animatedPill && !OrbitMotion.reduceMotion && lastSidebarPillFrame != nil && lastSidebarPillFrame != targetFrame
      if shouldGlide, let fromFrame = lastSidebarPillFrame {
        sidebarActivePill.frame = fromFrame
        NSAnimationContext.runAnimationGroup { ctx in
          ctx.duration = OrbitMotion.durationFast
          ctx.timingFunction = OrbitMotion.easeSmoothOut
          sidebarActivePill.animator().frame = targetFrame
        }
      } else {
        sidebarActivePill.frame = targetFrame
      }
      lastSidebarPillFrame = targetFrame
    } else {
      sidebarActivePill.isHidden = true
      lastSidebarPillFrame = nil
    }

    sidebarDoc.frame = NSRect(x: 0, y: 0, width: w, height: max(y + 14, sidebarScroll.bounds.height))

    // Refined footer dock: clear EXPORT FOLDERS micro-label + two compact pills + dedicated Settings row with ⌘, hint.
    let foldersHeader = NSTextField(labelWithString: "EXPORT FOLDERS")
    foldersHeader.attributedStringValue = NSAttributedString(
      string: "EXPORT FOLDERS",
      attributes: [
        .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
        .foregroundColor: LibraryPalette.mutedText.withAlphaComponent(0.36),
        .kern: 1.05,
      ]
    )
    foldersHeader.frame = NSRect(x: insetX + 4, y: 10, width: w - 8, height: 12)
    sidebarFooter.addSubview(foldersHeader)

    let gap: CGFloat = 8
    let halfW = floor((w - gap) / 2)
    let textFolderBtn = OrbitPillButton(
      title: "Texts",
      symbol: "lock.doc",
      fontSize: 11.5,
      weight: .medium,
      textColor: LibraryPalette.sidebarInactiveText,
      fill: LibraryPalette.cardElevated,
      hoverFill: LibraryPalette.cardHover,
      border: LibraryPalette.border,
      cornerRadius: 8,
      iconSize: 12,
      horizontalPadding: 8
    )
    textFolderBtn.toolTip = "Secure Text Folder: \(ClipboardExporter.ownedSecureDirectory(for: model.settings.resolvedSecureTextExportDirectory).path)"
    textFolderBtn.frame = NSRect(x: insetX, y: 28, width: halfW, height: 30)
    textFolderBtn.onPress = { [weak self] in self?.model.chooseFolder(isImages: false) }
    sidebarFooter.addSubview(textFolderBtn)

    let imagesFolderBtn = OrbitPillButton(
      title: "Images",
      symbol: "folder",
      fontSize: 11.5,
      weight: .medium,
      textColor: LibraryPalette.sidebarInactiveText,
      fill: LibraryPalette.cardElevated,
      hoverFill: LibraryPalette.cardHover,
      border: LibraryPalette.border,
      cornerRadius: 8,
      iconSize: 12,
      horizontalPadding: 8
    )
    imagesFolderBtn.toolTip = "Saved Images Folder: \(model.settings.resolvedImageExportDirectory.path)"
    imagesFolderBtn.frame = NSRect(x: insetX + halfW + gap, y: 28, width: w - halfW - gap, height: 30)
    imagesFolderBtn.onPress = { [weak self] in self?.model.chooseFolder(isImages: true) }
    sidebarFooter.addSubview(imagesFolderBtn)

    let settingsRow = SidebarNavButton(
      title: "Settings",
      symbol: "gearshape",
      shortcutHint: "⌘,",
      tier: .primary,
      selected: model.activeSection == .settings,
      usesSharedPill: false
    )
    settingsRow.frame = NSRect(x: insetX, y: 66, width: w, height: 36)
    settingsRow.onPress = { [weak self] in self?.model.openSettingsSection() }
    sidebarFooter.addSubview(settingsRow)
  }

  private func syncHeaderStats() {
    headingLabel.attributedStringValue = OrbitMotion.headingAttributed(model.scopeHeading, size: 26, weight: .semibold)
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
      guard isBannerVisible else {
        bannerView.isHidden = true
        return
      }
      isBannerVisible = false
      if OrbitMotion.reduceMotion {
        bannerView.isHidden = true
      } else {
        NSAnimationContext.runAnimationGroup({ ctx in
          ctx.duration = OrbitMotion.durationQuick
          ctx.timingFunction = OrbitMotion.easeSmoothOut
          bannerView.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
          MainActor.assumeIsolated {
            guard let self, !self.isBannerVisible else { return }
            self.bannerView.isHidden = true
            self.bannerView.alphaValue = 1
          }
        })
      }
      return
    }
    let entering = !isBannerVisible
    isBannerVisible = true
    bannerView.alphaValue = 1
    bannerView.isHidden = false
    bannerIcon.image = NSImage(
      systemSymbolName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
      accessibilityDescription: nil
    )
    bannerIcon.contentTintColor = banner.isError ? LibraryPalette.warning : LibraryPalette.success
    bannerText.stringValue = banner.message
    bannerRevealBtn.isHidden = banner.revealURL == nil
    layoutToastOverlay()
    if entering {
      OrbitMotion.animateEntrance(
        bannerView.layer,
        fromOffsetY: -8,
        fromScale: OrbitMotion.scaleEnter,
        fromOpacity: 0,
        duration: OrbitMotion.durationFast,
        timing: OrbitMotion.easeSmoothOut
      )
    }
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
      lastPreviewItemID = nil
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

    let itemChanged = lastPreviewItemID != nil && lastPreviewItemID != item.id
    let shouldSubtleTransition = itemChanged && lastPreviewFromHover
    lastPreviewItemID = item.id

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
        if shouldSubtleTransition {
          OrbitMotion.animateEntrance(previewImageView.layer, fromOffsetY: 3, fromOpacity: 0.78, duration: 0.12)
        }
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
        : .systemFont(ofSize: 14, weight: .regular)
      let paragraph = NSMutableParagraphStyle()
      paragraph.lineSpacing = category == .code ? 4.5 : 5.5
      previewTextView.textStorage?.setAttributedString(NSAttributedString(
        string: text,
        attributes: [
          .font: font,
          .foregroundColor: LibraryPalette.primaryText,
          .paragraphStyle: paragraph,
        ]
      ))
      previewTextScroll.contentView.scroll(to: .zero)
      if shouldSubtleTransition {
        OrbitMotion.animateEntrance(previewTextScroll.layer, fromOffsetY: 3, fromOpacity: 0.80, duration: 0.12)
      }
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
      isImage ? "Save Image" : "Save Secure .txt",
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

  private func updateSearchChrome() {
    let hasQuery = !searchField.stringValue.isEmpty
    let wasClearHidden = searchClearBtn.isHidden
    searchClearBtn.isHidden = !hasQuery
    searchHintPill.isHidden = hasQuery || isSearchEditing
    if hasQuery && wasClearHidden {
      OrbitMotion.animateEntrance(searchClearBtn.layer, fromScale: 0.88, fromOpacity: 0, duration: 0.14)
    }
    searchBox.borderColor = isSearchEditing ? LibraryPalette.borderFocus : LibraryPalette.border
    searchBox.applyLayerStyle()
    searchIcon.contentTintColor = isSearchEditing ? LibraryPalette.accent : LibraryPalette.subtleText
  }

  private func layoutAll() {
    let bounds = view.bounds
    guard bounds.width > 0, bounds.height > 0 else { return }
    let sidebarW = currentSidebarWidth(for: bounds.width)
    if sidebarW != lastSidebarWidth {
      lastSidebarWidth = sidebarW
      rebuildSidebar(animatedPill: false)
    }
    workspaceBackdrop.frame = bounds
    sidebarView.frame = NSRect(x: 0, y: 0, width: sidebarW, height: bounds.height)
    sidebarDivider.frame = NSRect(x: sidebarW, y: 0, width: 1, height: bounds.height)

    // Sidebar internal layout (leaves comfortable top room for macOS traffic lights)
    brandMark.frame = NSRect(x: 18, y: 40, width: 31, height: 21)
    brandTitle.frame = NSRect(x: 56, y: 37, width: max(60, sidebarW - 72), height: 24)

    let footerH: CGFloat = 114
    sidebarFooter.frame = NSRect(x: 0, y: bounds.height - footerH, width: sidebarW, height: footerH)
    sidebarFooterDivider.frame = NSRect(x: 0, y: bounds.height - footerH - 1, width: sidebarW, height: 1)
    let scrollTop: CGFloat = 78
    let scrollInsetX: CGFloat = 12
    sidebarScroll.frame = NSRect(
      x: scrollInsetX,
      y: scrollTop,
      width: max(120, sidebarW - scrollInsetX * 2),
      height: max(0, bounds.height - scrollTop - footerH - 8)
    )
    let docW = max(120, sidebarW - scrollInsetX * 2)
    if sidebarDoc.frame.width != docW || sidebarDoc.frame.height < sidebarScroll.bounds.height {
      sidebarDoc.frame = NSRect(x: 0, y: 0, width: docW, height: max(sidebarDoc.frame.height, sidebarScroll.bounds.height))
    }

    // Workspace content area sits to the right of the smoked translucent sidebar rail
    let compact = bounds.width < 1040
    let padX: CGFloat = compact ? 18 : 26
    let padTop: CGFloat = compact ? 20 : 26
    let padBottom: CGFloat = compact ? 18 : 22
    let workX = sidebarW + 1
    let workW = max(0, bounds.width - workX)
    if let settingsVC {
      settingsVC.view.frame = NSRect(
        x: workX + padX,
        y: padTop,
        width: max(0, workW - padX * 2),
        height: max(0, bounds.height - padTop - padBottom)
      )
    }

    // Library workspace layout
    libraryContainer.frame = NSRect(
      x: workX + padX,
      y: padTop,
      width: max(0, workW - padX * 2),
      height: max(0, bounds.height - padTop - padBottom)
    )
    let lw = libraryContainer.bounds.width
    let lh = libraryContainer.bounds.height

    let exportW = max(106, ceil(exportViewBtn.fittingWidth))
    exportViewBtn.frame = NSRect(x: max(0, lw - exportW), y: 6, width: exportW, height: 32)
    headingLabel.frame = NSRect(x: 0, y: 0, width: max(120, lw - exportW - 14), height: 32)
    statsLabel.frame = NSRect(x: 0, y: 35, width: max(120, lw - exportW - 14), height: 17)

    // Exact 50/50 split between feed (left) and preview (right) — invariant to toast visibility
    // and cleanly responsive from 860 pt up to ultrawide displays!
    let splitTop: CGFloat = 68
    let gutter: CGFloat = compact ? 14 : 20
    let splitH = max(120, lh - splitTop)
    let leftW = max(240, floor((lw - gutter) / 2))
    let rightX = leftW + gutter
    let rightW = max(240, lw - rightX)

    searchBox.frame = NSRect(x: 0, y: splitTop, width: leftW, height: 38)
    searchIcon.frame = NSRect(x: 13, y: 11, width: 15, height: 15)
    searchHintPill.frame = NSRect(x: leftW - 38, y: 9, width: 26, height: 20)
    searchHintLabel.frame = NSRect(x: 0, y: 3, width: 26, height: 14)
    searchClearBtn.frame = NSRect(x: leftW - 29, y: 9, width: 20, height: 20)
    searchField.frame = NSRect(x: 36, y: 10, width: max(80, leftW - 78), height: 19)

    let feedTop = splitTop + 50
    let feedRect = NSRect(x: 0, y: feedTop, width: leftW, height: max(80, lh - feedTop))
    feedBackdrop.frame = feedRect
    feedScroll.frame = NSRect(x: 4, y: 6, width: max(80, feedRect.width - 8), height: max(60, feedRect.height - 12))
    feedTable.tableColumns.first?.width = max(120, feedScroll.bounds.width - 2)
    feedEmptyView.frame = feedRect
    feedEmptyMark.frame = NSRect(x: floor((feedRect.width - 42) / 2), y: floor(feedRect.height / 2) - 34, width: 42, height: 28)
    feedEmptyLabel.frame = NSRect(x: 16, y: floor(feedRect.height / 2) + 4, width: max(0, feedRect.width - 32), height: 20)

    previewCard.frame = NSRect(x: rightX, y: splitTop, width: rightW, height: splitH)
    layoutPreviewCard()
    layoutToastOverlay()
  }

  private func layoutToastOverlay() {
    guard !bannerView.isHidden else { return }
    let lw = libraryContainer.bounds.width
    let revealW: CGFloat = bannerRevealBtn.isHidden ? 0 : max(58, ceil(bannerRevealBtn.fittingWidth))
    let textW = min(340, ceil(bannerText.fittingSize.width) + 6)
    let toastW = min(lw - 24, 38 + textW + (revealW > 0 ? revealW + 18 : 16))
    let toastH: CGFloat = 34
    let anchorRight = max(toastW, exportViewBtn.frame.minX - 12)
    bannerView.frame = NSRect(x: max(12, anchorRight - toastW), y: 5, width: toastW, height: toastH)
    bannerIcon.frame = NSRect(x: 11, y: 9, width: 16, height: 16)
    if revealW > 0 {
      bannerRevealBtn.frame = NSRect(x: toastW - revealW - 6, y: 5, width: revealW, height: 24)
    }
    bannerText.frame = NSRect(x: 33, y: 8, width: max(60, toastW - 44 - (revealW > 0 ? revealW + 8 : 0)), height: 18)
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
    let twoRowFooter = pw < 430
    let footerH: CGFloat = twoRowFooter ? 152 : 114
    previewHeader.frame = NSRect(x: 0, y: 0, width: pw, height: headerH)
    previewAccentDot.frame = NSRect(x: 18, y: 21, width: 6, height: 6)
    let typeW = ceil(previewTypeLabel.intrinsicContentSize.width) + 2
    previewTypeLabel.frame = NSRect(x: 31, y: 15, width: typeW, height: 18)
    let catW = ceil(previewCatLabel.intrinsicContentSize.width) + 16
    previewCatPill.frame = NSRect(x: 31 + typeW + 10, y: 15, width: catW, height: 18)
    previewCatLabel.frame = NSRect(x: 0, y: 2, width: catW, height: 14)

    let availableAppW = max(0, pw - 18 - (previewCatPill.frame.maxX + 26))
    let appNameW = min(availableAppW, min(160, ceil(previewAppLabel.intrinsicContentSize.width) + 4))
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

    let btnH: CGFloat = 34
    let spacing: CGFloat = 8
    let folderY: CGFloat
    if twoRowFooter {
      let row1Y: CGFloat = 38
      let row2Y: CGFloat = 78
      primarySaveBtn.frame = NSRect(x: 18, y: row1Y, width: max(120, pw - 36), height: btnH)
      let secondary: [OrbitPillButton] = plainTextBtn.isHidden
        ? [saveAsBtn, copyPreviewBtn]
        : [saveAsBtn, copyPreviewBtn, plainTextBtn]
      let totalW = max(120, pw - 36)
      let cellW = floor((totalW - spacing * CGFloat(secondary.count - 1)) / CGFloat(secondary.count))
      for (idx, btn) in secondary.enumerated() {
        let bx = 18 + CGFloat(idx) * (cellW + spacing)
        let bw = idx + 1 == secondary.count ? (18 + totalW - bx) : cellW
        btn.frame = NSRect(x: bx, y: row2Y, width: max(44, bw), height: 32)
      }
      folderY = 122
    } else {
      let btnY: CGFloat = 39
      var rightEdge = pw - 18
      if !plainTextBtn.isHidden {
        let w: CGFloat = 86
        plainTextBtn.frame = NSRect(x: rightEdge - w, y: btnY, width: w, height: btnH)
        rightEdge -= w + spacing
      }
      let copyW: CGFloat = 68
      copyPreviewBtn.frame = NSRect(x: rightEdge - copyW, y: btnY, width: copyW, height: btnH)
      rightEdge -= copyW + spacing
      let saveAsW: CGFloat = 82
      saveAsBtn.frame = NSRect(x: rightEdge - saveAsW, y: btnY, width: saveAsW, height: btnH)
      rightEdge -= saveAsW + spacing
      primarySaveBtn.frame = NSRect(x: 18, y: btnY, width: max(120, rightEdge - 18), height: btnH)
      folderY = 85
    }

    folderIcon.frame = NSRect(x: 18, y: folderY + 2, width: 13, height: 13)
    let revealBtnW = max(50, ceil(folderRevealBtn.fittingWidth))
    let changeBtnW = max(62, ceil(folderChangeBtn.fittingWidth))
    folderRevealBtn.frame = NSRect(x: pw - 18 - revealBtnW, y: folderY - 1, width: revealBtnW, height: 20)
    folderChangeBtn.frame = NSRect(x: folderRevealBtn.frame.minX - changeBtnW - 4, y: folderY - 1, width: changeBtnW, height: 20)
    folderPathLabel.frame = NSRect(x: 36, y: folderY + 1, width: max(60, folderChangeBtn.frame.minX - 42), height: 16)
  }

  // MARK: - Search Field Delegate

  func controlTextDidBeginEditing(_ obj: Notification) {
    isSearchEditing = true
    updateSearchChrome()
  }

  func controlTextDidEndEditing(_ obj: Notification) {
    isSearchEditing = false
    updateSearchChrome()
  }

  func controlTextDidChange(_ obj: Notification) {
    updateSearchChrome()
    model.updateQuery(searchField.stringValue)
  }

  // MARK: - Feed Table DataSource & Delegate

  func numberOfRows(in tableView: NSTableView) -> Int {
    feedRows.count
  }

  func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
    switch feedRows[row] {
    case .header: return 30
    case .item(let item, _): return item.panel == .images ? 74 : 64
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
      lastPreviewFromHover = false
      model.selectItem(item)
    }
  }

  private func stepSelectionByKeyboard(_ delta: Int) {
    let itemIndices = feedRows.indices.filter {
      if case .item = feedRows[$0] { return true }
      return false
    }
    guard !itemIndices.isEmpty else { return }
    let currentPos = itemIndices.firstIndex { idx in
      if case .item(let item, _) = feedRows[idx] { return item.id == model.selectedID }
      return false
    }
    let nextPos: Int
    if let currentPos {
      nextPos = max(0, min(itemIndices.count - 1, currentPos + delta))
    } else {
      nextPos = delta > 0 ? 0 : itemIndices.count - 1
    }
    let rowIdx = itemIndices[nextPos]
    if case .item(let item, _) = feedRows[rowIdx] {
      // Keyboard navigation stays instant with zero animation (emil-design-eng).
      lastPreviewFromHover = false
      model.selectItem(item)
      feedTable.scrollRowToVisible(rowIdx)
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
      lastPreviewFromHover = true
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
    feedTable.onArrowStep = nil
    feedTable.dataSource = nil
    feedTable.delegate = nil
    feedTable.enumerateAvailableRowViews { rowView, _ in
      (rowView.view(atColumn: 0) as? FeedClipCellView)?.clearResources()
    }
    for button in [exportViewBtn, primarySaveBtn, saveAsBtn, copyPreviewBtn, plainTextBtn, bannerRevealBtn, searchClearBtn, folderChangeBtn, folderRevealBtn] {
      button.cancelFeedback()
    }
    feedRows.removeAll()
    workspaceBackdrop.clearBackdrop()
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
