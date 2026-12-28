import AppKit
import ClipCore
import Darwin
import ImageIO
import os
import QuartzCore
import UniformTypeIdentifiers

/// Top-level section displayed in the Orbit Library window.
enum LibrarySection: Equatable {
  case tool(WorkspaceTool)
  case library
  case settings
}

/// Library colors, read from the current design's tokens (`LibraryTheme.current`), so every view
/// built after a design switch picks up the new palette. Names kept from the first Library.
/// What the details section shows about a clip besides its summary row: shape only, never content.
struct ClipFacts: Equatable, Sendable {
  var byteCount: Int
  var formatName: String? = nil
  var colorProfile: String? = nil
}

/// Where a clip came from, for the details' Where / Source URL row (round 4). This is clipboard
/// content: it is shown in the UI only, and never logged, printed or written to a report.
struct ClipLocation: Equatable, Sendable {
  enum Kind: Equatable, Sendable {
    /// A copied file (`public.file-url`): the row is "Where", and Reveal in Finder.
    case file
    /// Text copied from a web page that carried its page URL: the row is "Source URL", and Open.
    case web
  }
  let kind: Kind
  let url: URL
  /// Files: whether the file was still at that path when the row was read. Web: always true.
  let exists: Bool

  /// Pasteboard types that carry a copied text's page URL, in preference order.
  static let sourceURLTypes = ["org.chromium.source-url", "public.url"]

  /// Whether a clip can have a location at all (decided from its summary alone, nothing read).
  static func mayExist(for item: ItemSummary) -> Bool {
    item.representationTypes.contains(PasteboardTypes.fileURL)
      || item.representationTypes.contains(where: sourceURLTypes.contains)
  }

  /// Picks the location from a clip's stored representations. A plain copied link (`public.url`
  /// equal to the clip's own text) is its own content, not a source, so it has no Source URL.
  static func resolve(_ representations: [Representation], title: String, fileExists: (URL) -> Bool) -> ClipLocation? {
    if let rep = representations.first(where: { $0.type == PasteboardTypes.fileURL }),
       let url = URL(dataRepresentation: rep.data, relativeTo: nil), url.isFileURL {
      return ClipLocation(kind: .file, url: url, exists: fileExists(url))
    }
    let ownText = title.trimmingCharacters(in: .whitespacesAndNewlines)
    for type in sourceURLTypes {
      guard let rep = representations.first(where: { $0.type == type }),
            let raw = String(data: rep.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)),
            let url = URL(string: raw), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http"
      else { continue }
      if type == "public.url", raw == ownText { continue }
      return ClipLocation(kind: .web, url: url, exists: true)
    }
    return nil
  }
}

enum LibraryPalette {
  private static var c: LibraryColors { LibraryTheme.current.colors }
  static var canvas: NSColor { c.canvas }
  static var sidebar: NSColor { c.sidebar }
  static var feedGlass: NSColor { c.surface }
  static var card: NSColor { c.surface }
  static var settingsCard: NSColor { c.settingsCard }
  static var previewFooter: NSColor { c.surfaceFooter }
  static var inputFill: NSColor { c.inputFill }
  static var cardElevated: NSColor { c.controlFill }
  static var cardHover: NSColor { c.controlFillHover }
  static var floatingPill: NSColor { c.floating }
  static var border: NSColor { c.border }
  static var borderStrong: NSColor { c.borderStrong }
  static var borderFocus: NSColor { c.borderFocus }
  static var primaryText: NSColor { c.primaryText }
  static var subtleText: NSColor { c.subtleText }
  static var mutedText: NSColor { c.mutedText }
  static var sidebarInactiveText: NSColor { c.sidebarText }
  static var sidebarInactiveIcon: NSColor { c.sidebarIcon }
  static var sidebarHoverText: NSColor { c.primaryText }
  static var sidebarSelectedFill: NSColor { c.sidebarSelectedFill }
  static var selectedFill: NSColor { c.selectedFill }
  static var hoverFill: NSColor { c.hoverFill }
  static var accent: NSColor { c.accent }
  static var accentFill: NSColor { c.accentFill }
  static var accentFillHover: NSColor { c.accentFillHover }
  static var success: NSColor { c.success }
  static var warning: NSColor { c.warning }
}

/// Shorthand for the current design's non-color tokens.
enum LibraryTokens {
  static var radii: LibraryRadii { LibraryTheme.current.radii }
  static var type: LibraryTypeScale { LibraryTheme.current.type }
  static var metrics: LibraryMetrics { LibraryTheme.current.metrics }

  /// Applies the design's thin overlay scroller. Overlay scrollers take no layout width, so the
  /// text width never depends on scroller visibility (issue 220); callers reserve a gutter.
  @MainActor
  static func styleOverlayScroller(_ scroll: NSScrollView) {
    scroll.scrollerStyle = .overlay
    scroll.scrollerKnobStyle = LibraryTheme.current.scrollerKnobStyle
    scroll.verticalScroller?.controlSize = .small
  }
}

/// Where the parts of a page stand, the same in every section: the toolbar, the heading and the line
/// under it, the filters, the right column and the footer.
enum LibraryFrame {
  static let toolbar: CGFloat = 64
  /// The page's heading (22 pt) and the line under it, measured to the middle of their text.
  static let headingX: CGFloat = 18, headingY: CGFloat = 30, noteY: CGFloat = 55, headingSize: CGFloat = 22
  static let filterY: CGFloat = 74, listTop: CGFloat = 117
  /// The side margin of a page without a right column. Its text lines up with the heading.
  static let margin: CGFloat = 20
  /// Settings is a view of its own, this far under the toolbar.
  static let settingsTop: CGFloat = 16

  /// The left edge of the right column in a page this wide.
  static func columnX(in width: CGFloat) -> CGFloat {
    floor(width - (width > 755 ? min(max(width * 0.49, 362), 526) : 343))
  }
  static func footer(in height: CGFloat) -> CGFloat { height < 520 ? 44 : 56 }

  @MainActor
  static func heading(_ field: NSTextField, _ text: String, _ ink: NSColor) {
    Study.set(field, text, headingSize, 660, ink, kern: -0.75)
  }
}

/// Non-blocking handoff for a background first-page fetch launched at the start of `LibraryWindow.show`
/// so warm SQLite reads (~0.5 ms) overlap with `NSWindow` and view-controller construction.
final class InitialPagePrefetch: @unchecked Sendable {
  static let queue = DispatchQueue(label: "com.sunnybagal.orbit.library-prefetch", qos: .userInteractive)
  private let holder = ResultBox()

  init(store: ClipStore, filter: LibraryFilter, limit: Int) {
    let holder = self.holder
    Self.queue.async {
      let page = try? store.libraryPage(filter: filter, after: nil, limit: limit)
      holder.complete(with: page)
    }
  }

  private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var page: LibraryPage?
    private var waiters: [CheckedContinuation<LibraryPage?, Never>] = []

    func complete(with page: LibraryPage?) {
      let toResume: [CheckedContinuation<LibraryPage?, Never>] = lock.withLock {
        self.page = page
        self.completed = true
        let list = waiters
        waiters.removeAll()
        return list
      }
      for continuation in toResume {
        continuation.resume(returning: page)
      }
    }

    func readyPage() -> LibraryPage?? {
      lock.withLock {
        completed ? .some(page) : nil
      }
    }

    func awaitPage() async -> LibraryPage? {
      if let ready = readyPage() { return ready }
      return await withCheckedContinuation { continuation in
        let immediate: LibraryPage?? = lock.withLock {
          if completed { return .some(page) }
          waiters.append(continuation)
          return nil
        }
        if let immediate {
          continuation.resume(returning: immediate)
        }
      }
    }
  }

  /// Returns `.some(page)` if the background query has already finished, or `nil` if still in flight.
  func readyPage() -> LibraryPage?? {
    holder.readyPage()
  }

  func value() async -> LibraryPage? {
    await holder.awaitPage()
  }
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
    // Read the on-screen value first, then drop the in-flight animation so the new one replaces it.
    let current = (layer.presentation()?.transform) ?? layer.transform
    layer.removeAnimation(forKey: "orbit.scale")
    let target = reduceMotion ? CATransform3DIdentity : centeredScaleTransform(for: layer.bounds, scale: scale)
    if reduceMotion {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.transform = CATransform3DIdentity
      CATransaction.commit()
      return
    }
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
    for key in ["orbit.enter.opacity", "orbit.enter.transform"] { layer.removeAnimation(forKey: key) }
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

  /// Feed-row stagger: opacity + a small rise, one row `index` steps after the first.
  /// Interruptible (replaces its own keys) and a no-op under Reduce Motion.
  static let staggerRise: CGFloat = 8
  static let staggerStep: CFTimeInterval = 0.03
  static let staggerDuration: CFTimeInterval = 0.18
  static let staggerMaxBurst = 6

  static func animateStagger(_ layer: CALayer?, index: Int) {
    guard let layer, !reduceMotion else { return }
    for key in ["orbit.enter.opacity", "orbit.enter.transform"] { layer.removeAnimation(forKey: key) }
    let begin = CACurrentMediaTime() + staggerStep * Double(index)
    let opacity = CABasicAnimation(keyPath: "opacity")
    opacity.fromValue = 0
    opacity.toValue = layer.opacity
    let move = CABasicAnimation(keyPath: "transform")
    // The row's layer is flipped (+y is down), so a positive offset starts below and rises.
    move.fromValue = NSValue(caTransform3D: CATransform3DMakeTranslation(0, staggerRise, 0))
    move.toValue = NSValue(caTransform3D: CATransform3DIdentity)
    for (anim, key) in [(opacity, "orbit.enter.opacity"), (move, "orbit.enter.transform")] {
      anim.duration = staggerDuration
      anim.beginTime = begin
      anim.fillMode = .backwards
      anim.timingFunction = easeSmoothOut
      layer.add(anim, forKey: key)
    }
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
  /// Moves an open Settings page to `tab`.
  func selectSettings(_ tab: OrbitSettingsViewController.Tab) { viewController?.selectSettings(tab) }
  /// Shows one shelf's clips, not the Collections grid (a floating shelf's Open).
  func openShelf(_ id: UUID) { viewController?.openShelf(id, focusing: nil) }
  /// Calendar on the day chosen in the notch.
  func openDay(_ day: Date) { viewController?.openDay(day) }
  /// The preview text scroll view (probes verify layout-loop guards).
  var previewTextScrollView: NSScrollView? { viewController?.previewTextScrollView }
  /// Current feed scroll frame (probes verify toast overlays cause zero layout shift).
  var feedScrollFrame: NSRect? { viewController?.feedScrollFrame }
  /// Current preview card frame (probes verify 50/50 split and zero layout shift).
  var previewCardFrame: NSRect? { viewController?.previewCardFrame }
  var headerLayout: OrbitLibraryViewController.HeaderLayout? { viewController?.headerLayout }
  /// The preview's content (image or text sheet) and details frames, in the card's coordinates.
  var previewGeometry: (content: NSRect, details: NSRect, textWidth: CGFloat, textScrollWidth: CGFloat)? {
    viewController?.previewGeometry
  }
  /// The path bar and its parts (icon, path, Reveal, Change) in the preview card's coordinates,
  /// plus the bottom of the details' action row (probes: the path bar replaced the footer line).
  var previewPathBarGeometry: (bar: NSRect, parts: [NSRect], actionsMaxY: CGFloat)? {
    viewController?.previewPathBarGeometry
  }
  /// The icon's glyph box and the path text's cap-height band (round 7), in the card's coordinates.
  var previewPathBarGlyphs: (icon: NSRect, text: NSRect)? { viewController?.previewPathBarGlyphs }
  /// The details title, its app + category badge and Show More (round 6), in the card's coordinates.
  var probePreviewPixels: (shown: CGSize, decoded: CGSize)? { viewController?.probePreviewPixels }
  /// What the inspector shows, by name, in the preview card's coordinates (probes check for overlaps).
  var probeInspectorParts: [(name: String, frame: NSRect)]? { viewController?.probeInspectorParts }
  var previewHeaderGeometry: (title: NSRect, badge: NSRect, more: NSRect)? {
    viewController?.previewHeaderGeometry
  }
  /// What the feed reports when the pointer moves onto a row (nil: off the rows).
  func probeHoverRow(_ row: Int?) { viewController?.probeHoverRow(row) }
  func probePointer(atRow row: Int?, dx: CGFloat = 0) { viewController?.probePointer(atRow: row, dx: dx) }
  func probeMovePointer(dx: CGFloat, dy: CGFloat) { viewController?.probeMovePointer(dx: dx, dy: dy) }
  func probeReloadFeed() { viewController?.probeReloadFeed() }
  /// The window point at the preview card's left edge, vertically centred.
  var probePreviewEdge: CGPoint? { viewController?.probePreviewEdge }
  func probeRowLayout(_ row: Int) -> LibraryRowLayout? { viewController?.probeRowLayout(row) }
  /// The sidebar's rows (Settings included), in window coordinates, and which are drawn as hovered.
  var probeSidebarRows: [(title: String, frame: NSRect, hovered: Bool, selected: Bool)] { viewController?.probeSidebarRows ?? [] }
  var probeSidebarScroll: NSScrollView? { viewController?.probeSidebarScroll }
  func probePointer(atWindowPoint point: NSPoint?) { viewController?.probePointer = point }
  /// The feed row index of an item, for `probeHoverRow`.
  func probeRow(of id: ItemID) -> Int? { viewController?.probeRow(of: id) }
  /// Motion probes: whether the feed row is mid stagger-in, scroll to a row, and toast hit testing.
  var probeController: OrbitLibraryViewController? { viewController }
  func probeRowIsStaggering(_ row: Int) -> Bool { viewController?.probeRowIsStaggering(row) ?? false }
  func probeScrollFeed(toRow row: Int) { viewController?.probeScrollFeed(toRow: row) }
  /// Undo window for Library deletes before the real SQLite delete commits.
  /// Shared between LibraryWindow and the deletion probes so bounds stay in lockstep.
  static let deleteUndoWindow: TimeInterval = 5.0

  var probeToastBodyTakesClicks: Bool? { viewController?.probeToastBodyTakesClicks }
  var probeToastActionButton: NSView? { viewController?.probeToastActionButton }
  var probeToastText: String? { viewController?.probeToastText }

  func show(
    store: ClipStore,
    settings: AppSettings,
    section: LibrarySection = .library,
    onCopy: @escaping LibraryViewModel.CopyAction,
    onStoreMutated: @escaping () -> Void,
    onOpenSettings: @escaping () -> Void = {},
    onOpenSettingsWindow: @escaping (OrbitSettingsViewController.Tab) -> Void = { _ in },
    userDeletes: PendingUserDeletes? = nil,
    onDeleted: @escaping (ItemID) -> Void = { _ in },
    onCopyText: @escaping () -> Paster.TextWriter = { { _ in .failed } }
  ) {
    idleReleaseCancel?()
    idleReleaseCancel = nil
    // Before any view reads the theme: macOS may have switched light/dark while it was closed.
    LibraryTheme.followSystemAppearance()
    if window == nil {
      // Overlap the warm ~0.5 ms SQLite first-page read with AppKit window & view construction.
      let prefetch = section == .library
        ? InitialPagePrefetch(store: store, filter: LibraryFilter(scope: .all), limit: 50)
        : nil
      let viewModel = LibraryViewModel(
        store: store,
        settings: settings,
        initialSection: section,
        onCopy: onCopy,
        onStoreMutated: onStoreMutated,
        onOpenSettings: onOpenSettings,
        onOpenSettingsWindow: onOpenSettingsWindow,
        userDeletes: userDeletes,
        onDeleted: onDeleted,
        deleteUndoWindow: Self.deleteUndoWindow,
        onCopyText: onCopyText
      )
      let initialSize = Self.defaultWindowSize()
      let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
      let targetFrame: NSRect?
      let contentRect: NSRect
      if let saved = sessionPreferredFrame, let clamped = Self.clampedFrame(saved) {
        targetFrame = clamped
        contentRect = NSWindow.contentRect(forFrameRect: clamped, styleMask: styleMask)
      } else {
        targetFrame = nil
        contentRect = NSRect(origin: .zero, size: initialSize)
      }
      let vc = OrbitLibraryViewController(model: viewModel, initialSize: contentRect.size)
      let window = OrbitCueWindow(
        contentRect: contentRect,
        styleMask: styleMask,
        backing: .buffered,
        defer: false
      )
      window.title = "Soltro"
      window.titleVisibility = .hidden
      window.titlebarAppearsTransparent = true
      LibraryTheme.current.style(window)
      window.contentMinSize = Self.minimumContentSize
      // The views are built in code and rebuilt (sidebar rows, design switches), so let AppKit
      // derive Tab order from geometry. Set after attaching `contentViewController` so initial
      // `loadView()` + `syncAll()` doesn't trigger repeated key-view-loop recalculations.
      window.collectionBehavior.insert(.fullScreenPrimary)
      window.isReleasedWhenClosed = false
      window.delegate = self

      // If the background first-page fetch already completed during window init, seed the model
      // before `loadView()` -> `syncAll()` so the window renders populated rows on the first pass.
      let adoptedPrefetch = prefetch.map { viewModel.adoptReadyInitialPage($0) } ?? false
      window.contentViewController = vc
      window.autorecalculatesKeyViewLoop = true
      if let targetFrame {
        if window.frame != targetFrame {
          window.setFrame(targetFrame, display: false)
        }
      } else {
        window.center()
      }

      self.model = viewModel
      self.viewController = vc
      self.window = window
      observeDesignChanges()
      if section == .settings {
        viewModel.openSettingsSection()
        viewModel.reloadAll()
      } else if adoptedPrefetch {
        viewModel.finishAdoptedInitialPage()
      } else {
        viewModel.reloadAll(joining: prefetch)
      }
    } else {
      if section == .settings {
        model?.openSettingsSection()
      } else {
        model?.selectSection(section)
        model?.loadFirstPage(keepingLoadedCount: true, reloadStatsAfter: true)
      }
    }
    if Self.benchOffscreen, let window {
      // Bench measurement run: the window really lays out and draws, but is fully transparent,
      // takes no clicks, casts no shadow and never activates the app.
      window.alphaValue = 0
      window.ignoresMouseEvents = true
      window.hasShadow = false
      window.orderFront(nil)
      return
    }
    NSApp.activate()
    window?.makeKeyAndOrderFront(nil)
  }

  /// Set only by the app delegate under `-OrbitBenchHooks YES -OrbitBenchOffscreen YES`.
  nonisolated(unsafe) static var benchOffscreen = false
  /// Probes only: when set, a feed row's More action reports its clip here instead of showing a menu.
  static var probeMoreMenu: ((ItemID) -> Void)?

  func refreshIfOpen() {
    guard window != nil else { return }
    model?.scheduleRefresh()
  }

  func invalidateAfterDestructiveAttemptIfOpen() {
    guard window != nil else { return }
    model?.invalidateAfterDestructiveAttempt()
  }

  func removeDeletedItemIfOpen(_ id: ItemID) {
    let hadItem = model?.containsItem(id) == true || model?.selectedID == id
    model?.removeDeletedItem(id)
    if hadItem { refreshIfOpen() }
  }

  private var designObserver: NSObjectProtocol?
  private var idleReleaseCancel: (() -> Void)?

  private func observeDesignChanges() {
    guard designObserver == nil else { return }
    LibraryTheme.followDisplayOptions(true, for: self)
    designObserver = NotificationCenter.default.addObserver(
      forName: LibraryDesign.didChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.applyCurrentDesign() }
    }
  }

  /// Rebuilds the window's views for the current design around the same view model, so scope,
  /// search, selection and the open section survive a live switch from Settings, and so does text
  /// being typed on the Settings page. The new views are there at once: fading them in let the
  /// desktop through the whole window.
  private func applyCurrentDesign() {
    guard let window, let model, let old = viewController else { return }
    let size = window.contentView?.bounds.size ?? window.contentLayoutRect.size
    let entry = old.takeSettingsEntry(), top = old.listTop
    old.teardown()
    let vc = OrbitLibraryViewController(model: model)
    vc.view.frame = NSRect(origin: .zero, size: size)
    LibraryTheme.current.style(window)
    coverGlass(of: window)
    window.contentViewController = vc
    window.setContentSize(size)
    viewController = vc
    vc.listTop = top
    if model.activeSection == .settings { model.openSettingsSection() }
    model.loadFirstPage(keepingLoadedCount: true, reloadStatsAfter: true)
    if let entry {
      window.layoutIfNeeded() // the first layout builds the fields again
      vc.restoreSettingsEntry(entry)
    }
  }

  private var coverTask: Task<Void, Never>?

  /// A new blur has nothing to show until the window server has drawn it. The page's own colour
  /// stands behind it for that moment, then the glass is clear again.
  private func coverGlass(of window: NSWindow) {
    coverTask?.cancel()
    guard LibraryTheme.current.isGlass else { return }
    window.backgroundColor = StudyPalette.current().page.withAlphaComponent(1)
    coverTask = Task { [weak self, weak window] in
      try? await Task.sleep(for: .milliseconds(200))
      guard !Task.isCancelled, let self, let window, window === self.window else { return }
      window.backgroundColor = LibraryTheme.current.windowFill
    }
  }

  /// Bench-only (`-OrbitBenchHooks YES`, synthetic store): drives the window for screenshots.
  /// Commands: `library`, `settings`, `design:A|B|C|D|E`, `select:text|image`, `zoom:<factor>`, `feed:end`.
  func benchDrive(_ command: String) {
    let parts = command.split(separator: ":", maxSplits: 1).map(String.init)
    switch (parts.first ?? "", parts.count > 1 ? parts[1] : "") {
    case ("design", let raw):
      // In memory only: a bench instance shares the bundle's defaults with the real app.
      if let design = LibraryDesign(rawValue: raw.uppercased()) { LibraryTheme.select(design, persist: false) }
    case ("settings", let tab):
      if tab == "appearance" { OrbitSettingsViewController.lastSelectedTab = .appearance }
      model?.openSettingsSection()
    case ("library", _):
      model?.selectScope(.all)
    case ("select", let kind):
      viewController?.benchSelectFirst(images: kind == "image")
    case ("close", _):
      close()
    case ("backdrop", let state):
      viewController?.benchForceBackdrop(state == "on" ? true : state == "off" ? false : nil)
    case ("zoom", let factor):
      viewController?.benchZoom(CGFloat(Double(factor) ?? 1))
    case ("item", let index):
      viewController?.benchSelect(index: Int(index) ?? 0)
    case ("details", let state):
      viewController?.benchExpandDetails(state == "more")
    case ("feed", "end"):
      viewController?.benchScrollFeedToEnd()
    case ("size", let raw):
      let parts = raw.split(separator: "x").compactMap { Double($0) }
      if parts.count == 2 { window?.setContentSize(NSSize(width: parts[0], height: parts[1])) }
    case ("render", let path):
      benchRender(to: URL(fileURLWithPath: path))
    default:
      break
    }
  }

  func close() {
    window?.close()
  }

  /// Bench-only: draws the Library's layer tree into a PNG, so design review needs nothing on
  /// screen (an offscreen window is transparent, and a window capture of it is blank).
  private func benchRender(to url: URL) {
    guard let window, let view = window.contentView, let layer = view.layer,
          url.pathExtension.lowercased() == "png" else { return }
    view.layoutSubtreeIfNeeded()
    view.displayIfNeeded()
    let scale = window.backingScaleFactor
    let width = Int(view.bounds.width * scale)
    let height = Int(view.bounds.height * scale)
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return }
    context.scaleBy(x: scale, y: scale)
    if view.isFlipped {
      context.translateBy(x: 0, y: view.bounds.height)
      context.scaleBy(x: 1, y: -1)
    }
    layer.render(in: context)
    guard let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { return }
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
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
    if let designObserver { NotificationCenter.default.removeObserver(designObserver) }
    designObserver = nil
    LibraryTheme.followDisplayOptions(false, for: self)
    let storeForIdleRelease = model?.storeForIdleRelease
    viewController?.teardown()
    model?.teardown()
    window?.contentViewController = nil
    window?.contentView = nil
    viewController = nil
    model = nil
    window = nil
    CATransaction.flush()
    malloc_zone_pressure_relief(nil, 0)
    DispatchQueue.main.async {
      CATransaction.flush()
      malloc_zone_pressure_relief(nil, 0)
    }
    idleReleaseCancel?()
    idleReleaseCancel = nil
    if let storeForIdleRelease {
      let token = UUID()
      idleReleaseToken = token
      idleReleaseCancel = Self.scheduleIdleRelease(store: storeForIdleRelease) { [weak self] in
        if self?.idleReleaseToken == token {
          self?.idleReleaseCancel = nil
        }
      }
    }
  }

  private var idleReleaseToken: UUID?

  private nonisolated static func scheduleIdleRelease(
    store: ClipStore,
    onCompleted: @escaping @MainActor @Sendable () -> Void
  ) -> () -> Void {
    let cancelled = OSAllocatedUnfairLock(initialState: false)
    let work = DispatchWorkItem {
      guard !cancelled.withLock({ $0 }) else { return }
      store.releaseIdleMemory()
      guard !cancelled.withLock({ $0 }) else { return }
      DispatchQueue.main.async {
        CATransaction.flush()
        malloc_zone_pressure_relief(nil, 0)
        onCompleted()
      }
    }
    InitialPagePrefetch.queue.asyncAfter(deadline: .now() + .milliseconds(250), execute: work)
    return {
      cancelled.withLock { $0 = true }
      work.cancel()
    }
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

  enum BannerAction: Equatable {
    case reveal(URL)
    case undoDelete
  }

  struct StatusBanner: Equatable {
    let message: String
    let action: BannerAction?
    let isError: Bool
    let announcement: String?

    init(message: String, revealURL: URL?, isError: Bool, announcement: String? = nil) {
      self.message = message
      self.action = revealURL.map(BannerAction.reveal)
      self.isError = isError
      self.announcement = announcement
    }

    init(message: String, action: BannerAction?, isError: Bool, announcement: String? = nil) {
      self.message = message
      self.action = action
      self.isError = isError
      self.announcement = announcement
    }

    var revealURL: URL? {
      if case .reveal(let url) = action { return url }
      return nil
    }

    var isUndoDelete: Bool { action == .undoDelete }
  }

  @MainActor
  private final class PendingLibraryDelete {
    let ids: [ItemID]
    let storeToken: Int
    let userDeleteToken: Int?
    let previousSelectedID: ItemID?
    var timerTask: Task<Void, Never>?
    var finalized = false
    /// The person asked for these clips back and the store refused.
    var undoFailed = false

    init(ids: [ItemID], storeToken: Int, userDeleteToken: Int?, previousSelectedID: ItemID?) {
      self.ids = ids
      self.storeToken = storeToken
      self.userDeleteToken = userDeleteToken
      self.previousSelectedID = previousSelectedID
    }
  }

  enum ChangeKind {
    case marks
    case layout
    case feed
    /// The list was exchanged for another section's; it is drawn once it is on screen.
    case listSwapped
    case feedAppMetadata
    case feedLoadingStarted
    case feedAppended(addedCount: Int)
    case loadMoreState
    case preview
    /// The header's numbers, known before the sidebar's.
    case totals
    case sidebar
    case sidebarSelection
    case banner
    case thumbnail(ItemID)
  }

  fileprivate let store: ClipStore
  var storeForIdleRelease: ClipStore { store }
  let settings: AppSettings
  /// Copies a clip (as plain text or not) and reports what reached the clipboard.
  typealias CopyAction = (ItemID, Bool, @escaping @MainActor (Paster.Outcome) -> Void) -> Void
  private let onCopy: CopyAction
  private let onStoreMutated: () -> Void
  private let onDeleted: (ItemID) -> Void
  let onOpenSettings: () -> Void
  /// "Open in Window" on the embedded Settings page: the stand-alone Settings window, at a section.
  let onOpenSettingsWindow: (OrbitSettingsViewController.Tab) -> Void
  /// The app's record of deletes not yet ended, so a quit waits for this window's too.
  private let userDeletes: PendingUserDeletes?
  /// Undo hold before a Library delete commits (`0` for direct component callers without a window).
  private let deleteUndoWindow: TimeInterval
  private var pendingDelete: PendingLibraryDelete?
  /// Deletes whose Undo failed, which a later delete or the closing window left behind. They wait here for
  /// another try, also from a Library opened later.
  private static var failedUndos: [(store: ClipStore, pending: PendingLibraryDelete)] = []
  /// The Library that is open now, which may not be the one where Undo failed.
  private static weak var open: LibraryViewModel?
  private var completedObserver: (any NSObjectProtocol)?
  private var failedUndo: PendingLibraryDelete? { Self.failedUndos.last { $0.store === store }?.pending }
  var canUndoDelete: Bool { pendingDelete.map { !$0.finalized } ?? (failedUndo != nil) }
  var onUndoAnnouncement: ((String) -> Void)?

  var onChange: ((ChangeKind) -> Void)?
  /// These clips were deleted, or wait for Undo.
  var onRemoved: ((Set<ItemID>) -> Void)?
  /// A limit or a clear may have removed any clip.
  var onMayHaveLost: (() -> Void)?

  var activeSection: LibrarySection {
    didSet { if activeSection != oldValue { onChange?(.layout) } }
  }
  var tool: WorkspaceTool? {
    if case .tool(let page) = activeSection { return page }
    return nil
  }
  var workspaceIDs: [String]? {
    switch tool {
    case .shelves: OrbitWorkspace.shared.data.current?.ids ?? []
    case .queue: OrbitWorkspace.shared.data.queue
    default: nil
    }
  }
  private(set) var workspaceOffset: Int?
  private(set) var queueHead: ItemSummary?
  /// The first of the queue when `queueHead` was read, also if it couldn't be read.
  private(set) var queueFirst: String?
  var scope: LibraryScope = .all
  var query = ""

  /// Checked clips. Every change of what the list shows clears them, so an action never reaches a
  /// clip the person can no longer see.
  var marks = ClipMarks() { didSet { if marks != oldValue { onChange?(.marks) } } }
  /// What to say before the next action, when checked clips went away without the person unchecking them.
  var selectionNotice: String?
  private(set) var viewToken = 0
  var markAllTask: Task<Void, Never>?
  let onCopyText: () -> Paster.TextWriter
  /// Asks for a Save As destination. Replaced by checks that must not open a panel.
  var askDestination: @MainActor (_ name: String, _ folder: URL) -> URL? = { name, folder in
    let panel = NSSavePanel()
    panel.directoryURL = folder
    panel.nameFieldStringValue = name
    panel.canCreateDirectories = true
    return panel.runModal() == .OK ? panel.url : nil
  }
  var clipOrder = ClipOrder.recent {
    didSet { if clipOrder != oldValue { loadFirstPage() } }
  }
  /// The shelf detail's All / Images / Text / Files.
  /// The collection the shelf grid shows, or every one.
  var shelfGroup: String?
  /// A clip another page asked to see in this list.
  var focusWanted: ItemID?
  /// The checked clips are being read for a delete.
  var readsForDelete = false
  func openShelf(_ id: UUID) {
    OrbitWorkspace.shared.update { $0.selected = id }
    query = ""
    shelfForm = nil
    resetMarks()
    selectedID = nil
    loadFirstPage()
  }
  func showInClipboard() {
    if refusesChangedSelection() { return }
    let wanted = picked.first?.id
    query = ""
    selectScope(.all)
    focusWanted = wanted
  }
  var shelfForm: ClipForm? {
    didSet { if shelfForm != oldValue { resetMarks(); loadFirstPage() } }
  }
  private(set) var categoryCounts: [LibraryCategory: Int] = [:]
  /// The whole history in an order the store does not page by, as identifiers only.
  private var orderedIDs: [String]?
  private var shownShelf: UUID?
  var hasMorePages: Bool { nextCursor != nil || workspaceOffset != nil }

  /// What a page was asked for. Rows of an earlier view stay on screen while the next one loads.
  struct ViewKey: Equatable {
    let scope: LibraryScope, query: String, order: ClipOrder, tool: WorkspaceTool?, shelf: UUID?, form: ClipForm?
  }
  private var viewKey: ViewKey {
    ViewKey(scope: scope, query: query, order: clipOrder, tool: Self.bringsClips(tool) ? tool : nil,
            shelf: tool == .shelves ? OrbitWorkspace.shared.data.current?.id : nil, form: tool == .shelves ? shelfForm : nil)
  }
  private var loadedKey: ViewKey?

  /// Collections and the queue fill the list with clips of their own. In every other section
  /// Clipboard's rows, choice and place just stay where they are.
  private static func bringsClips(_ tool: WorkspaceTool?) -> Bool { tool == .shelves || tool == .queue }
  /// Clipboard's rows and choice while another section fills the list.
  private struct KeptList {
    var items: [ItemSummary]
    let cursor: PageCursor?, offset: Int?, key: ViewKey?, chosen: ItemID?
    var takenOut: Int
  }
  private var kept: KeptList?
  fileprivate var keepsClipboard: Bool { kept != nil }
  /// Counts deletes, clears, changed pins and changes from outside, so a page that was built before one
  /// doesn't show what is gone.
  private(set) var removals = 0
  private var goneTask: Task<Void, Never>?
  private var mayHoldGone = false
  /// Clips can be checked only while the rows on screen are the ones the view asks for. Otherwise a
  /// check could land on a clip the search is about to hide, and Delete would still reach it.
  var showsCurrentView: Bool { loadedKey == viewKey }
  fileprivate var currentViewKey: ViewKey? { showsCurrentView ? loadedKey : nil }

  func resetMarks() {
    viewToken &+= 1
    markAllTask?.cancel()
    markAllTask = nil
    selectionNotice = nil
    marks.clear()
  }

  var items: [ItemSummary] = [] {
    didSet { rebuildItemIndex() }
  }
  private var itemIndexByID: [ItemID: Int] = [:]
  var itemIDs: Set<ItemID> { Set(itemIndexByID.keys) }
  func containsItem(_ id: ItemID) -> Bool { itemIndexByID[id] != nil }
  private func rebuildItemIndex() {
    itemIndexByID.removeAll(keepingCapacity: true)
    itemIndexByID.reserveCapacity(items.count)
    for (index, item) in items.enumerated() {
      itemIndexByID[item.id] = index
    }
  }
  var nextCursor: PageCursor?
  /// The rows just loaded refresh the same view; the feed keeps its place once, then clears this.
  var keepsPlace = false
  /// The clip that took the row of the chosen one when that was deleted. The next refresh chooses it: the
  /// newest clip may be far out of sight, and ⌘⌫ or Return would act on it.
  private(set) var nextInPlace: ItemID?
  /// That clip is the one above the gap: there was none below.
  private(set) var nextIsAbove = false
  /// Rows that deletes took out and no refresh has made up for since: the history may have had too few left.
  /// The next refresh asks for as many more, so that Undo finds its clip. They belong to this list: `kept` has its own.
  private var rowsTakenOut = 0
  /// Rows the last `loadMore` added; the feed staggers them in once, then clears this.
  var appendedByLoadMore: Set<ItemID> = []
  /// The header's numbers. `stats` has them too, but later: it counts the whole history first.
  private(set) var totals: LibraryTotals?
  var stats: LibraryStats?
  /// The full count is under way. Once it has ended, also with an error, the rows say what it didn't.
  private(set) var isCounting = false
  /// The last full count failed. `stats` still says which apps there are, but its numbers may be wrong by now.
  private(set) var countFailed = false
  func appCount(_ id: String) -> Int? { countFailed ? nil : stats?.topApps.first { $0.bundleID == id }?.count }
  var selectedID: ItemID?
  /// The clip that Undo brings back. It is selected once its row is here, so its name, preview and Copy change together.
  private var returning: ItemID?
  var selectedTextPreview: String?
  var selectedImagePreview: CGImage?
  /// The selected image's original, oriented size (from ImageIO properties; never a full decode).
  var selectedImagePixelSize: CGSize = .zero
  /// Shape-only facts about the selected clip for the details section (sizes, format, profile).
  var selectedFacts: ClipFacts? { selectedID.flatMap { factsCache[$0] } }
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
  /// The clips that may have a preview in one of the two caches, which can't list theirs.
  private var previewed: Set<String> = []
  /// Original sizes of recently previewed images, so a cached preview still zooms to true pixels.
  private var imagePixelSizes: [ItemID: CGSize] = [:]
  /// Filled by the preview loads (which already read the stored payload); a few bytes per clip.
  private var factsCache: [ItemID: ClipFacts] = [:]
  /// Invalidates facts reads that are not owned by a cancellable task slot.
  private var destructiveGeneration: UInt64 = 0
  /// Where / Source URL per clip (`.some(nil)`: read, and the clip has none). In memory only.
  private var locationCache: [ItemID: ClipLocation?] = [:]
  private var locationTasks: [ItemID: Task<Void, Never>] = [:]
  /// One slot: the zoom-sized decode for the selected image. Never cached; replaced or dropped
  /// on the next request, selection change or close.
  private var resolutionTask: Task<Void, Never>?
  /// Largest decode the zoom view may ask for. Past this, 100% shows a slightly soft copy rather
  /// than holding a full-size original (a 6000 x 4000 photo would be ~96 MB resident).
  static let maxZoomDecodePixels = 2_880

  private let imagePreviewCache: NSCache<NSString, CGImage> = {
    let cache = NSCache<NSString, CGImage>()
    cache.countLimit = 6
    cache.totalCostLimit = 6 * 1_024 * 1_024
    return cache
  }()
  private var thumbnailTasks: [ItemID: Task<Void, Never>] = [:]

  private var pageTask: Task<Void, Never>?
  private var statsTask: Task<Void, Never>?
  /// A reload asked for fresh counts and they haven't started loading. Outlives a cancelled page
  /// load, so whichever load replaces it still refreshes the sidebar.
  private var statsReloadOwed = false
  private var refreshTask: Task<Void, Never>?
  private var detailTask: Task<Void, Never>?
  /// The clip that `detailTask` reads.
  private var detailID: ItemID?
  private var hoverDebounceTask: Task<Void, Never>?
  /// A hover preview is loading (the shown clip swaps only when it arrives).
  private var hoverLoadPending = false
  private var searchDebounceTask: Task<Void, Never>?
  #if DEBUG
  /// The timing probe sees when a search starts, never what it looks for.
  var onSearchDispatchForProbe: (() -> Void)?
  #endif
  private var appLookupTask: Task<Void, Never>?
  private var bannerTask: Task<Void, Never>?
  /// Counts the texts past an export's first 5,000.
  private var exportCount: Task<Int, any Error>?

  init(
    store: ClipStore,
    settings: AppSettings,
    initialSection: LibrarySection = .library,
    onCopy: @escaping LibraryViewModel.CopyAction,
    onStoreMutated: @escaping () -> Void,
    onOpenSettings: @escaping () -> Void,
    onOpenSettingsWindow: @escaping (OrbitSettingsViewController.Tab) -> Void = { _ in },
    userDeletes: PendingUserDeletes? = nil,
    onDeleted: @escaping (ItemID) -> Void = { _ in },
    deleteUndoWindow: TimeInterval = 0,
    onCopyText: @escaping () -> Paster.TextWriter = { { _ in .failed } }
  ) {
    self.onCopyText = onCopyText
    self.store = store
    self.settings = settings
    self.activeSection = initialSection
    self.onCopy = onCopy
    self.onStoreMutated = onStoreMutated
    self.onOpenSettings = onOpenSettings
    self.onOpenSettingsWindow = onOpenSettingsWindow
    self.userDeletes = userDeletes
    self.onDeleted = onDeleted
    self.deleteUndoWindow = deleteUndoWindow
    if failedUndo != nil { statusBanner = Self.undoFailedBanner }
    Self.open = self
    completedObserver = NotificationCenter.default.addObserver(forName: OrbitWorkspace.clipsCompleted, object: nil, queue: nil) { [weak self] note in
      guard let clips = note.userInfo?["clips"] as? Set<String> else { return }
      MainActor.assumeIsolated { self?.clipsCompleted(Set(clips.map { ItemID($0) })) }
    }
  }

  var selectedItem: ItemSummary? {
    guard let selectedID, let index = itemIndexByID[selectedID], index < items.count else { return nil }
    return items[index]
  }

  private struct TimeColumnFormatterKey: Hashable {
    let calendarIdentifier: Calendar.Identifier
    let timeZoneIdentifier: String
    let timeZoneSecondsFromGMT: Int
    let firstWeekday: Int
    let localeIdentifier: String
  }

  private struct TimeColumnFormatters {
    let shortTime: DateFormatter
    let weekday: DateFormatter
    let sameYear: DateFormatter
    let otherYear: DateFormatter
    let yesterdayLabel: String

    init(calendar: Calendar, locale: Locale) {
      func makeFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.calendar = calendar
        f.locale = locale
        f.timeZone = calendar.timeZone
        return f
      }
      let short = makeFormatter()
      short.dateStyle = .none
      short.timeStyle = .short
      self.shortTime = short

      let weekday = makeFormatter()
      weekday.setLocalizedDateFormatFromTemplate("EEEE")
      self.weekday = weekday

      let sameYear = makeFormatter()
      sameYear.setLocalizedDateFormatFromTemplate("dMMM")
      self.sameYear = sameYear

      let otherYear = makeFormatter()
      otherYear.setLocalizedDateFormatFromTemplate("dMMMy")
      self.otherYear = otherYear

      // DateFormatter's relative mode compares to the wall clock, ignoring the feed's reference day.
      let relative = RelativeDateTimeFormatter()
      relative.locale = locale
      relative.calendar = calendar
      relative.dateTimeStyle = .named
      let label = relative.localizedString(from: DateComponents(day: -1))
      self.yesterdayLabel = label.prefix(1).uppercased(with: locale) + label.dropFirst()
    }
  }

  private static var timeColumnFormatterCache: [TimeColumnFormatterKey: TimeColumnFormatters] = [:]
  private static var timeColumnObserversInstalled = false

  private static func ensureTimeColumnLocaleObservers() {
    guard !timeColumnObserversInstalled else { return }
    timeColumnObserversInstalled = true
    let center = NotificationCenter.default
    let clear: @Sendable (Notification) -> Void = { _ in
      Task { @MainActor in LibraryViewModel.timeColumnFormatterCache.removeAll() }
    }
    center.addObserver(forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: .main, using: clear)
    center.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main, using: clear)
  }

  private static func cachedTimeColumnFormatters(calendar: Calendar, locale: Locale) -> TimeColumnFormatters {
    ensureTimeColumnLocaleObservers()
    let key = TimeColumnFormatterKey(
      calendarIdentifier: calendar.identifier,
      timeZoneIdentifier: calendar.timeZone.identifier,
      timeZoneSecondsFromGMT: calendar.timeZone.secondsFromGMT(),
      firstWeekday: calendar.firstWeekday,
      localeIdentifier: locale.identifier
    )
    if let cached = timeColumnFormatterCache[key] { return cached }
    if timeColumnFormatterCache.count >= 8 { timeColumnFormatterCache.removeAll() }
    let created = TimeColumnFormatters(calendar: calendar, locale: locale)
    timeColumnFormatterCache[key] = created
    return created
  }

  /// The feed's time column, unambiguous without day headings (owner, round 4): the time for
  /// today, "Yesterday", the weekday for the rest of the last week, then a short date ("2 Dec"),
  /// with the year when it isn't this year. Uses the locale's order for times and dates.
  static func timeColumnText(for date: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
    let today = calendar.startOfDay(for: now)
    let daysAgo = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: today).day ?? 0
    let formatters = cachedTimeColumnFormatters(calendar: calendar, locale: locale)
    switch daysAgo {
    case ...0:
      return formatters.shortTime.string(from: date)
    case 1:
      return formatters.yesterdayLabel
    case 2...6:
      return formatters.weekday.string(from: date)
    default:
      let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
      return (sameYear ? formatters.sameYear : formatters.otherYear).string(from: date)
    }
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

  func reloadAll(joining prefetch: InitialPagePrefetch? = nil) {
    // Load the first visible page before stats so open-to-first-rows never queues behind a cold stats scan.
    loadFirstPage(reloadStatsAfter: true, joining: prefetch)
  }

  /// After Undo, Pin and a delete that has become final, which can be far down the list: it stays there.
  private func reloadInPlace() { loadFirstPage(keepingLoadedCount: true, reloadStatsAfter: true) }

  /// Synchronously adopts an already-completed initial page before `loadView()` -> `syncAll()`.
  /// Never blocks: returns `false` if the background fetch is still running.
  func adoptReadyInitialPage(_ prefetch: InitialPagePrefetch) -> Bool {
    guard let completed = prefetch.readyPage() else { return false }
    isLoadingPage = false
    isLoadingMore = false
    guard let loaded = completed else { return true }
    items = loaded.items
    loadedKey = viewKey
    nextCursor = loaded.next
    return true
  }

  /// Schedules post-open work (selected clip preview, stats, any uncached app icons) after an
  /// adopted initial page has already been laid out by `syncAll()`.
  func finishAdoptedInitialPage() {
    resolveApps(for: items.compactMap(\.sourceApp))
    if let first = items.first {
      selectItem(first)
    }
    loadStats()
  }

  /// A successful single delete must not depend on the next page read succeeding.
  /// The Library's own deletes uncheck their clips first, so a check found here was lost to another window.
  func removeDeletedItem(_ id: ItemID) {
    dropMarks([id], from: "in history")
    removeDeletedItems([id])
  }

  func removeDeletedItems(_ ids: [ItemID]) {
    guard !ids.isEmpty else { return }
    let removedSet = Set(ids)
    destructiveGeneration &+= 1
    removals &+= 1
    onRemoved?(removedSet)
    pageTask?.cancel()
    hoverDebounceTask?.cancel()
    let selectedRemoved = selectedID.map { removedSet.contains($0) } ?? false
    if selectedRemoved || hoverLoadPending {
      detailTask?.cancel()
      hoverLoadPending = false
      isLoadingDetail = false
    }
    isLoadingPage = false
    isLoadingMore = false
    // No page load may follow this one, so counts it still owed load now.
    if statsReloadOwed { loadStats() }
    removedSet.forEach(forgetContent)
    var next = nextInPlace
    if let id = selectedID ?? next, removedSet.contains(id) { next = neighbour(of: id) { !removedSet.contains($0) } }
    rowsTakenOut += items.count
    items.removeAll { removedSet.contains($0.id) }
    rowsTakenOut -= items.count
    if var list = kept {
      list.takenOut += list.items.count
      list.items.removeAll { removedSet.contains($0.id) }
      list.takenOut -= list.items.count
      kept = list
    }
    marks.remove(removedSet)
    if selectedRemoved {
      cancelImageResolution()
      selectedImagePixelSize = .zero
      selectItem(nil)
    }
    nextInPlace = next
    onChange?(.feed)
  }

  /// The clip below that stays, or the one above. `nextIsAbove` says which.
  private func neighbour(of id: ItemID, _ stays: (ItemID) -> Bool) -> ItemID? {
    guard let at = itemIndexByID[id] else { return nil }
    let below = items[at...].first { stays($0.id) }
    nextIsAbove = below == nil
    return (below ?? items[..<at].last { stays($0.id) })?.id
  }

  /// A refresh brings `rows`. The chosen clip can have left the list without a word: a limit, a panel, Unpin under Pinned.
  private func noteNextInPlace(in rows: [ItemSummary]) {
    guard let selectedID, containsItem(selectedID) else { return }
    let ids = Set(rows.map(\.id))
    if !ids.contains(selectedID) { nextInPlace = neighbour(of: selectedID, ids.contains) }
  }

  private func chooseNextInPlace() {
    guard selectedID.map(containsItem) != true, let id = nextInPlace, let index = itemIndexByID[id] else { return }
    selectItem(items[index])
  }

  /// Clipboard's rows, on screen or kept, that the store no longer has, or that are secret.
  private nonisolated static func gone(_ rows: Set<String>, from store: ClipStore) -> [ItemID] {
    ((try? store.clipsToForget(rows)) ?? []).map { ItemID($0) }
  }
  private var clipboardRows: Set<String> { Set((kept?.items ?? items).map(\.id.rawValue)) }
  /// The same, now: the main thread waits for it one frame at most. Nil if the store
  /// is busy for longer, or can't be read.
  private func goneNow() -> [ItemID]? {
    let rows = clipboardRows, store = self.store
    let found = OSAllocatedUnfairLock<Set<String>?>(initialState: nil), isDone = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInteractive).async {
      let gone = try? store.clipsToForget(rows)
      found.withLock { $0 = gone }
      isDone.signal()
    }
    return isDone.wait(timeout: .now() + .milliseconds(16)) == .success ? found.withLock { $0 }?.map { ItemID($0) } : nil
  }

  /// The history limit can drop a clip while another section is open. Its row goes now, so it isn't
  /// there for a frame on the way back.
  private func dropGoneRows() {
    mayHoldGone = true
    goneTask?.cancel()
    let rows = clipboardRows, store = self.store
    goneTask = Task { [weak self] in
      let gone = await Task.detached(priority: .userInitiated) { Self.gone(rows, from: store) }.value
      guard !Task.isCancelled, let self else { return }
      mayHoldGone = false
      removeDeletedItems(gone)
    }
  }

  func selectSection(_ section: LibrarySection) { open(section) }

  /// Every change of section. What the new one shows of the list is there before it is drawn; the
  /// store is read after that.
  private func open(_ section: LibrarySection, loading: Bool = true) {
    guard section != activeSection else { return }
    var startsEmpty = false
    if section == .library, mayHoldGone {
      // Back before that check ended, a few milliseconds after a copy: look here.
      goneTask?.cancel()
      mayHoldGone = false
      if let gone = goneNow() {
        removeDeletedItems(gone)
      } else {
        // One of the rows can be a secret that is gone, so none is shown until the store has read them again.
        startsEmpty = true
        kept = nil
        swapList(to: nil)
      }
    }
    let old = tool
    let next: WorkspaceTool? = if case .tool(let page) = section { page } else { nil }
    let from = Self.bringsClips(old), to = Self.bringsClips(next)
    resetMarks()
    hoverDebounceTask?.cancel()
    if next != old {
      // A search belongs to its page. Clear it before the new page draws its toolbar, or the field
      // keeps showing it over results that no longer use it.
      query = ""
      shelfForm = nil
    }
    // The list is exchanged before the section changes, so no page is drawn with another's rows.
    if to {
      // Rows of a search that has just been cleared are not worth keeping.
      if !from { kept = showsCurrentView ? KeptList(items: items, cursor: nextCursor, offset: workspaceOffset, key: loadedKey, chosen: selectedID ?? nextInPlace, takenOut: rowsTakenOut) : nil }
      swapList(to: nil)
    } else if from {
      swapList(to: kept)
      kept = nil
    }
    if startsEmpty { isLoadingPage = true } // so the page isn't drawn as an empty history
    activeSection = section
    guard loading else { return }
    if to {
      loadFirstPage()
    } else if from {
      // Back in Clipboard's list: read again what may have changed meanwhile.
      if let item = selectedItem, selectedTextPreview == nil, selectedImagePreview == nil { selectItem(item) }
      loadFirstPage(keepingLoadedCount: true)
    } else if startsEmpty || !showsCurrentView && (!isLoadingPage || next != old) {
      loadFirstPage()
    }
  }

  private func swapList(to list: KeptList?) {
    pageTask?.cancel()
    detailTask?.cancel()
    hoverLoadPending = false
    isLoadingPage = false
    isLoadingMore = false
    isLoadingDetail = false
    returning = nil
    selectedID = nil
    selectedTextPreview = nil
    selectedImagePreview = nil
    items = list?.items ?? []
    rowsTakenOut = list?.takenOut ?? 0
    nextCursor = list?.cursor
    workspaceOffset = list?.offset
    loadedKey = list?.key
    if let chosen = list?.chosen, let item = items.first(where: { $0.id == chosen }), !applyCachedPreview(for: item) { selectedID = chosen }
    onChange?(.listSwapped)
  }

  /// What was read of a clip: its preview, row picture and facts.
  private func forgetContent(of id: ItemID) {
    thumbnailTasks.removeValue(forKey: id)?.cancel()
    locationTasks.removeValue(forKey: id)?.cancel()
    if detailID == id {
      // What it has read by now would go into the cache after this.
      detailTask?.cancel()
      hoverLoadPending = false
    }
    previewed.remove(id.rawValue)
    let key = id.rawValue as NSString
    textPreviewCache.removeObject(forKey: key)
    imagePreviewCache.removeObject(forKey: key)
    thumbnailCache.removeObject(forKey: key)
    imagePixelSizes.removeValue(forKey: id)
    factsCache.removeValue(forKey: id)
    locationCache.removeValue(forKey: id)
  }

  /// These clips got the rest of their copy and kept their ID: read them again.
  private func clipsCompleted(_ ids: Set<ItemID>) {
    let hovered = hoverLoadPending ? detailID.flatMap { ids.contains($0) ? $0 : nil } : nil
    ids.forEach(forgetContent)
    let store = self.store, generation = destructiveGeneration
    let listed = ids.filter { id in containsItem(id) || kept?.items.contains { $0.id == id } == true }
    guard !listed.isEmpty else { return }
    Task { [weak self] in
      let fresh = await Task.detached(priority: .userInitiated) { listed.compactMap { try? store.summary($0) } }.value
      guard let self, destructiveGeneration == generation else { return }
      for item in fresh {
        if let index = itemIndexByID[item.id], index < items.count { items[index] = item }
        if let index = kept?.items.firstIndex(where: { $0.id == item.id }) { kept?.items[index] = item }
      }
      onChange?(.feed)
      if let hovered, detailID == hovered, !hoverLoadPending, let index = itemIndexByID[hovered], index < items.count {
        hoverItem(items[index]) // the pointer still waits for it
      } else if let item = selectedItem, ids.contains(item.id) { selectItem(item) }
    }
  }

  /// A limit, or a copy marked as secret a moment later, took clips away: keep nothing of their text.
  func dropGonePreviews() {
    var read = previewed.union(locationCache.keys.map(\.rawValue))
    if let quickLooked { read.insert(quickLooked.rawValue) }
    guard !read.isEmpty else { return }
    let store = self.store
    Task { [weak self] in
      let gone = await Task.detached(priority: .userInitiated) { [read] in Self.gone(read, from: store) }.value
      gone.forEach { self?.forgetContent(of: $0) }
      if let shown = self?.quickLooked, gone.contains(shown) { self?.onQuickLookedGone?() }
    }
  }
  /// The clip that Quick Look shows, and what closes it once that clip is gone.
  var quickLooked: ItemID?
  var onQuickLookedGone: (() -> Void)?

  /// A capture, eviction or clear while the window is open. Coalesced, so a burst of copies
  /// reloads once instead of re-running the stats scan and the page query per copy, and the
  /// reload keeps as many rows as were loaded, so the list doesn't snap back to the first page.
  func scheduleRefresh() {
    // A limit may have removed any clip, on a shelf or not, and the panel may have changed a pin.
    removals &+= 1
    onMayHaveLost?()
    if activeSection != .library { dropGoneRows() }
    dropGonePreviews()
    refreshTask?.cancel()
    refreshTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(300))
      guard !Task.isCancelled, let self else { return }
      loadFirstPage(keepingLoadedCount: true, reloadStatsAfter: true)
    }
  }

  /// A confirmed clear can commit before reporting a cleanup error. Drop all old state
  /// synchronously, then read survivors asynchronously through the normal refresh path.
  func invalidateAfterDestructiveAttempt() {
    if let pending = pendingDelete, !pending.finalized {
      commitPendingDeleteNow(pending)
    }
    destructiveGeneration &+= 1
    pageTask?.cancel()
    statsTask?.cancel()
    refreshTask?.cancel()
    detailTask?.cancel()
    hoverDebounceTask?.cancel()
    searchDebounceTask?.cancel()
    appLookupTask?.cancel()
    bannerTask?.cancel()
    cancelImageResolution()
    thumbnailTasks.values.forEach { $0.cancel() }
    thumbnailTasks.removeAll()
    locationTasks.values.forEach { $0.cancel() }
    locationTasks.removeAll()
    thumbnailCache.removeAllObjects()
    textPreviewCache.removeAllObjects()
    imagePreviewCache.removeAllObjects()
    imagePixelSizes.removeAll()
    factsCache.removeAll()
    locationCache.removeAll()
    appInfos.removeAll()
    statusBanner = nil
    let hadMarks = !marks.isEmpty
    resetMarks()
    categoryCounts = [:]
    goneTask?.cancel()
    mayHoldGone = false
    removals &+= 1
    onMayHaveLost?()
    nextInPlace = nil
    rowsTakenOut = 0
    kept = nil
    items.removeAll()
    nextCursor = nil
    totals = nil
    stats = nil
    selectedID = nil
    selectedTextPreview = nil
    selectedImagePreview = nil
    selectedImagePixelSize = .zero
    hoverLoadPending = false
    isLoadingPage = false
    isLoadingMore = false
    isLoadingDetail = false
    onChange?(.feed)
    onChange?(.preview)
    onChange?(.sidebar)
    onChange?(.banner)
    if hadMarks { holdActions("The checked clips were cleared with the history. Check the selection and try again.") }
    scheduleRefresh()
  }

  func openSettingsSection() {
    // Opening the page reads both; here they are only for a page that is already open.
    guard activeSection == .settings else { return open(.settings) }
    settings.refreshRuleStatuses()
    settings.refreshLoginPreference()
  }

  func selectScope(_ newScope: LibraryScope) {
    focusWanted = nil
    let changes = newScope != scope
    if changes {
      scope = newScope
      kept = nil // rows of another filter
    }
    open(.library, loading: !changes)
    guard changes else { return }
    resetMarks()
    hoverDebounceTask?.cancel()
    detailTask?.cancel()
    returning = nil
    selectedID = nil
    selectedTextPreview = nil
    selectedImagePreview = nil
    onChange?(.sidebarSelection)
    onChange?(.preview)
    loadFirstPage()
  }

  func updateQuery(_ newQuery: String) {
    query = newQuery
    focusWanted = nil
    resetMarks()
    searchDebounceTask?.cancel()
    // Keys pressed close together are one search. While the store still reads, give it time first.
    let delay: Duration = isLoadingPage || isLoadingMore ? .milliseconds(120) : .milliseconds(8)
    searchDebounceTask = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      #if DEBUG
      self?.onSearchDispatchForProbe?()
      #endif
      self?.loadFirstPage()
    }
  }

  func loadFirstPage(
    keepingLoadedCount: Bool = false,
    reloadStatsAfter: Bool = false,
    joining prefetch: InitialPagePrefetch? = nil
  ) {
    workspaceOffset = nil
    pageTask?.cancel()
    let key = viewKey
    if reloadStatsAfter { statsReloadOwed = true }
    isLoadingPage = true
    isLoadingMore = false
    // Only schedule the cold-loading notice when the feed is currently empty; avoiding a
    // redundant full `reloadData()` keeps warm open and scope switches single-pass.
    if items.isEmpty {
      onChange?(.feedLoadingStarted)
    }
    let filter = LibraryFilter(scope: scope, query: query)
    let store = self.store
    // A refresh reads back the rows that were loaded, so the selected clip and the scroll position stay.
    let refreshes = keepingLoadedCount && showsCurrentView
    let limit = refreshes ? max(50, items.count + rowsTakenOut) : 50, keep = refreshes ? returning ?? selectedID ?? nextInPlace : nil
    // Start SQLite work immediately off-main without waiting for a MainActor task hop.
    if let ids = workspaceIDs {
      if tool == .shelves, shownShelf != OrbitWorkspace.shared.data.current?.id {
        shownShelf = OrbitWorkspace.shared.data.current?.id
        resetMarks()
        selectedID = nil
      }
      fetchWorkspace(ids, offset: 0, limit: limit, key: viewKey, keeping: keep, refreshes: refreshes)
      return
    }
    if clipOrder != .recent {
      fetchOrdered(filter, limit: limit, key: key, keeping: keep, refreshes: refreshes)
      return
    }
    orderedIDs = nil
    let fetchTask: Task<LibraryPage?, Never>? = prefetch == nil
      ? Task.detached(priority: .userInitiated) {
          try? Self.firstRows(filter, in: store, limit: limit, keeping: keep)
        }
      : nil
    pageTask = Task { [weak self] in
      let loaded: LibraryPage?
      if let prefetch {
        loaded = await prefetch.value()
      } else if let fetchTask {
        loaded = await withTaskCancellationHandler {
          await fetchTask.value
        } onCancel: {
          fetchTask.cancel()
        }
      } else {
        loaded = nil
      }
      guard !Task.isCancelled, let self else { return }
      isLoadingPage = false
      if refreshes, focusWanted == nil, let loaded, loaded.items == items, loaded.next == nextCursor, selectedID != nil, returning == nil {
        // Nothing changed since these rows were drawn. A checked clip can be on a page that isn't loaded.
        dropMissingMarks()
      } else if let loaded {
        if refreshes { noteNextInPlace(in: loaded.items) }
        items = loaded.items
        rowsTakenOut = max(0, limit - items.count)
        loadedKey = key
        keepsPlace = refreshes
        nextCursor = loaded.next
        resolveApps(for: loaded.items.compactMap(\.sourceApp))
        if let selectedID, !containsItem(selectedID) {
          self.selectedID = nil
          selectedTextPreview = nil
          selectedImagePreview = nil
        }
        onChange?(.feed)
        if refreshes, returning == nil { chooseNextInPlace() }
        dropMissingMarks()
        if selectReturning() {
          // Its preview is read like any other clip's.
        } else if selectedID == nil, let first = loaded.items.first {
          selectItem(first)
        } else {
          onChange?(.preview)
        }
      } else {
        onChange?(.feed)
      }
      if statsReloadOwed || stats == nil {
        loadStats()
      }
    }
  }

  /// How far past the rows already loaded a refresh looks for the selected clip, which newer copies push down.
  private nonisolated static let refreshSlack = 200

  /// The first `limit` rows, in store pages. Reads no more of the history than that and the slack.
  private nonisolated static func firstRows(_ filter: LibraryFilter, in store: ClipStore, limit: Int, keeping id: ItemID?) throws -> LibraryPage {
    var page = try store.libraryPage(filter: filter, after: nil, limit: limit)
    var rows = page.items, enough: LibraryPage?
    func missing() -> Bool { id.map { id in !rows.contains { $0.id == id } } == true }
    while let next = page.next, rows.count < limit || (rows.count < limit + refreshSlack && missing()) {
      try Task.checkCancellation()
      if rows.count >= limit, enough == nil { enough = LibraryPage(items: rows, next: next) }
      page = try store.libraryPage(filter: filter, after: next, limit: max(50, limit - rows.count))
      rows += page.items
    }
    // Looked for in vain: the rows of the search would make every later refresh longer.
    if let enough, missing() { return enough }
    return LibraryPage(items: rows, next: page.next)
  }

  /// Sorts the whole filtered history once, off the main thread, then pages through it.
  private func fetchOrdered(_ filter: LibraryFilter, limit: Int, key: ViewKey, keeping keep: ItemID?, refreshes: Bool) {
    let store = self.store, order = clipOrder, names = appInfos.mapValues(\.name)
    let work = Task.detached(priority: .userInitiated) { try? ClipOrder.index(filter, in: store).ordered(by: order, names: names).map(\.id.rawValue) }
    pageTask = Task { [weak self] in
      let ids = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
      guard !Task.isCancelled, let self else { return }
      orderedIDs = ids ?? []
      fetchWorkspace(orderedIDs ?? [], offset: 0, limit: limit, key: key, keeping: keep, refreshes: refreshes)
    }
  }

  private func fetchWorkspace(_ ids: [String], offset: Int, limit: Int, key: ViewKey? = nil, keeping keep: ItemID? = nil, refreshes: Bool = false) {
    // An ordered index is already filtered by the store's own search.
    let search = workspaceIDs == nil ? "" : query.trimmingCharacters(in: .whitespacesAndNewlines)
    let store = self.store, form = tool == .shelves ? shelfForm : nil
    let queued = tool == .queue
    let fetch = Task.detached(priority: .userInitiated) {
      var page: [ItemSummary] = []
      var index = offset, missing = keep != nil, enough: Int?
      while index < ids.count && page.count < limit + (missing ? Self.refreshSlack : 0) && !Task.isCancelled {
        if page.count == limit, enough == nil { enough = index }
        defer { index += 1 }
        guard let item = try? store.summary(ItemID(ids[index])) else { continue }
        if item.id == keep { missing = false }
        guard form == nil || ClipForm(item) == form else { continue }
        if search.isEmpty || item.title.localizedCaseInsensitiveContains(search) { page.append(item) }
      }
      if missing, let enough { page.removeSubrange(limit...); index = enough } // as in `firstRows`
      let head = queued && offset == 0 ? ids.first.flatMap { try? store.summary(ItemID($0)) } : nil
      return (page, index, head)
    }
    pageTask = Task { [weak self] in
      let (page, index, head) = await withTaskCancellationHandler { await fetch.value } onCancel: { fetch.cancel() }
      guard !Task.isCancelled, let self else { return }
      isLoadingPage = false
      isLoadingMore = false
      nextCursor = nil
      if offset == 0 { (queueHead, queueFirst) = (head, queued ? ids.first : nil) }
      workspaceOffset = index < ids.count ? index : nil
      if let key { loadedKey = key; keepsPlace = refreshes }
      if refreshes { noteNextInPlace(in: page) }
      if offset == 0 { items = page; rowsTakenOut = max(0, limit - page.count) } else { items.append(contentsOf: page) }
      resolveApps(for: page.compactMap(\.sourceApp))
      onChange?(.feed)
      if refreshes, returning == nil { chooseNextInPlace() }
      dropMissingMarks()
      if selectReturning() {}
      else if let selectedID, containsItem(selectedID) { onChange?(.preview) }
      else { selectItem(items.first) }
      if statsReloadOwed || stats == nil { loadStats() }
    }
  }

  func loadMore() {
    if let ids = workspaceIDs ?? orderedIDs, let offset = workspaceOffset, !isLoadingPage, !isLoadingMore {
      isLoadingMore = true
      fetchWorkspace(ids, offset: offset, limit: 50)
      return
    }
    guard !isLoadingPage, !isLoadingMore, let cursor = nextCursor else { return }
    isLoadingMore = true
    onChange?(.loadMoreState)
    let filter = LibraryFilter(scope: scope, query: query)
    let store = self.store
    pageTask = Task { [weak self] in
      let loaded: LibraryPage? = await Task.detached(priority: .userInitiated) {
        try? store.libraryPage(filter: filter, after: cursor, limit: 50)
      }.value
      guard !Task.isCancelled, let self else { return }
      isLoadingMore = false
      var addedCount = 0
      if let loaded {
        let appended = loaded.items.filter { !containsItem($0.id) }
        if !appended.isEmpty {
          items.append(contentsOf: appended)
          addedCount = appended.count
        }
        appendedByLoadMore = Set(appended.map(\.id))
        nextCursor = loaded.next
        resolveApps(for: appended.compactMap(\.sourceApp))
      } else if focusWanted != nil {
        focusWanted = nil // or the list would read the same page again, for ever
        showBanner("That clip couldn’t be found. Try again.", revealURL: nil, isError: true)
      }
      onChange?(.feedAppended(addedCount: addedCount))
    }
  }

  #if ORBIT_GUARDED_PROBE
  /// Only probes set it: runs before each full read, the apps' (false) and the categories' (true). To throw is to fail the read.
  nonisolated(unsafe) static var beforeCount: (@Sendable (_ categories: Bool) async throws -> Void)?
  #endif

  /// One full read of the history, off the main thread. Nil when it failed.
  private nonisolated static func count<T: Sendable>(categories: Bool, _ read: @escaping @Sendable () throws -> T) async -> T? {
    #if ORBIT_GUARDED_PROBE
    do { try await beforeCount?(categories) } catch { return nil }
    #endif
    return await Task.detached(priority: .userInitiated) { try? read() }.value
  }

  func loadStats() {
    statsReloadOwed = false
    statsTask?.cancel()
    isCounting = true
    let store = self.store
    // Someone is looking at the header and the sidebar and waits for these. They start here, beside
    // the window's first drawing. The header's numbers go first: the rest may read the whole history.
    let first = Task.detached(priority: .userInitiated) { try? store.libraryTotals() }
    let all = Task.detached(priority: .userInitiated) {
      _ = await first.value
      return await Self.count(categories: false) { try store.libraryStats(withStorage: false) }
    }
    statsTask = Task { [weak self] in
      if let known = await first.value, !Task.isCancelled, let self, known != totals {
        totals = known
        onChange?(.totals)
      }
      let loaded: LibraryStats? = await all.value
      guard !Task.isCancelled, let self else { return }
      let countsCategories = loaded != nil && !settings.librarySectionCollapsed("Categories")
      isCounting = countsCategories
      countFailed = loaded == nil
      guard let loaded else {
        categoryCounts = [:]
        onChange?(.sidebar)
        return
      }
      totals = loaded.totals
      stats = loaded
      // Folded, they are not counted again, so the old ones would soon be wrong.
      if !countsCategories { categoryCounts = [:] }
      resolveApps(for: loaded.topApps.map(\.bundleID))
      onChange?(.sidebar)
      guard countsCategories else { return }
      let counts = await Self.count(categories: true) { try store.libraryCategoryCounts() } ?? [:]
      guard !Task.isCancelled else { return }
      isCounting = false
      guard counts != categoryCounts else { onChange?(.totals); return }
      categoryCounts = counts
      onChange?(.sidebar)
    }
  }

  /// Smooth hover-to-preview: switches instantly on bounded-cache hit (0 ms) and debounces
  /// cache misses by 45 ms. On a cache miss, `selectedID` and the preview body stay on the
  /// previous item until the fetched preview is ready, then swap atomically so header, body,
  /// and export actions never refer to different clips.
  func hoverItem(_ item: ItemSummary) {
    guard containsItem(item.id) else { return }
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

  /// The pointer came back to the shown clip before a hover preview arrived: drop that preview,
  /// or it would replace the clip under a resting pointer and hover would look stuck.
  func cancelPendingHoverPreview() {
    hoverDebounceTask?.cancel()
    guard hoverLoadPending else { return }
    detailTask?.cancel()
    hoverLoadPending = false
  }

  /// False if no clip comes back, or it isn't in this view.
  private func selectReturning() -> Bool {
    defer { returning = nil }
    guard let id = returning, let index = itemIndexByID[id], index < items.count else { return false }
    selectItem(items[index])
    return true
  }

  func selectItem(_ item: ItemSummary?) {
    if let item, !containsItem(item.id) { return }
    returning = nil
    hoverDebounceTask?.cancel()
    detailTask?.cancel()
    hoverLoadPending = false
    nextInPlace = nil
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

  private func rememberFacts(_ facts: ClipFacts, for id: ItemID) {
    if factsCache.count > 256 { factsCache.removeAll() }
    factsCache[id] = facts
  }

  /// A cached preview can outlive its facts (the facts table is cleared when it grows); this
  /// reads them again without decoding anything.
  private func ensureFacts(for item: ItemSummary) {
    guard factsCache[item.id] == nil else { return }
    let store = self.store
    let id = item.id
    let isImage = item.panel == .images
    let generation = destructiveGeneration
    Task { [weak self] in
      let facts = await Task.detached(priority: .utility) { Self.readFacts(store: store, id: id, isImage: isImage) }.value
      guard let self, self.destructiveGeneration == generation, let facts else { return }
      self.rememberFacts(facts, for: id)
      if self.selectedID == id { self.onChange?(.preview) }
    }
  }

  private nonisolated static func readFacts(store: ClipStore, id: ItemID, isImage: Bool) -> ClipFacts? {
    autoreleasepool {
      guard let preview = try? store.previewSource(id) else { return nil }
      guard isImage else { return ClipFacts(byteCount: preview.byteCount) }
      let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
      let source: CGImageSource? = preview.imageURL.map { CGImageSourceCreateWithURL($0 as CFURL, uncached) }
        ?? preview.imageData.flatMap { CGImageSourceCreateWithData($0 as CFData, uncached) }
      guard let source else { return ClipFacts(byteCount: preview.byteCount) }
      return imageFacts(source, byteCount: preview.byteCount)
    }
  }

  private nonisolated static func imageFacts(_ source: CGImageSource, byteCount: Int) -> ClipFacts {
    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    let format = (CGImageSourceGetType(source) as String?).flatMap { UTType($0)?.localizedDescription }
    let profile = props?[kCGImagePropertyProfileName] as? String ?? props?[kCGImagePropertyColorModel] as? String
    return ClipFacts(byteCount: byteCount, formatName: format, colorProfile: profile)
  }

  private func applyCachedPreview(for item: ItemSummary) -> Bool {
    defer { if selectedID == item.id { ensureFacts(for: item) } }
    let key = item.id.rawValue as NSString
    if item.panel == .images {
      if let cached = imagePreviewCache.object(forKey: key) {
        selectedID = item.id
        selectedTextPreview = nil
        selectedImagePreview = cached
        selectedImagePixelSize = imagePixelSizes[item.id] ?? CGSize(width: cached.width, height: cached.height)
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

  /// The preview's space on screen, in pixels. A picture is decoded for that size: a larger copy would
  /// only be shrunk again by Core Animation, which leaves megabytes in the system's image cache.
  /// Zooming in, or a larger window, asks for more.
  var previewBox: CGSize?

  private func loadPreview(for item: ItemSummary, atomicSwapOnLoad: Bool) {
    guard containsItem(item.id) else { return }
    detailTask?.cancel()
    hoverLoadPending = atomicSwapOnLoad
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
    let isImage = item.panel == .images, box = previewBox
    detailID = id
    detailTask = Task { [weak self] in
      if isImage {
        let work = Task.detached(priority: .userInitiated) {
          // Decode from the payload file: the multi-MB original is never loaded into memory.
          await Self.decodeImage(store: store, id: id, maxPixelSize: 1_200, fitting: box)
        }
        let decoded = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        let cgImage = decoded?.0
        guard !Task.isCancelled, let self else { return }
        if !atomicSwapOnLoad, self.selectedID != id { return }
        hoverLoadPending = false
        isLoadingDetail = false
        selectedID = id
        selectedTextPreview = nil
        if let cgImage {
          if let facts = decoded?.2 { rememberFacts(facts, for: id) }
          imagePreviewCache.setObject(cgImage, forKey: key, cost: cgImage.width * cgImage.height * 4)
          notePreviewed(id)
          selectedImagePreview = cgImage
          let size = decoded?.1 ?? CGSize(width: cgImage.width, height: cgImage.height)
          selectedImagePixelSize = size
          if imagePixelSizes.count > 64 { imagePixelSizes.removeAll() }
          imagePixelSizes[id] = size
        } else {
          selectedImagePreview = nil
        }
        onChange?(.preview)
      } else {
        let fallbackTitle = item.title
        let (resolved, byteCount): (String?, Int?) = await Task.detached(priority: .userInitiated) {
          autoreleasepool {
            guard let source = try? store.previewSource(id) else { return (nil, nil) }
            let text = TextExtraction.previewText(
              from: source.textRepresentations, fallbackTitle: fallbackTitle, limit: Self.textPreviewLimit)
            return (text, source.byteCount)
          }
        }.value
        guard !Task.isCancelled, let self else { return }
        if !atomicSwapOnLoad, self.selectedID != id { return }
        guard let resolved else {
          selectItem(nil)
          return
        }
        hoverLoadPending = false
        isLoadingDetail = false
        selectedID = id
        selectedImagePreview = nil
        if let byteCount { rememberFacts(ClipFacts(byteCount: byteCount), for: id) }
        textPreviewCache.setObject(resolved as NSString, forKey: key)
        notePreviewed(id)
        selectedTextPreview = resolved
        onChange?(.preview)
      }
    }
  }

  private func notePreviewed(_ id: ItemID) {
    if previewed.count > 64 {
      previewed = previewed.filter { textPreviewCache.object(forKey: $0 as NSString) != nil || imagePreviewCache.object(forKey: $0 as NSString) != nil }
    }
    previewed.insert(id.rawValue)
  }

  /// The clip's Where / Source URL, or nil. Read once per clip, off the main thread, only for a
  /// clip whose summary says it can have one; the preview refreshes when it arrives.
  func location(for item: ItemSummary) -> ClipLocation? {
    guard containsItem(item.id) else { return nil }
    guard ClipLocation.mayExist(for: item) else { return nil }
    if let cached = locationCache[item.id] { return cached }
    guard locationTasks[item.id] == nil else { return nil }
    let store = self.store
    let id = item.id
    let title = item.title
    locationTasks[id] = Task { [weak self] in
      let location: ClipLocation? = await Task.detached(priority: .userInitiated) {
        autoreleasepool {
          guard let reps = try? store.representations(id) else { return nil }
          return ClipLocation.resolve(reps, title: title) { FileManager.default.fileExists(atPath: $0.path) }
        }
      }.value
      guard !Task.isCancelled, let self else { return }
      locationTasks.removeValue(forKey: id)
      if locationCache.count > 256 { locationCache.removeAll() }
      locationCache[id] = .some(location)
      if selectedID == id { onChange?(.preview) }
    }
    return nil
  }

  /// Reveal a copied file in Finder, or open a source page in the browser.
  func openLocation(_ location: ClipLocation) {
    switch location.kind {
    case .file:
      guard FileManager.default.fileExists(atPath: location.url.path) else { return }
      NSWorkspace.shared.activateFileViewerSelecting([location.url])
    case .web:
      NSWorkspace.shared.open(location.url)
    }
  }

  var loadsThumbnails: Bool { !thumbnailTasks.isEmpty }
  /// A clip whose row has left the list doesn't wait for its small picture any longer.
  func keepThumbnailLoads(for shown: Set<ItemID>) {
    for (id, task) in thumbnailTasks where !shown.contains(id) {
      task.cancel()
      thumbnailTasks.removeValue(forKey: id)
    }
  }

  func thumbnail(for item: ItemSummary) -> CGImage? {
    guard containsItem(item.id) else { return nil }
    let asDocument = item.panel != .images
    guard !asDocument || LibraryTheme.current.showsDocumentIcons else { return nil }
    let key = item.id.rawValue as NSString
    if let cached = thumbnailCache.object(forKey: key) { return cached }
    if thumbnailTasks[item.id] == nil {
      let id = item.id
      let store = self.store
      thumbnailTasks[id] = Task { [weak self] in
        // The small picture of a new copy may still be in the making. The wait holds no thread and ends with this task.
        if !asDocument { _ = try? await store.waitForThumbnail(id) }
        guard !Task.isCancelled else { return }
        let image: CGImage? = await Task.detached(priority: .utility) {
          if asDocument { return DocumentIcon.make(for: item) }
          guard let url = try? store.thumbnailURL(id) else { return nil }
          return await Self.decodeRowThumbnail(at: url, maxPixelSize: 160)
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

  /// `onCopied` runs only if something was copied. When the caller shows its own confirmation
  /// (a check flash) and the write succeeded with no notice, no toast is raised on top of it.
  /// Menu and keyboard copies pass nil and still get the short toast.
  /// `listed`: the caller already knows the clip belongs to this view, on a page not loaded yet.
  func copy(_ item: ItemSummary, plainText: Bool = false, listed: Bool = false, onCopied: (@MainActor () -> Void)? = nil) {
    let shelfMember = tool == .shelves && OrbitWorkspace.shared.data.shelves.contains { $0.ids.contains(item.id.rawValue) }
    guard listed || containsItem(item.id) || shelfMember else { return }
    onCopy(item.id, plainText) { [weak self] outcome in
      if outcome.didWrite { onCopied?() }
      if outcome.didWrite, outcome.notice == nil {
        if onCopied == nil {
          self?.showBanner(plainText ? "Copied as plain text" : "Copied to clipboard", revealURL: nil, isError: false,
                           hold: AccessibilityPasteHint.displayDuration)
        }
        return
      }
      let message = if let notice = outcome.notice {
        "\(notice.title) \(notice.detail)"
      } else {
        "Couldn’t copy this clip"
      }
      self?.showBanner(message, revealURL: nil, isError: true)
    }
  }

  /// A pin changed on another page: refresh what depends on it and say so.
  func pinsChanged(_ message: String, failed: Bool) {
    if !failed { onStoreMutated(); loadStats() }
    showBanner(message, revealURL: nil, isError: failed, hold: failed ? 5 : AccessibilityPasteHint.displayDuration)
  }

  func togglePin(_ item: ItemSummary) {
    guard containsItem(item.id) else { return }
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
        removals &+= 1
        onStoreMutated()
        reloadInPlace()
        showBanner(currentlyPinned ? "Unpinned clip" : "Pinned clip", revealURL: nil, isError: false,
                   hold: AccessibilityPasteHint.displayDuration)
      } else {
        showBanner("Couldn't update the pin. Try again.", revealURL: nil, isError: true)
      }
    }
  }

  func delete(_ item: ItemSummary) {
    delete([item])
  }

  func delete(_ itemsToDelete: [ItemSummary]) {
    var seen = Set<ItemID>()
    let uniqueItems = itemsToDelete.filter { seen.insert($0.id).inserted }
    guard !uniqueItems.isEmpty else { return }

    // Direct component callers without a window commit immediately (preserving DeletedRowAppProbe.component).
    if deleteUndoWindow <= 0 {
      commitImmediateDelete(uniqueItems)
      return
    }

    // A second Library delete during an active undo window commits the first immediately.
    if let existing = pendingDelete, !existing.finalized {
      commitPendingDeleteNow(existing)
    }

    let ids = uniqueItems.map(\.id)
    let previousSelectedID = selectedID
    let store = self.store
    // Persist `pending_delete` and PRAGMA user_version bit 2 BEFORE the delete becomes undoable
    // or shows the toast, so a kill/crash immediately after delete returns always commits on launch.
    let storeToken: Int
    do {
      storeToken = try store.stageDelete(ids, asked: true)
    } catch {
      // Never swallow a persist error: fall back to immediate delete (which either commits or surfaces the error).
      commitImmediateDelete(uniqueItems)
      return
    }
    let deletes = userDeletes
    let userDeleteToken = deletes?.begin()
    let pending = PendingLibraryDelete(
      ids: ids,
      storeToken: storeToken,
      userDeleteToken: userDeleteToken,
      previousSelectedID: previousSelectedID
    )
    pendingDelete = pending
    if let userDeleteToken {
      deletes?.registerFlusher(userDeleteToken) { [weak self, weak pending] in
        guard let self, let pending else { return }
        self.commitPendingDeleteNow(pending)
      }
    }

    // Hide immediately from Library, preview caches, panels, and side preview.
    removeDeletedItems(ids)
    for id in ids {
      onDeleted(id)
    }
    loadStats()

    let message = ids.count == 1 ? "Deleted" : "Deleted \(ids.count) clips"
    let announcement = ids.count == 1
      ? "Deleted. Undo. Press Command-Z or Undo to restore."
      : "Deleted \(ids.count) clips. Undo. Press Command-Z or Undo to restore."
    showBanner(message, action: .undoDelete, isError: false, hold: nil, announcement: announcement)

    let hold = deleteUndoWindow
    pending.timerTask = Task { [weak self, weak pending] in
      try? await Task.sleep(for: .seconds(hold))
      guard !Task.isCancelled, let self, let pending else { return }
      self.commitPendingDeleteNow(pending)
    }
  }

  /// Restores the currently staged Library delete batch if its undo window is still open.
  /// Clears `pending_delete` and bit 2 in SQLite BEFORE ending the quit token so a quit or
  /// kill immediately after Undo returns never re-deletes the restored item on launch.
  @discardableResult
  func undoPendingDelete() -> Bool {
    guard let pending = pendingDelete ?? failedUndo, !pending.finalized else { return false }
    return undo(pending, selects: true)
  }

  private static let undoFailedBanner = StatusBanner(message: "Couldn't undo the delete. Try again.", action: .undoDelete, isError: true)

  /// Forgets the delete only once the store has undone it.
  private static func putBack(_ pending: PendingLibraryDelete, in store: ClipStore, _ deletes: PendingUserDeletes?) throws -> [ItemID] {
    let restored = try store.undoStagedDelete(token: pending.storeToken) { OrbitWorkspace.shared.join($0) }
    forget(pending, deletes)
    return restored
  }

  private static func forget(_ pending: PendingLibraryDelete, _ deletes: PendingUserDeletes?) {
    pending.finalized = true
    failedUndos.removeAll { $0.pending === pending }
    if let token = pending.userDeleteToken { _ = deletes?.end(token, failure: nil) }
  }

  /// Undo failed. Time and other deletes no longer delete the clips. Any other delete tries Undo again
  /// first, and brings them back itself if it works. So does the next copy that is saved. A quit has the
  /// last try: if the store still refuses then, or Orbit crashes before any of these, the next launch finds
  /// the clips staged and deletes them.
  private func keep(_ pending: PendingLibraryDelete) {
    pending.undoFailed = true
    let deletes = userDeletes, refresh = onStoreMutated, store = self.store
    let back: @MainActor () -> Void = {
      refresh()
      if let library = Self.open, library.store === store { library.showBack(pending) }
    }
    store.keepStaged(token: pending.storeToken, triesOnCopy: true) { joined in
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          if !joined.isEmpty { OrbitWorkspace.shared.join(joined) }
          if !pending.finalized { Self.forget(pending, deletes) }
          back()
        }
      }
    }
    if let deletes { Self.tryAgainBeforeOthers(pending, in: store, deletes, back) }
  }

  private static func tryAgainBeforeOthers(_ pending: PendingLibraryDelete, in store: ClipStore, _ deletes: PendingUserDeletes,
                                           _ back: @escaping @MainActor () -> Void) {
    guard let token = pending.userDeleteToken else { return }
    deletes.registerFlusher(token) {
      do {
        _ = try putBack(pending, in: store, deletes)
        back()
      } catch {
        // Only a quit takes the failure over, and must not wait for this any longer.
        if (deletes.deferUndoFailure ?? deletes.deferFailure)(StorageFailure(error)) { _ = deletes.end(token, failure: nil) }
        else { tryAgainBeforeOthers(pending, in: store, deletes, back) }
      }
    }
  }

  /// The clips are back in the store.
  private func showBack(_ pending: PendingLibraryDelete) {
    if pendingDelete === pending { pendingDelete = nil }
    // A newer delete keeps its own Undo.
    if pendingDelete == nil { endUndoBanner() }
    reloadInPlace()
  }

  private func undo(_ pending: PendingLibraryDelete, selects: Bool) -> Bool {
    pending.timerTask?.cancel()
    pending.timerTask = nil
    let restored: [ItemID]
    do {
      restored = try Self.putBack(pending, in: store, userDeletes)
    } catch {
      keep(pending)
      showUndoFailed()
      return false
    }
    if pendingDelete === pending { pendingDelete = nil }
    if selects { nextInPlace = nil } // the clip that comes back is chosen
    endUndoBanner()
    guard !restored.isEmpty else { return false }
    if selects { returning = pending.previousSelectedID ?? pending.ids.first }
    onStoreMutated()
    reloadInPlace()
    let notice = restored.count == 1 ? "Restored clip" : "Restored \(restored.count) clips"
    onUndoAnnouncement?(notice)
    return true
  }

  private func showUndoFailed() {
    let note = Self.undoFailedBanner
    showBanner(note.message, action: note.action, isError: true, hold: nil, announcement: nil)
  }

  /// The note of a delete that is undone or committed goes. An older one that couldn't be undone gets its own back.
  private func endUndoBanner() {
    guard statusBanner?.isUndoDelete == true else { return }
    if failedUndo == nil { clearBanner() } else { showUndoFailed() }
  }

  private func commitPendingDeleteNow(_ pending: PendingLibraryDelete) {
    guard !pending.finalized else { return }
    // The person wants these clips back, so another delete or closing the window doesn't delete them.
    if pending.undoFailed {
      // It is finalized when nothing was left to bring back: no other try is needed then.
      if !undo(pending, selects: false), !pending.finalized { Self.failedUndos.append((store, pending)) }
      if pendingDelete === pending { pendingDelete = nil }
      return
    }
    pending.finalized = true
    pending.timerTask?.cancel()
    pending.timerTask = nil
    if pendingDelete === pending { pendingDelete = nil }
    if let token = pending.userDeleteToken {
      userDeletes?.clearFlusher(token)
    }
    endUndoBanner()

    let store = self.store
    let deletes = self.userDeletes
    let onStoreMutated = self.onStoreMutated
    let onDeleted = self.onDeleted
    let storeToken = pending.storeToken
    let ids = pending.ids
    let userDeleteToken = pending.userDeleteToken
    let previousSelectedID = pending.previousSelectedID
    let gone = GoneClips(of: ids), tell: @MainActor @Sendable ([ItemID]) -> Void = { $0.forEach(onDeleted) }
    let committed: @Sendable () -> Void = {
      let new = gone.next(in: store)
      if !new.isEmpty { DispatchQueue.main.async { tell(new) } }
    }
    // Keep commit alive even if the Library window closes before SQLite finishes.
    Task { [weak self] in
      let failure: StorageFailure? = await Task.detached(priority: .userInitiated) {
        do {
          _ = try store.commitStagedDelete(token: storeToken, onCommit: committed)
          return nil
        } catch { return StorageFailure(error) }
      }.value
      let ok = failure == nil
      let deferred = userDeleteToken.map { deletes?.end($0, failure: failure) ?? false } ?? false
      var isLeft = false
      if !ok && !deferred {
        let joined: [ItemID: ItemID]
        (joined, isLeft) = await Task.detached(priority: .userInitiated) {
          var joined: [ItemID: ItemID] = [:]
          do {
            _ = try store.undoStagedDelete(token: storeToken) { joined = $0 }
            return (joined, false)
          } catch {
            // The clips can't be shown again either, so Orbit goes on trying to delete them.
            store.finishLater(token: storeToken, onDone: committed)
            return (joined, true)
          }
        }.value
        if !joined.isEmpty { OrbitWorkspace.shared.join(joined) }
      }
      onStoreMutated()
      guard let self else { return }
      if !ok, !isLeft { nextInPlace = nil } // the same: the clip is back
      if !ok && !deferred {
        if !isLeft, let prev = previousSelectedID { self.returning = prev }
        self.reloadInPlace()
        self.showBanner(isLeft ? "Couldn't delete it yet. Soltro keeps trying." : Self.deleteFailed(ids.count),
                        revealURL: nil, isError: true)
      } else if ok {
        self.reloadInPlace()
      }
    }
  }

  /// Deletes one or more clips immediately in a single store transaction, updating local rows on commit.
  private func commitImmediateDelete(_ targets: [ItemSummary]) {
    guard !targets.isEmpty else { return }
    let store = self.store
    let ids = targets.map(\.id)
    let isSingle = ids.count == 1
    // Registered now, before the delete starts, so a quit in the same instant waits for it.
    let deletes = userDeletes
    let token = deletes?.begin(), asked = store.stagedSoFar
    var invalidated = false
    let committed: @MainActor @Sendable () -> Void = { [weak self] in
      guard let self, !invalidated else { return }
      invalidated = true
      self.removeDeletedItems(ids)
      for id in ids { self.onDeleted(id) }
    }
    Task { [weak self] in
      let failure: StorageFailure? = await Task.detached(priority: .userInitiated) {
        do {
          if isSingle {
            try store.delete(ids[0], asked: asked, onCommit: { DispatchQueue.main.async { committed() } })
          } else {
            try store.delete(ids, asked: asked, onCommit: { DispatchQueue.main.async { committed() } })
          }
          return nil
        } catch { return StorageFailure(error) }
      }.value
      let ok = failure == nil
      // During a quit a failure becomes the next launch's notice instead of a banner.
      let deferred = token.map { deletes?.end($0, failure: failure) ?? false } ?? false
      guard let self else { return }
      // A thrown delete did not commit, or only in part: the refresh shows what is left. Rewrites are batched separately; only
      // success removes the rows locally, before either refresh can fail.
      for id in ids {
        let key = id.rawValue as NSString
        textPreviewCache.removeObject(forKey: key)
        imagePreviewCache.removeObject(forKey: key)
        thumbnailCache.removeObject(forKey: key)
      }
      if ok { committed() }
      onStoreMutated()
      reloadInPlace()
      if ok {
        showBanner(isSingle ? "Deleted clip" : "Deleted \(ids.count) clips", revealURL: nil, isError: false)
      } else if !deferred {
        showBanner(Self.deleteFailed(ids.count), revealURL: nil, isError: true)
      }
    }
  }

  /// On a full disk many clips go in parts, so some of them can be gone.
  private static func deleteFailed(_ count: Int) -> String {
    count == 1 ? "Couldn't delete the clip. Try again." : "Couldn't delete all the clips. Try again."
  }

  /// One-click save to the configured secure `.txt` folder (`0700` Orbit subfolder, non-indexed, `0600` file).
  @discardableResult
  func saveTextToSecureFolder(_ item: ItemSummary, into root: URL? = nil) async -> URL? {
    let directory = root ?? settings.resolvedSecureTextExportDirectory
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
      showBanner("Couldn't save the file. Try another folder.", revealURL: nil, isError: true)
      return nil
    }
  }

  /// Interactive Save As dialog for a `.txt` file (still written with `0600` owner-only permissions).
  func saveTextAs(_ item: ItemSummary) {
    let panel = NSSavePanel()
    panel.title = "Save Text to Secure .txt File"
    panel.allowedContentTypes = [.plainText]
    panel.directoryURL = settings.resolvedSecureTextExportDirectory
    panel.nameFieldStringValue = "Soltro-Clip.txt"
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
        showBanner("Couldn't write the file. Try another folder.", revealURL: nil, isError: true)
      }
    }
  }

  /// Exports the current view's text clips, including pages not loaded yet, to one `0600` `.txt` file.
  /// It takes what the list takes: a shelf's All / Images / Text / Files and the Clipboard's sort order.
  @discardableResult
  func exportCurrentViewToSecureText() async -> URL? {
    let shelfIDs = tool == .shelves ? workspaceIDs : nil
    let form = tool == .shelves ? shelfForm : nil
    let order = clipOrder, names = appInfos.mapValues(\.name)
    let filter = LibraryFilter(scope: scope, query: query)
    let directory = settings.resolvedSecureTextExportDirectory
    let label = shelfIDs == nil ? scopeHeading : "Shelf"
    let store = self.store
    enum ExportOutcome: Sendable {
      case empty
      /// `total`: the texts met so far. `rest`: where the view goes on, if it wasn't read to its end.
      case exported(URL, Int, total: Int, rest: PageCursor?)
      case failed
    }
    let outcome: ExportOutcome = await Task.detached(priority: .userInitiated) {
      do {
        var textItems: [ItemSummary] = [], total = 0, rest: PageCursor?
        if let shelfIDs {
          let query = filter.query.trimmingCharacters(in: .whitespacesAndNewlines)
          for id in shelfIDs {
            guard let item = try? store.summary(ItemID(id)), item.panel == .text, form == nil || ClipForm(item) == form,
                  query.isEmpty || item.title.localizedCaseInsensitiveContains(query) else { continue }
            total += 1
            if textItems.count < 5_000 { textItems.append(item) }
          }
        } else if order != .recent {
          // The list's own order, so the same first 5,000 qualify and the file reads as the list does.
          let entries = try ClipOrder.index(filter, in: store)
          total = entries.filter { $0.form != .image }.count
          for entry in entries.ordered(by: order, names: names) {
            if textItems.count == 5_000 { break }
            guard let item = try? store.summary(entry.id), item.panel == .text else { continue }
            textItems.append(item)
          }
        } else {
        repeat {
          let page = try store.libraryPage(filter: filter, after: rest, limit: 200)
          let texts = page.items.filter { $0.panel == .text }
          total += texts.count
          textItems += texts.prefix(5_000 - textItems.count)
          rest = page.next
        } while rest != nil && textItems.count < 5_000
        }
        guard let written = try Self.writeSecureTextExport(of: textItems, from: store, into: directory, label: label) else {
          return .empty
        }
        return .exported(written.url, written.count, total: total, rest: rest)
      } catch {
        return .failed
      }
    }.value
    switch outcome {
    case .empty:
      showBanner("No text clips here. Pick a view with some.", revealURL: nil, isError: true)
      return nil
    case .exported(let url, let count, let total, let rest):
      func line(_ total: Int) -> String {
        let part = total > 5_000 ? "the first \(count.formatted()) of \(total.formatted())" : "\(count)"
        return "Exported \(part) clips to \(url.lastPathComponent)"
      }
      guard let rest else {
        showBanner(line(total), revealURL: url, isError: false)
        return url
      }
      // Counting a large history takes a while: the line comes first, and the total once it's known.
      let first = "Exported the first \(count.formatted()) clips to \(url.lastPathComponent)"
      showBanner(first, revealURL: url, isError: false)
      exportCount?.cancel()
      let counting = Task.detached(priority: .utility) { try Self.countTexts(filter, after: rest, in: store) }
      exportCount = counting
      Task { [weak self] in
        guard let more = try? await counting.value, let self, statusBanner?.message == first else { return }
        showBanner(line(total + more), revealURL: url, isError: false)
      }
      return url
    case .failed:
      showBanner("Couldn't export. Try another folder.", revealURL: nil, isError: true)
      return nil
    }
  }

  nonisolated private static func countTexts(_ filter: LibraryFilter, after start: PageCursor, in store: ClipStore) throws -> Int {
    var count = 0, cursor: PageCursor? = start
    while let after = cursor {
      try Task.checkCancellation() // a closed Library lets go of the store after the page at hand
      let page = try store.libraryPage(filter: filter, after: after, limit: 200)
      count += page.items.filter { $0.panel == .text }.count
      cursor = page.next
    }
    return count
  }

  /// Writes the listed clips' text to one file and returns it with the number of clips written,
  /// or `nil` without writing when none is left. The store has a text for every clip that still
  /// exists (its title if nothing else), so a clip without one was deleted after it was listed.
  nonisolated static func writeSecureTextExport(
    of summaries: [ItemSummary],
    from store: ClipStore,
    into directory: URL,
    label: String
  ) throws -> (url: URL, count: Int)? {
    let textsByID = try store.exportableTexts(for: summaries.map(\.id))
    let entries = summaries.compactMap { summary in
      textsByID[summary.id].map { (summary: summary, text: $0) }
    }
    guard !entries.isEmpty else { return nil }
    let url = try ClipboardExporter.exportSecureTextBundle(entries, into: directory, label: label)
    return (url, entries.count)
  }

  /// One-click save of an image clip into the configured image folder (default: Screenshots / Desktop).
  @discardableResult
  func saveImageToFolder(_ item: ItemSummary, into root: URL? = nil) async -> URL? {
    let directory = root ?? settings.resolvedImageExportDirectory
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
      showBanner("Couldn't save the image. Try another folder.", revealURL: nil, isError: true)
      return nil
    }
  }

  enum ShelfFileAction { case reveal, save, airDrop }

  func handleShelfFile(_ item: ItemSummary, action: ShelfFileAction) {
    guard tool == .shelves, containsItem(item.id) else { return }
    let store = self.store
    Task { [weak self] in
      let file: URL? = await Task.detached(priority: .userInitiated) {
        guard let reps = try? store.representations(item.id) else { return nil }
        let urls = reps.filter { $0.type == PasteboardTypes.fileURL }
        guard urls.count == 1, let url = URL(dataRepresentation: urls[0].data, relativeTo: nil),
              url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
      }.value
      guard let self, tool == .shelves, containsItem(item.id) else { return }
      guard let file else {
        showBanner("Choose one available file.", revealURL: nil, isError: true)
        return
      }
      switch action {
      case .reveal:
        NSWorkspace.shared.activateFileViewerSelecting([file])
      case .airDrop:
        guard let service = NSSharingService(named: .sendViaAirDrop), service.canPerform(withItems: [file]) else {
          showBanner("AirDrop is unavailable for this file.", revealURL: nil, isError: true)
          return
        }
        service.perform(withItems: [file])
      case .save:
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = true
        picker.prompt = "Save Copy"
        guard picker.runModal() == .OK, let directory = picker.url else { return }
        let destination = directory.appendingPathComponent(file.lastPathComponent)
        let saved = await Task.detached(priority: .userInitiated) {
          do {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { return false }
            try FileManager.default.copyItem(at: file, to: destination)
            return true
          } catch { return false }
        }.value
        showBanner(saved ? "Saved a copy" : "Couldn’t copy the file. Check the folder and filename.",
                   revealURL: saved ? destination : nil, isError: !saved)
      }
    }
  }

  func convertShelfImage(_ item: ItemSummary, to type: UTType) {
    guard tool == .shelves, containsItem(item.id), let ext = type.preferredFilenameExtension else { return }
    let panel = NSSavePanel()
    panel.title = "Convert Image"
    panel.allowedContentTypes = [type]
    panel.nameFieldStringValue = "Soltro-Image." + ext
    guard panel.runModal() == .OK, let destination = panel.url else { return }
    let store = self.store
    Task { [weak self] in
      let saved = await Task.detached(priority: .userInitiated) {
        autoreleasepool {
          guard let input = try? store.exportableImage(for: item.id),
                let source = CGImageSourceCreateWithData(input.data as CFData, nil),
                CGImageSourceGetCount(source) == 1, PictureLimit.allows(source) else { return false }
          let bytes = NSMutableData()
          guard let writer = CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil) else { return false }
          CGImageDestinationAddImageFromSource(writer, source, 0, nil)
          guard CGImageDestinationFinalize(writer) else { return false }
          let output = ExportableImage(type: type.identifier, fileExtension: ext, data: bytes as Data)
          return (try? ClipboardExporter.exportImage(output, to: destination)) != nil
        }
      }.value
      self?.showBanner(saved ? "Converted image" : "Couldn’t convert this image.",
                       revealURL: saved ? destination : nil, isError: !saved)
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
      panel.nameFieldStringValue = "Soltro-Image.\(exportable.fileExtension)"
      panel.canCreateDirectories = true
      guard panel.runModal() == .OK, let destination = panel.url else { return }
      let ok = await Task.detached(priority: .userInitiated) {
        (try? ClipboardExporter.exportImage(exportable, to: destination)) != nil
      }.value
      if ok {
        showBanner("Saved \(destination.lastPathComponent)", revealURL: destination, isError: false)
      } else {
        showBanner("Couldn't save the image. Try another folder.", revealURL: nil, isError: true)
      }
    }
  }

  /// Runs the folder chooser; true when a folder was picked (false on cancel).
  @discardableResult
  func chooseFolder(isImages: Bool) -> Bool {
    let panel = NSOpenPanel()
    panel.title = isImages ? "Choose Saved Images Folder" : "Choose Secure Text Folder"
    panel.prompt = "Select"
    panel.allowsMultipleSelection = false
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.directoryURL = isImages ? settings.resolvedImageExportDirectory : settings.resolvedSecureTextExportDirectory
    guard panel.runModal() == .OK, let url = panel.url else { return false }
    if isImages {
      settings.values.imageExportDirectory = url.path
      showBanner("Images folder set to \((url.path as NSString).abbreviatingWithTildeInPath)", revealURL: url, isError: false)
    } else {
      settings.values.secureTextExportDirectory = url.path
      showBanner("Secure text folder set to \((url.path as NSString).abbreviatingWithTildeInPath)", revealURL: url, isError: false)
    }
    onChange?(.preview)
    return true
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
    if Self.open === self { Self.open = nil }
    completedObserver.map(NotificationCenter.default.removeObserver)
    if let pending = pendingDelete, !pending.finalized {
      commitPendingDeleteNow(pending)
    }
    loadedKey = nil
    goneTask?.cancel()
    kept = nil
    onChange = nil
    onRemoved = nil
    onMayHaveLost = nil
    onUndoAnnouncement = nil
    markAllTask?.cancel()
    pageTask?.cancel()
    statsTask?.cancel()
    refreshTask?.cancel()
    detailTask?.cancel()
    hoverDebounceTask?.cancel()
    searchDebounceTask?.cancel()
    appLookupTask?.cancel()
    bannerTask?.cancel()
    exportCount?.cancel()
    thumbnailTasks.values.forEach { $0.cancel() }
    thumbnailTasks.removeAll()
    locationTasks.values.forEach { $0.cancel() }
    locationTasks.removeAll()
    locationCache.removeAll()
    factsCache.removeAll()
    thumbnailCache.removeAllObjects()
    textPreviewCache.removeAllObjects()
    imagePreviewCache.removeAllObjects()
    imagePixelSizes.removeAll()
    resolutionTask?.cancel()
    resolutionTask = nil
    appInfos.removeAll()
    items.removeAll()
    itemIndexByID.removeAll()
    selectedTextPreview = nil
    selectedImagePreview = nil
    totals = nil
    stats = nil
    statsReloadOwed = false
  }

  /// `hold` is how long the toast stays. Quick confirmations pass a short hold; deletes, errors,
  /// notices and Reveal toasts keep the 5 s default so the person has time to read or act.
  func showBanner(_ message: String, revealURL: URL?, isError: Bool, hold: TimeInterval = 5) {
    showBanner(message, action: revealURL.map(BannerAction.reveal), isError: isError, hold: hold, announcement: nil)
  }

  /// A dragged clip couldn't be handed over.
  func tell(_ notice: PasteNotice) { showBanner("\(notice.title) \(notice.detail)", revealURL: nil, isError: true) }

  private func showBanner(
    _ message: String,
    action: BannerAction?,
    isError: Bool,
    hold: TimeInterval?,
    announcement: String?
  ) {
    bannerTask?.cancel()
    statusBanner = StatusBanner(message: message, action: action, isError: isError, announcement: announcement)
    onChange?(.banner)
    if let hold {
      bannerTask = Task { [weak self] in
        try? await Task.sleep(for: .seconds(hold))
        guard !Task.isCancelled else { return }
        self?.statusBanner = nil
        self?.onChange?(.banner)
      }
    }
  }

  private func clearBanner() {
    bannerTask?.cancel()
    bannerTask = nil
    guard statusBanner != nil else { return }
    statusBanner = nil
    onChange?(.banner)
  }

  func resolveApps(for bundleIDs: [String]) {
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
      onChange?(.feedAppMetadata)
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

  nonisolated static func decodeRowThumbnail(at url: URL, maxPixelSize: Int) async -> CGImage? {
    @Sendable func open() -> CGImageSource? {
      CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
    }
    return await open()?.shrunk(to: maxPixelSize, fresh: open)
  }

  /// Decodes the selected image at the size the zoom view asks for (capped), off the main thread.
  /// Only the newest request survives; `completion` runs on the main actor and only while the
  /// same item is still selected, so a stale decode never lands on a newer selection.
  func decodeSelectedImage(maxPixelSize: Int, completion: @escaping @MainActor (ItemID, CGImage) -> Void) {
    resolutionTask?.cancel()
    guard let id = selectedID else { return }
    let store = self.store
    let pixels = max(64, min(maxPixelSize, Self.maxZoomDecodePixels))
    resolutionTask = Task { [weak self] in
      let work = Task.detached(priority: .userInitiated) { await Self.decodeImage(store: store, id: id, maxPixelSize: pixels) }
      let decoded = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
      guard !Task.isCancelled, let self, self.selectedID == id, let image = decoded?.0 else { return }
      completion(id, image)
    }
  }

  func cancelImageResolution() {
    resolutionTask?.cancel()
    resolutionTask = nil
  }

  /// Downsampled image plus the original's oriented pixel size, read from ImageIO properties.
  /// The text preview's bound (TextExtraction appends an ellipsis past it).
  nonisolated static let textPreviewLimit = 32_768

  private nonisolated static func decodeImage(store: ClipStore, id: ItemID, maxPixelSize: Int, fitting box: CGSize? = nil) async -> (CGImage, CGSize, ClipFacts)? {
    guard !Task.isCancelled, let preview = try? store.previewSource(id) else { return nil }
    let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
    let source: CGImageSource?
    if let url = preview.imageURL {
      source = CGImageSourceCreateWithURL(url as CFURL, uncached)
    } else if let data = preview.imageData {
      source = CGImageSourceCreateWithData(data as CFData, uncached)
    } else {
      source = nil
    }
    guard let source else { return nil }
    var size: CGSize?, limit = maxPixelSize
    if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
       let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 {
      let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
      let full = (5...8).contains(orientation) ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
      size = full
      if let box, box.width > 0, box.height > 0 {
        let shown = min(1, box.width / full.width, box.height / full.height) * max(full.width, full.height)
        limit = max(64, min(maxPixelSize, Int(shown.rounded(.up))))
      }
    }
    guard let image = await downsampleImage(source, maxPixelSize: limit) else { return nil }
    return (image, size ?? CGSize(width: image.width, height: image.height), imageFacts(source, byteCount: preview.byteCount))
  }

  private nonisolated static func downsampleImage(at url: URL, maxPixelSize: Int) async -> CGImage? {
    let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithURL(url as CFURL, uncached) else { return nil }
    return await downsampleImage(source, maxPixelSize: maxPixelSize)
  }

  private nonisolated static func downsampleImage(_ data: Data, maxPixelSize: Int) async -> CGImage? {
    let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithData(data as CFData, uncached) else { return nil }
    return await downsampleImage(source, maxPixelSize: maxPixelSize)
  }

  private nonisolated static func downsampleImage(_ source: CGImageSource, maxPixelSize: Int) async -> CGImage? {
    guard PictureLimit.allows(source) else { return nil }
    return await source.shrunk(to: maxPixelSize)
  }
}

// MARK: - Pure AppKit Views (CALayer-driven, zero full-window CPU bitmaps)

/// One Information row in the preview's details: label left in the secondary colour, value right,
/// a hairline under it (Finder's column-view preview).
private final class PreviewDetailRowView: NSView {
  private let keyLabel = NSTextField(labelWithString: "")
  private let valueLabel = NSTextField(labelWithString: "")
  var probeText: (label: String, value: String) { (keyLabel.stringValue, valueLabel.stringValue) }
  private let iconView = CGImageLayerView(gravity: .resizeAspect, cornerRadius: 3)
  private let separator = FlippedLayerView(fill: LibraryPalette.border)
  private var hasIcon = false
  /// Where / Source URL: a click reveals the file or opens the page.
  private var action: (() -> Void)?
  private var actionName: String?

  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { action != nil && !isBeingClicked }
  override var canBecomeKeyView: Bool { action != nil && NSApp.isFullKeyboardAccessEnabled }
  override var focusRingMaskBounds: NSRect {
    action != nil ? KeyboardFocusCue.ringBounds(for: self) : .zero
  }
  override func drawFocusRingMask() {
    guard action != nil else { return }
    let r = LibraryTokens.radii.small
    NSBezierPath(roundedRect: bounds, xRadius: r, yRadius: r).fill()
  }

  init() {
    super.init(frame: .zero)
    valueLabel.alignment = .right
    for label in [keyLabel, valueLabel] {
      label.usesSingleLineMode = true
      label.lineBreakMode = .byTruncatingMiddle
      addSubview(label)
    }
    addSubview(iconView)
    addSubview(separator)
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
  }

  required init?(coder: NSCoder) { nil }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    needsLayout = true
  }

  func configure(
    label: String, value: String, icon: CGImage?, showsSeparator: Bool,
    tooltip: String? = nil, dimmed: Bool = false, action: (() -> Void)? = nil, actionName: String? = nil,
    palette: StudyPalette
  ) {
    Study.set(keyLabel, label, 12, 400, palette.muted)
    Study.set(valueLabel, value, 12.5, 400, dimmed ? palette.muted : action != nil ? palette.accent : palette.ink, tabular: true)
    separator.fillColor = palette.sep
    separator.applyLayerStyle()
    hasIcon = icon != nil
    iconView.isHidden = !hasIcon
    iconView.setImage(icon)
    separator.isHidden = !showsSeparator
    self.action = action
    self.actionName = actionName
    toolTip = tooltip
    setAccessibilityRole(action != nil ? .button : .staticText)
    setAccessibilityLabel(actionName.map { "\(label), \($0)" } ?? label)
    setAccessibilityValue(value)
    window?.invalidateCursorRects(for: self)
    needsLayout = true
  }

  func clear() {
    iconView.setImage(nil)
    action = nil
    toolTip = nil
  }

  override func resetCursorRects() {
    if action != nil { addCursorRect(bounds, cursor: .pointingHand) }
  }

  override func accessibilityPerformPress() -> Bool {
    guard let action else { return false }
    action()
    return true
  }

  override func keyDown(with event: NSEvent) {
    if let action, [49, 36, 76].contains(event.keyCode) {
      action()
    } else {
      super.keyDown(with: event)
    }
  }

  override func mouseUp(with event: NSEvent) {
    guard let action, bounds.contains(convert(event.locationInWindow, from: nil)) else {
      super.mouseUp(with: event)
      return
    }
    action()
  }

  // A row with an action takes the click itself (no window drag, no feed hover handoff).
  override func mouseDown(with event: NSEvent) {
    if action == nil { super.mouseDown(with: event) }
  }

  override func layout() {
    super.layout()
    let w = bounds.width
    let h = bounds.height
    // Truncating labels report no intrinsic width; measure the strings themselves.
    let keyW = min(ceil(keyLabel.attributedStringValue.size().width) + 4, floor(w * 0.45))
    keyLabel.frame = NSRect(x: 0, y: floor((h - 16) / 2), width: keyW, height: 16)
    let available = max(20, w - keyW - 12 - (hasIcon ? 18 : 0))
    let valueW = min(ceil(valueLabel.attributedStringValue.size().width) + 4, available)
    valueLabel.frame = NSRect(x: w - valueW, y: floor((h - 16) / 2), width: valueW, height: 16)
    iconView.frame = NSRect(x: w - valueW - 18, y: floor((h - 14) / 2), width: 14, height: 14)
    separator.frame = NSRect(x: 0, y: h - 1, width: w, height: 1)
  }
}

/// The details header's app + category chip (round 6). Its colours, shared with the contrast probe.
enum LibraryCategoryBadgeStyle {
  static func colors(_ c: LibraryColors) -> (fill: NSColor, border: NSColor, text: NSColor) {
    (c.controlFill, c.border, c.subtleText)
  }
}

/// The details title line's logo: the source app's icon, or the category's symbol when the clip
/// has no source app. No text; the category is in the tooltip and the accessibility label. A
/// click shows that category in the feed.
private final class CategoryBadgeView: NSView {
  private let iconView = CGImageLayerView(gravity: .resizeAspect, cornerRadius: 7)
  private let symbolView = NSImageView()
  private var hasIcon = false
  var onPress: (() -> Void)?

  private static let size: CGFloat = 18

  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { onPress != nil && !isBeingClicked }
  override var canBecomeKeyView: Bool { onPress != nil && NSApp.isFullKeyboardAccessEnabled }
  override var focusRingMaskBounds: NSRect {
    onPress != nil ? KeyboardFocusCue.ringBounds(for: self) : .zero
  }
  override func drawFocusRingMask() {
    guard onPress != nil else { return }
    let r = LibraryTokens.radii.small
    NSBezierPath(roundedRect: bounds, xRadius: r, yRadius: r).fill()
  }

  init() {
    super.init(frame: .zero)
    symbolView.imageScaling = .scaleProportionallyUpOrDown
    addSubview(iconView)
    addSubview(symbolView)
    setAccessibilityElement(true)
    setAccessibilityRole(.button)
  }

  required init?(coder: NSCoder) { nil }

  func configure(category: LibraryCategory, appName: String?, appIcon: CGImage?) {
    hasIcon = appIcon != nil
    iconView.isHidden = !hasIcon
    iconView.setImage(appIcon)
    symbolView.isHidden = hasIcon
    if !hasIcon {
      let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
      symbolView.image = NSImage(systemSymbolName: category.symbolName, accessibilityDescription: nil)?
        .withSymbolConfiguration(config)
      symbolView.contentTintColor = LibraryCategoryBadgeStyle.colors(LibraryTheme.current.colors).text
    }
    let source = appName.map { ", from \($0)" } ?? ""
    setAccessibilityLabel("\(category.displayName)\(source). Show this category")
    toolTip = appName.map { "\($0) · \(category.displayName)" } ?? category.displayName
    window?.invalidateCursorRects(for: self)
    needsLayout = true
  }

  var fittingWidth: CGFloat { Self.size }
  static var fittingHeight: CGFloat { size }

  override func layout() {
    super.layout()
    let side = min(bounds.width, bounds.height)
    let box = NSRect(x: bounds.maxX - side, y: floor((bounds.height - side) / 2), width: side, height: side)
    iconView.frame = box
    symbolView.frame = box
  }

  override func resetCursorRects() {
    if onPress != nil { addCursorRect(bounds, cursor: .pointingHand) }
  }

  override func accessibilityPerformPress() -> Bool {
    guard let onPress else { return false }
    onPress()
    return true
  }

  override func keyDown(with event: NSEvent) {
    if let onPress, [49, 36, 76].contains(event.keyCode) {
      onPress()
    } else {
      super.keyDown(with: event)
    }
  }

  override func mouseDown(with event: NSEvent) {
    if onPress == nil { super.mouseDown(with: event) }
  }

  override func mouseUp(with event: NSEvent) {
    guard let onPress, bounds.contains(convert(event.locationInWindow, from: nil)) else {
      super.mouseUp(with: event)
      return
    }
    onPress()
  }
}

/// The Library toast: only its Reveal button takes clicks. The rest of the toast is transparent to
/// hit testing so a click aimed at what is under it still reaches that control.
private final class ToastView: FlippedLayerView {
  weak var revealButton: NSView?

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let button = revealButton, !button.isHidden, !isHidden, alphaValue > 0 else { return nil }
    let local = convert(point, from: superview)
    return button.frame.contains(local) ? button : nil
  }
}

private class FlippedLayerView: NSView {
  var fillColor: NSColor?
  var borderColor: NSColor?
  var borderWidth: CGFloat = 0
  var cornerRadius: CGFloat = 0

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }

  /// `topSpecular` is accepted for source compatibility and ignored: the redesign drops the
  /// glassy highlight line in favor of flat, quiet surfaces.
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


/// Displays a `CGImage` directly via `CALayer.contents` so CoreGraphics RIP software rasterization
/// (`ripc_AcquireRIPImageData`) is bypassed completely. Uses an inner sublayer so subtle hover zoom
/// stays cleanly clipped inside the view's rounded border with zero layout or bitmap overhead.
private final class CGImageLayerView: NSView {
  private let gravity: CALayerContentsGravity
  private let contentLayer = CALayer()
  private var fittedSize: CGSize?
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
    contentLayer.frame = contentFrame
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

  /// Shows `cgImage` whole, in its own proportions, with nothing behind it: the way Finder
  /// shows a file. A picture's corners are rounded; a document icon brings its own outline.
  func setFittedImage(_ cgImage: CGImage?, rounded: Bool) {
    fittedSize = cgImage.map { CGSize(width: $0.width, height: $0.height) }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    contentLayer.contents = cgImage
    contentLayer.cornerRadius = rounded ? 4 : 0
    contentLayer.cornerCurve = .continuous
    contentLayer.masksToBounds = rounded
    contentLayer.borderWidth = rounded ? 0.5 : 0
    contentLayer.borderColor = LibraryPalette.borderStrong.cgColor
    contentLayer.frame = contentFrame
    CATransaction.commit()
  }

  private var contentFrame: CGRect {
    guard let fittedSize, fittedSize.width > 0, fittedSize.height > 0 else { return bounds }
    let scale = min(bounds.width / fittedSize.width, bounds.height / fittedSize.height)
    let size = CGSize(width: fittedSize.width * scale, height: fittedSize.height * scale)
    return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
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

/// The logo without colour, for empty pages.
private final class OrbitBrandMarkView: NSView {
  private let imageView = NSImageView()

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    setAccessibilityElement(false)
    imageView.contentTintColor = LibraryPalette.primaryText
    imageView.setAccessibilityElement(false)
    addSubview(imageView)
  }

  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    imageView.frame = bounds
    if imageView.image?.size != bounds.size, !bounds.isEmpty { imageView.image = BrandIcons.mark(bounds.size) }
  }
}

/// Pure AppKit tactile button with optically centered `[icon + label]` layout, instant pointer-down
/// `scale(0.97)` feedback, drag-out press cancel, hover fill, and `flashSuccess()` checkmark swap.
/// Exposes a button role to VoiceOver and, with Full Keyboard Access, takes focus (Space/Return press).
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
  /// Icon above a small label, like Finder's preview actions ("Rotate Left", "Markup").
  var isStacked = false {
    didSet { needsLayout = true }
  }

  /// The icon's resting color, for a button whose background changes under it.
  func setIdleTint(_ color: NSColor) {
    guard color != baseTextColor else { return }
    baseTextColor = color
    if successResetTask == nil { iconView.contentTintColor = color }
  }

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  init(
    title: String,
    symbol: String? = nil,
    fontSize: CGFloat = 12,
    weight: NSFont.Weight = .medium,
    textColor: NSColor = LibraryPalette.primaryText,
    fill: NSColor = LibraryPalette.cardElevated,
    hoverFill: NSColor? = nil,
    border: NSColor = .clear,
    hoverBorder: NSColor? = nil,
    cornerRadius: CGFloat = LibraryTokens.radii.control,
    iconSize: CGFloat = 13,
    horizontalPadding: CGFloat = 12,
    deferSymbol: Bool = false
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

    applyContent(title: baseTitle, symbol: deferSymbol ? nil : baseSymbol, textColor: baseTextColor, font: baseFont)
    applyColors(animated: false)
  }

  func ensureSymbolLoaded() {
    guard let baseSymbol, iconView.image == nil else { return }
    applyContent(title: baseTitle, symbol: baseSymbol, textColor: baseTextColor, font: baseFont)
    needsLayout = true
  }

  required init?(coder: NSCoder) { nil }

  var fittingWidth: CGFloat {
    let hasIcon = iconView.image != nil || baseSymbol != nil
    let hasText = !labelField.stringValue.isEmpty
    let textW = hasText ? ceil(labelField.fittingSize.width) : 0
    if isStacked { return horizontalPadding * 2 + max(hasIcon ? iconSize : 0, textW) }
    let gap: CGFloat = (hasIcon && hasText) ? 6 : 0
    let iconW: CGFloat = hasIcon ? iconSize : 0
    return horizontalPadding * 2 + iconW + gap + textW
  }

  // MARK: Accessibility + keyboard

  /// For a button that is one choice of several (a section bar): VoiceOver reads it as a radio
  /// button with its selected state. Nil leaves an ordinary button.
  var accessibilitySelection: Bool?
  /// Spoken instead of the title or tooltip, for an icon button whose tooltip is too short to say
  /// what it acts on.
  var accessibilityName: String?

  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { accessibilitySelection == nil ? .button : .radioButton }
  override func accessibilityValue() -> Any? { accessibilitySelection.map { $0 ? 1 : 0 } }
  override func accessibilityLabel() -> String? {
    accessibilityName ?? (baseTitle.isEmpty ? (toolTip ?? baseSymbol) : baseTitle)
  }
  override func isAccessibilityEnabled() -> Bool { isEnabled }
  override func accessibilityPerformPress() -> Bool {
    guard isEnabled else { return false }
    onPress?()
    return true
  }

  /// A button inside a group that owns the keyboard (a segmented control) is not a key view itself.
  var ownedByKeyGroup = false
  /// A click leaves the focus in the text field that has it: the press ends the typing itself.
  /// Otherwise the entry could build the page again under the click, and the press would be lost.
  var clickKeepsFocus = false
  override var acceptsFirstResponder: Bool {
    isEnabled && !ownedByKeyGroup && !(clickKeepsFocus && NSApp.currentEvent?.type == .leftMouseDown)
  }
  override var canBecomeKeyView: Bool { isEnabled && !ownedByKeyGroup && NSApp.isFullKeyboardAccessEnabled }
  override var focusRingMaskBounds: NSRect { KeyboardFocusCue.ringBounds(for: self) }
  override func drawFocusRingMask() {
    NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius).fill()
  }

  override func keyDown(with event: NSEvent) {
    switch event.keyCode {
    case 49, 36, 76: // Space, Return, keypad Enter
      guard isEnabled else { return }
      OrbitMotion.animateScale(layer, to: OrbitMotion.scalePress, duration: OrbitMotion.durationPress)
      OrbitMotion.animateScale(layer, to: 1.0, duration: OrbitMotion.durationQuick, timing: OrbitMotion.easeSmoothOut)
      onPress?()
    default:
      super.keyDown(with: event)
    }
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

  /// Swaps the button's icon to a checkmark for 1.15 s (`transitions-dev` icon swap).
  func flashSuccess(title: String? = nil) {
    successResetTask?.cancel()
    let checkColor = LibraryPalette.success
    let displayTitle = title ?? baseTitle
    applyContent(title: displayTitle, symbol: "checkmark", textColor: title != nil ? checkColor : baseTextColor, iconTint: checkColor, font: baseFont)
    OrbitMotion.animateEntrance(iconView.layer, fromScale: 0.84, fromOpacity: 0.15, duration: OrbitMotion.durationFast)
    NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [
      .announcement: title ?? "Copied",
      .priority: NSAccessibilityPriorityLevel.medium.rawValue,
    ])
    needsLayout = true

    successResetTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(1_150))
      guard !Task.isCancelled, let self else { return }
      self.successResetTask = nil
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
    // Hover in is quick; hover out is a touch softer (transitions-polish: in vs out).
    CATransaction.setAnimationDuration(isHovered ? 0.12 : 0.16)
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
    if isStacked {
      let textW = hasText ? min(w - 4, ceil(labelField.fittingSize.width) + 2) : 0
      let textH = hasText ? ceil(labelField.fittingSize.height) : 0
      let groupH = (hasIcon ? iconSize : 0) + (hasIcon && hasText ? 3 : 0) + textH
      var y = floor((h - groupH) / 2)
      if hasIcon {
        iconView.frame = NSRect(x: floor((w - iconSize) / 2), y: y, width: iconSize, height: iconSize)
        y += iconSize + 3
      }
      if hasText { labelField.frame = NSRect(x: floor((w - textW) / 2), y: y, width: textW, height: textH) }
      return
    }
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

/// Gliding selection fill for the sidebar (`transitions-dev` tabs sliding): a soft neutral
/// rounded fill, like Finder's sidebar.
private final class SidebarActivePillView: NSView {
  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    applyColors()
  }

  required init?(coder: NSCoder) { nil }
  override func updateLayer() { applyColors() }

  var palette: StudyPalette? { didSet { applyColors() } }

  private func applyColors() {
    layer?.backgroundColor = (palette?.sideOn ?? LibraryPalette.sidebarSelectedFill).cgColor
    layer?.borderColor = (palette?.sep ?? .clear).cgColor
    layer?.borderWidth = 1
    layer?.shadowColor = NSColor.study(0x1E2A65).cgColor
    layer?.shadowOpacity = 0.06
    layer?.shadowRadius = 2
    layer?.shadowOffset = CGSize(width: 0, height: 2)
    layer?.cornerRadius = 9
    layer?.cornerCurve = .continuous
  }
}

/// Receives a tracking area's pointer events and reports the position, or nil once it has left.
private final class PointerTracker: NSResponder {
  var onPointer: ((NSPoint?) -> Void)?

  override func mouseMoved(with event: NSEvent) { onPointer?(event.locationInWindow) }
  override func mouseEntered(with event: NSEvent) { onPointer?(event.locationInWindow) }
  override func mouseExited(with event: NSEvent) { onPointer?(nil) }
}

private final class SidebarNavButton: NSView {
  var onPress: (() -> Void)?
  /// Up/Down arrow while focused: move the selection by one row (selection follows focus).
  var onMove: ((Int) -> Void)?
  /// Roving Tab stop: the sidebar list is one Tab stop (its selected row), like a source list.
  var isListTabStop = false
  /// A standalone row (Settings) is a Tab stop under Full Keyboard Access, like a button.
  var isButtonTabStop = false
  private let iconView = NSImageView()
  private let appIconLayer = CGImageLayerView(gravity: .resizeAspect, cornerRadius: 5)
  private let dotView = StudyDot()
  private let titleField = NSTextField(labelWithString: "")
  private let countField = NSTextField(labelWithString: "")
  private(set) var titleText = ""
  private(set) var look = Look()
  private let palette: StudyPalette
  private var countValue: Int?
  private let hint: String?
  private var isSelected = false
  private var isHovered = false

  /// What leads the row, and whether it is a main section, a filter under one, or a collection.
  struct Look: Equatable {
    var glyph: StudyIcon?
    var tint: NSColor?
    var appIcon: CGImage?
    var dot: NSColor?
    var isFacet = false
    /// A green dot before the count: something is being watched now.
    var isLive = false
    var usesSharedPill = false
    /// What the count means, for VoiceOver. Without it the row counts clips.
    var spokenCount: String?

    static func == (a: Look, b: Look) -> Bool {
      a.glyph == b.glyph && a.tint == b.tint && a.appIcon === b.appIcon && a.dot == b.dot
        && a.isFacet == b.isFacet && a.isLive == b.isLive && a.usesSharedPill == b.usesSharedPill && a.spokenCount == b.spokenCount
    }
  }

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  init(shortcutHint: String? = nil, palette: StudyPalette) {
    self.palette = palette
    hint = shortcutHint
    super.init(frame: .zero)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    iconView.imageScaling = .scaleNone
    titleField.lineBreakMode = .byTruncatingTail
    titleField.usesSingleLineMode = true
    addSubview(titleField)
    countField.alignment = .right
    applyStyle(animated: false)
  }

  /// Changes only what is different, so a row that stays the same costs nothing.
  func show(_ title: String, look: Look, count: Int?) {
    let looks = look != self.look || titleText.isEmpty
    guard looks || title != titleText || count != countValue else { return }
    if looks {
      func keep(_ view: NSView, _ wanted: Bool) { if wanted { addSubview(view) } else { view.removeFromSuperview() } }
      appIconLayer.setImage(look.appIcon)
      if look.glyph != self.look.glyph || look.isFacet != self.look.isFacet { iconView.image = look.glyph?.image(look.isFacet ? 16 : 18) }
      keep(appIconLayer, look.appIcon != nil)
      keep(iconView, look.appIcon == nil && look.glyph != nil)
      keep(dotView, look.dot != nil || look.isLive)
    }
    self.look = look
    titleText = title
    countValue = count
    toolTip = hint.map { title + " (" + $0 + ")" }
    if let count, count > 0 {
      countField.stringValue = count.formatted(.number)
      if countField.superview == nil { addSubview(countField) }
    } else { countField.removeFromSuperview() }
    applyTextColors()
    needsLayout = true
  }

  required init?(coder: NSCoder) { nil }
  override func updateLayer() { applyStyle(animated: false) }

  // MARK: Keyboard

  // A click selects without moving keyboard focus (and its ring) off the search field or feed.
  override var acceptsFirstResponder: Bool {
    let type = NSApp.currentEvent?.type
    return type != .leftMouseDown && type != .rightMouseDown && type != .otherMouseDown
  }
  override var canBecomeKeyView: Bool {
    isListTabStop || (isButtonTabStop && NSApp.isFullKeyboardAccessEnabled)
  }
  override var focusRingMaskBounds: NSRect { KeyboardFocusCue.ringBounds(for: self) }
  override func drawFocusRingMask() {
    let radius: CGFloat = 9
    NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
  }

  override func keyDown(with event: NSEvent) {
    guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
      return super.keyDown(with: event)
    }
    switch event.keyCode {
    case 49, 36, 76: onPress?() // Space, Return, keypad Enter
    case 125: onMove?(1)        // Down arrow
    case 126: onMove?(-1)       // Up arrow
    default: super.keyDown(with: event)
    }
  }

  // MARK: Accessibility

  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { .button }
  override func accessibilityLabel() -> String? {
    if let countValue, countValue > 0 { return titleText + ", " + (look.spokenCount ?? "\(countValue) \(countValue == 1 ? "clip" : "clips")") }
    return titleText
  }
  /// Clipboard stays drawn as the open section while a category or app in it is the selected row.
  var isOuterSection = false
  override func isAccessibilitySelected() -> Bool { isSelected && !isOuterSection }
  override func accessibilityPerformPress() -> Bool {
    onPress?()
    return true
  }

  private func applyTextColors() {
    let on = isSelected
    let ink = on && look.isFacet ? palette.accent : palette.ink
    Study.set(titleField, titleText, look.isFacet ? 13 : 14, look.isFacet ? (on ? 500 : 420) : on ? 610 : 480, ink)
    iconView.contentTintColor = look.tint ?? palette.accent
    Study.set(countField, countField.stringValue, 12, 400, palette.sideMuted, tabular: true)
    dotView.fill = look.isLive ? .study(0x10B988) : look.dot
  }

  /// Whether the row is drawn with the hover fill (probes).
  var showsHoverFill: Bool { isHovered && !isSelected && layer?.backgroundColor == palette.hover.cgColor }

  private func applyStyle(animated: Bool) {
    let own = isSelected && !look.usesSharedPill
    let bg: NSColor = own ? palette.sideOn : (isHovered && !isSelected ? palette.hover : .clear)
    CATransaction.begin()
    CATransaction.setDisableActions(!animated || OrbitMotion.reduceMotion)
    CATransaction.setAnimationDuration(0.15)
    CATransaction.setAnimationTimingFunction(OrbitMotion.easeOut)
    layer?.backgroundColor = bg.cgColor
    layer?.borderColor = palette.sep.cgColor
    layer?.borderWidth = own ? 1 : 0
    layer?.cornerRadius = 9
    layer?.cornerCurve = .continuous
    CATransaction.commit()
  }

  override func layout() {
    super.layout()
    let w = bounds.width, h = bounds.height
    let lead: CGFloat = look.isFacet ? (look.appIcon == nil ? 16 : 18) : look.dot != nil ? 17 : 18
    let box = NSRect(x: 10, y: ((h - lead) / 2).rounded(), width: lead, height: lead)
    iconView.frame = box
    appIconLayer.frame = box
    var trailing: CGFloat = 10
    if countField.superview != nil {
      let cw = ceil(countField.attributedStringValue.size().width) + 4
      Study.place(countField, x: w - 8 - cw, midY: h / 2, width: cw)
      trailing = cw + 14
      if look.isLive {
        dotView.frame = NSRect(x: w - 8 - cw - 10, y: h / 2 - 3, width: 6, height: 6)
        trailing += 14
      }
    }
    if look.dot != nil { dotView.frame = NSRect(x: 14, y: h / 2 - 4.5, width: 9, height: 9) }
    let titleX = box.maxX + (look.isFacet ? 9 : 11) - 2
    Study.place(titleField, x: titleX, midY: h / 2, width: max(40, w - titleX - trailing))
  }

  /// Updates selection styling in place so scope switches glide the shared pill without
  /// tearing down and recreating every sidebar row.
  func setSelected(_ selected: Bool) {
    guard selected != isSelected else { return }
    isSelected = selected
    applyTextColors()
    applyStyle(animated: false)
  }

  /// Set only by the sidebar, which owns the one hovered row. A row doesn't track the pointer itself:
  /// it missed its exit when scrolling replaced its tracking area, and stayed lit. The row that is left
  /// goes dark at once: while it faded, two rows were lit.
  func setHovered(_ hovered: Bool, animated: Bool) {
    guard hovered != isHovered else { return }
    isHovered = hovered
    applyStyle(animated: animated && hovered)
  }

  override func mouseDown(with event: NSEvent) {
    // Sidebar navigation responds on press, like Finder's source list (apple-design: response).
    OrbitMotion.animateScale(layer, to: 0.98, duration: OrbitMotion.durationPress)
  }

  override func mouseUp(with event: NSEvent) {
    let inside = bounds.contains(convert(event.locationInWindow, from: nil))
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
  /// Return / Enter / ⌘C copy the selected clip (HIG: Return performs the default action).
  var onCopySelected: (() -> Void)?
  /// ⌘⌫ deletes the selected clip with the Library undo toast.
  var onDeleteSelected: (() -> Void)?
  /// Space opens Quick Look; ⇧Space checks the focused clip; ⌘A checks every clip of the view.
  var onQuickLook: (() -> Void)?
  var onToggleMark: (() -> Void)?
  var onMarkAll: (() -> Void)?
  /// ⌃Return opens the focused clip's menu, as a right-click does, so every command has a key path.
  var onShowMenu: (() -> Void)?
  private var trackingAreaRef: NSTrackingArea?
  private var lastHoveredRow: Int?

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func keyDown(with event: NSEvent) {
    switch event.keyCode {
    case 126: onArrowStep?(-1) // Up arrow (instant, no animation)
    case 125: onArrowStep?(1)  // Down arrow (instant, no animation)
    case 36, 76: event.modifierFlags.contains(.control) ? onShowMenu?() : onCopySelected?()
    case 49: event.modifierFlags.contains(.shift) ? onToggleMark?() : onQuickLook?()
    default: super.keyDown(with: event)
    }
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    // Caps Lock, and ⌦ by itself, set flags of their own.
    if window?.firstResponder === self,
       event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command {
      let key = event.commandKey
      if key == "c" {
        onCopySelected?()
        return true
      }
      if key == "a" {
        onMarkAll?()
        return true
      }
      if event.keyCode == 51 || event.keyCode == 117 {
        onDeleteSelected?()
        return true
      }
    }
    return super.performKeyEquivalent(with: event)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    // One area, which follows the visible part by itself. Replacing it under the pointer lost the
    // exit that was due to the old one, and the row stayed lit.
    guard trackingAreaRef == nil else { return }
    let area = NSTrackingArea(
      rect: .zero,
      options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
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

  override func menu(for event: NSEvent) -> NSMenu? {
    let row = row(at: convert(event.locationInWindow, from: nil))
    guard row >= 0 else { return nil }
    return onContextMenuForRow?(row)
  }

  /// After a reload the same row index can hold another clip: forget the last row and report
  /// the one under the pointer again, so a resting pointer re-arms the hover preview.
  func refreshHover(atWindowPoint point: NSPoint?) {
    lastHoveredRow = nil
    guard let point = point ?? (LibraryWindow.benchOffscreen ? nil : window?.mouseLocationOutsideOfEventStream) else { return }
    updateHover(atWindowPoint: point)
  }

  /// Lights the row under `point`, or none. Also called when the rows move under a resting pointer.
  func updateHover(atWindowPoint point: NSPoint) {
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

/// The selected (and hovered) row's shape (round 5). One rounded rect at exactly the row radius:
/// the fill, and an accent band down the whole left side, clipped by that same rounded shape so its
/// corners follow the row's. Never a separate floating bar. Increase Contrast adds an inset accent
/// border (CALayer borders are drawn inside the bounds along the same corner radius and curve).
final class RowSelectionView: NSView {
  enum State: Equatable { case none, hovered, selected }
  static let borderWidth: CGFloat = 1.25

  private(set) var state: State = .none
  /// The selected row is drawn the way Finder's active window draws it: the system's accent
  /// color under white text (`LibraryTheme.emphasizesSelection`).
  private(set) var isEmphasized = false
  var palette: StudyPalette?

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    applyStyle(animated: false)
  }

  required init?(coder: NSCoder) { nil }

  override func updateLayer() { applyStyle(animated: false) }

  func setState(_ newState: State, emphasized: Bool, animated: Bool) {
    guard newState != state || emphasized != isEmphasized else { return }
    state = newState
    isEmphasized = emphasized
    applyStyle(animated: animated)
  }

  /// The colours each state uses (also read by the contrast probe).
  static func fill(for state: State) -> NSColor {
    switch state {
    case .none: .clear
    case .hovered: LibraryPalette.hoverFill
    case .selected: LibraryPalette.selectedFill
    }
  }

  private func applyStyle(animated: Bool) {
    let selected = state == .selected
    CATransaction.begin()
    CATransaction.setDisableActions(!animated || OrbitMotion.reduceMotion)
    CATransaction.setAnimationDuration(state == .hovered ? 0.10 : 0.16)
    CATransaction.setAnimationTimingFunction(OrbitMotion.easeOut)
    effectiveAppearance.performAsCurrentDrawingAppearance {
      let fill = palette.map { state == .selected ? $0.selected : state == .hovered ? $0.hover : .clear } ?? Self.fill(for: state)
      layer?.backgroundColor = (selected && isEmphasized ? .selectedContentBackgroundColor : fill).cgColor
    }
    layer?.cornerRadius = LibraryTokens.radii.row
    layer?.cornerCurve = .continuous
    layer?.borderColor = LibraryPalette.accent.cgColor
    // The fill identifies the selection. Keep the outline for increased contrast.
    let showOutline = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    layer?.borderWidth = selected && showOutline ? Self.borderWidth : 0
    CATransaction.commit()
  }
}

/// What a feed row looks like once laid out, for probes.
struct LibraryRowLayout {
  let isImage: Bool
  /// The thumbnail or category tile, and whether the other one is hidden.
  let leading: NSRect
  let otherLeadingHidden: Bool
  let title: NSRect
  let meta: NSRect
  let time: NSRect
  let timeHidden: Bool
  let timeText: String
  /// The visible 14 pt mark, whether it is checked, and its opacity.
  let checkbox: NSRect
  let checked: Bool
  let checkboxStrength: CGFloat
  let selection: NSRect
  let bounds: NSRect
  let outlineWidth: CGFloat
}

/// Row geometry for one list: Clipboard, Clipboard in a narrow pane, and a shelf's detail.
struct FeedRowStyle: Equatable {
  var height: CGFloat = 59
  var art = NSSize(width: 47, height: 39)
  var gap: CGFloat = 11
  var showsDate = true
  var inShelf = false
  static let gutter: CGFloat = 14
  static let spacing: CGFloat = 2

  static func make(pane width: CGFloat, desk: CGFloat, inShelf: Bool) -> FeedRowStyle {
    var style = FeedRowStyle()
    if inShelf {
      style.height = 53
      style.art = NSSize(width: 42, height: 35)
      style.showsDate = false
      style.inShelf = true
    } else if desk <= 870 {
      style.height = 58
      style.art = NSSize(width: 34, height: 30)
      style.gap = 7
      style.showsDate = desk > 755
    }
    return style
  }
}

/// The VoiceOver stop for one Library feed clip: metadata label (no clip content), preview title
/// as value, Copy as press and More as a custom action. AppKit's own row element resolves its row
/// index again when used, so these actions cannot live on the reused cell view: a held element
/// would reach whichever clip later took that row. A new element is made on every configure,
/// and one held from before a reload, filter or reuse answers nothing and does nothing.
@MainActor
private final class FeedClipElement: NSAccessibilityElement {
  /// The clip and cell this element was made for. Custom actions keep a copy, not the element.
  private struct Binding: Sendable {
    let cell: MainThreadRef<FeedClipCellView>
    let target: ObjectIdentifier
    let itemID: ItemID

    /// `body` on the cell, only on the main thread and while the element is still its current one.
    func whenCurrent<T: Sendable>(_ fallback: T, _ body: @MainActor (FeedClipCellView) -> T) -> T {
      onMainThread(fallback) {
        guard let cell = cell.object, cell.isCurrent(target: target, itemID: itemID) else { return fallback }
        return body(cell)
      }
    }
  }

  let itemID: ItemID
  private let cell: MainThreadRef<FeedClipCellView>
  private let kind: String

  init(itemID: ItemID, kind: String, cell: FeedClipCellView) {
    self.itemID = itemID
    self.kind = kind
    self.cell = MainThreadRef(cell)
    super.init()
    setAccessibilityRole(.cell)
  }

  private nonisolated var binding: Binding {
    Binding(cell: cell, target: ObjectIdentifier(self), itemID: itemID)
  }

  override func accessibilityParent() -> Any? {
    let cell = cell
    return onMainThread(nil as FeedClipCellView?) { cell.object }
  }
  override func accessibilityFrame() -> NSRect {
    let cell = cell
    return onMainThread(.zero) {
      guard let cell = cell.object, let window = cell.window else { return .zero }
      return window.convertToScreen(cell.convert(cell.bounds, to: nil))
    }
  }
  override func accessibilityLabel() -> String? { binding.whenCurrent(nil) { $0.accessibilitySummary } }
  override func accessibilityValue() -> Any? {
    binding.whenCurrent(nil as String?) { $0.accessibilityContentValue }
  }
  override func isAccessibilitySelected() -> Bool { binding.whenCurrent(false) { $0.isSelectedRow } }
  override func accessibilityPerformPress() -> Bool { binding.whenCurrent(false) { $0.performCopy() } }
  override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
    guard onMainThread(false, { true }) else { return nil }
    let binding = binding
    return [
      NSAccessibilityCustomAction(name: "Copy \(kind)") { binding.whenCurrent(false) { $0.performCopy() } },
      NSAccessibilityCustomAction(name: "More actions for \(kind)") { binding.whenCurrent(false) { $0.performMore() } },
    ]
  }

  // Older AX clients ask through the attribute API; answer it the same way.
  override func accessibilityAttributeValue(_ attribute: NSAccessibility.Attribute) -> Any? {
    guard onMainThread(false, { true }) else { return nil }
    return switch attribute {
    case .role: accessibilityRole()?.rawValue
    case .description: accessibilityLabel()
    case .value: accessibilityValue()
    case .selected: isAccessibilitySelected()
    case .parent: accessibilityParent()
    case .enabled: true
    default: super.accessibilityAttributeValue(attribute)
    }
  }
  override func accessibilityActionNames() -> [NSAccessibility.Action] { onMainThread([]) { [.press] } }
  override func accessibilityPerformAction(_ action: NSAccessibility.Action) {
    if action == .press { _ = accessibilityPerformPress() }
  }
}

/// The VoiceOver checkbox of one feed clip, bound to that clip like `FeedClipElement`: one held from
/// before a reload answers nothing and checks nothing, so it can never add another clip to a bulk delete.
@MainActor
private final class FeedCheckElement: NSAccessibilityElement {
  let itemID: ItemID
  private let cell: MainThreadRef<FeedClipCellView>

  init(itemID: ItemID, kind: String, cell: FeedClipCellView) {
    self.itemID = itemID
    self.cell = MainThreadRef(cell)
    super.init()
    setAccessibilityRole(.checkBox)
  }

  private nonisolated func whenCurrent<T: Sendable>(_ fallback: T, _ body: @MainActor (FeedClipCellView) -> T) -> T {
    let cell = cell, target = ObjectIdentifier(self), id = itemID
    return onMainThread(fallback) {
      guard let cell = cell.object, cell.isCurrent(target: target, itemID: id) else { return fallback }
      return body(cell)
    }
  }

  override func accessibilityParent() -> Any? {
    let cell = cell
    return onMainThread(nil as FeedClipCellView?) { cell.object }
  }
  override func accessibilityFrame() -> NSRect {
    whenCurrent(.zero) { cell in
      cell.window?.convertToScreen(cell.checkbox.convert(cell.checkbox.bounds, to: nil)) ?? .zero
    }
  }
  override func accessibilityLabel() -> String? { whenCurrent(nil) { $0.checkbox.accessibilityLabel() } }
  override func accessibilityValue() -> Any? { whenCurrent(nil as Int?) { $0.checkbox.state == .on ? 1 : 0 } }
  override func accessibilityPerformPress() -> Bool { whenCurrent(false) { $0.performToggle() } }

  override func accessibilityAttributeValue(_ attribute: NSAccessibility.Attribute) -> Any? {
    guard onMainThread(false, { true }) else { return nil }
    return switch attribute {
    case .role: accessibilityRole()?.rawValue
    case .description: accessibilityLabel()
    case .value: accessibilityValue()
    case .parent: accessibilityParent()
    case .enabled: true
    default: super.accessibilityAttributeValue(attribute)
    }
  }
  override func accessibilityActionNames() -> [NSAccessibility.Action] { onMainThread([]) { [.press] } }
  override func accessibilityPerformAction(_ action: NSAccessibility.Action) {
    if action == .press { _ = accessibilityPerformPress() }
  }
}

private final class FeedClipCellView: NSTableCellView {
  private let rowHighlight = RowSelectionView()
  let checkbox = StudyCheckbox()
  private let tile = StudyTile(palette: .light)
  private let timeLabel = NSTextField(labelWithString: "")
  private let showsDocumentIcons = LibraryTheme.current.showsDocumentIcons
  private let thumbView = LibraryTheme.current.showsDocumentIcons
    ? CGImageLayerView(gravity: .resizeAspect)
    : CGImageLayerView(gravity: .resizeAspectFill, cornerRadius: 8, border: NSColor.white.withAlphaComponent(0.13))
  private let titleLabel = NSTextField(labelWithString: "")
  private let appIconView = CGImageLayerView(gravity: .resizeAspect, cornerRadius: 4)
  private let metaLineLabel = NSTextField(labelWithString: "")

  /// A laid-out row for probes; frames are in the cell's coordinates.
  var probeLayout: LibraryRowLayout {
    LibraryRowLayout(
      isImage: isImageItem, leading: (thumbView.isHidden ? tile : thumbView).frame,
      otherLeadingHidden: (thumbView.isHidden ? thumbView : tile).isHidden,
      title: titleLabel.frame, meta: metaLineLabel.frame, time: timeLabel.frame, timeHidden: timeLabel.isHidden,
      timeText: timeLabel.stringValue, checkbox: checkbox.convert(checkbox.box, to: self), checked: checkbox.state == .on,
      checkboxStrength: checkbox.strength, selection: rowHighlight.frame, bounds: bounds,
      outlineWidth: rowHighlight.layer?.borderWidth ?? 0
    )
  }

  var itemID: ItemID?
  var style = FeedRowStyle() { didSet { if style != oldValue { needsLayout = true } } }
  private var palette = StudyPalette.light
  private var isImageItem = false
  private var hasAppIcon = false
  fileprivate private(set) var isSelectedRow = false
  private var isHoveredRow = false
  private var titleText = ""
  private var metaText = ""
  fileprivate private(set) var accessibilitySummary = ""
  fileprivate private(set) var accessibilityContentValue = ""

  var onToggle: (() -> Void)?
  /// Copies the clip, then calls back if something was copied.
  var onCopy: ((@escaping @MainActor () -> Void) -> Void)?
  var onMoreMenu: ((NSView) -> Void)?

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    addSubview(rowHighlight)
    addSubview(tile)
    addSubview(thumbView)
    for label in [titleLabel, metaLineLabel, timeLabel] {
      label.usesSingleLineMode = true
      label.maximumNumberOfLines = 1
      label.lineBreakMode = .byTruncatingTail
      addSubview(label)
    }
    timeLabel.alignment = .right
    addSubview(appIconView)
    checkbox.run = { [weak self] in self?.onToggle?() }
    checkbox.setAccessibilityElement(false)
    addSubview(checkbox)
  }

  required init?(coder: NSCoder) { nil }

  // The clip's VoiceOver stop is `clipElement` (see `FeedClipElement`), then its checkbox. Neither the
  // cell nor the checkbox view is an element: both are reused, so a held one could reach another clip.
  override func isAccessibilityElement() -> Bool { false }
  override func accessibilityChildren() -> [Any]? {
    guard let clipElement, let checkElement else { return super.accessibilityChildren() }
    return [clipElement, checkElement]
  }

  private(set) var clipElement: FeedClipElement?
  private(set) var checkElement: FeedCheckElement?

  override func prepareForReuse() {
    super.prepareForReuse()
    clipElement = nil
    checkElement = nil
  }

  /// Whether `target` is one of this cell's current elements and the cell is still on screen with that clip.
  fileprivate func isCurrent(target: ObjectIdentifier, itemID id: ItemID) -> Bool {
    let current = [clipElement.map(ObjectIdentifier.init), checkElement.map(ObjectIdentifier.init)]
    return current.contains(target) && itemID == id && window != nil && superview != nil
  }

  fileprivate func performCopy() -> Bool {
    guard let onCopy else { return false }
    onCopy {}
    return true
  }

  fileprivate func performMore() -> Bool {
    guard let onMoreMenu else { return false }
    onMoreMenu(self)
    return true
  }

  fileprivate func performToggle() -> Bool {
    guard let onToggle else { return false }
    onToggle()
    return true
  }

  func configure(item: ItemSummary, appName: String?, appIcon: CGImage?, thumbnail: CGImage?,
                 selected: Bool, hovered: Bool, checked: Bool, palette: StudyPalette, style: FeedRowStyle) {
    itemID = item.id
    self.palette = palette
    self.style = style
    isImageItem = item.panel == .images
    isSelectedRow = selected
    isHoveredRow = hovered

    // One line: a multi-line clip shows its words joined, never a tall label that pushes the row.
    titleText = isImageItem ? item.title : Self.singleLineTitle(item.title)
    let category = LibraryCategory.classify(item)
    let app = appName.flatMap { $0.isEmpty ? nil : $0 }
    metaText = style.inShelf ? (isImageItem ? "Image" : category == .files ? "File" : app ?? category.displayName)
      : [app, app == category.displayName ? nil : category.displayName].compactMap { $0 }.joined(separator: " · ")
    let time = LibraryViewModel.timeColumnText(for: item.lastCopiedAt)
    Study.set(timeLabel, time, 11.5, 400, palette.muted, tabular: true)

    showThumbnail(thumbnail)
    thumbView.setHoveredZoom(false)
    hasAppIcon = appIcon != nil && !style.inShelf
    appIconView.isHidden = !hasAppIcon
    appIconView.setImage(hasAppIcon ? appIcon : nil)
    tile.palette = palette
    tile.kind = switch category {
    case .links: .link
    case .code: .code
    case .files: .file
    default: .text
    }
    tile.toolTip = category.displayName

    checkbox.palette = palette
    setChecked(checked)
    // Named by the clip's kind and time, never by its content.
    let kind = isImageItem ? "image clip" : "text clip"
    checkbox.setAccessibilityLabel("Select \(kind), copied \(time)")
    clipElement = FeedClipElement(itemID: item.id, kind: kind, cell: self)
    checkElement = FeedCheckElement(itemID: item.id, kind: kind, cell: self)
    let clipKind = isImageItem ? "Image clip" : "Text clip"
    accessibilitySummary = [clipKind, category.displayName, app ?? "", "copied \(time)", item.isPinned ? "pinned" : ""]
      .filter { !$0.isEmpty }.joined(separator: ", ")
    accessibilityContentValue = titleText
    applySelectionStyle(animated: false)
    needsLayout = true
  }

  func setChecked(_ checked: Bool) {
    checkbox.state = checked ? .on : .off
    checkbox.isProminent = isHoveredRow
  }

  /// Collapses whitespace runs to single spaces for a single-line row without allocating an
  /// intermediate `[Substring]` array on 1,000-character clip titles.
  private static func singleLineTitle(_ raw: String) -> String {
    var out = ""
    out.reserveCapacity(min(raw.utf8.count, 256))
    var inWhitespace = true
    var emitted = 0
    for ch in raw {
      if ch.isWhitespace {
        if !inWhitespace {
          out.append(" ")
          inWhitespace = true
          emitted += 1
          if emitted >= 256 { break }
        }
      } else {
        out.append(ch)
        inWhitespace = false
        emitted += 1
        if emitted >= 256 { break }
      }
    }
    if out.last == " " { out.removeLast() }
    return out
  }

  func updateThumbnail(_ image: CGImage?) { showThumbnail(image) }

  /// The thumbnail takes the leading column; until it has loaded, the category tile keeps it
  /// (or nothing does, where clips are shown as documents).
  private func showThumbnail(_ image: CGImage?) {
    thumbView.isHidden = image == nil
    tile.isHidden = image != nil || showsDocumentIcons
    if showsDocumentIcons { thumbView.setFittedImage(image, rounded: isImageItem) }
    else { thumbView.setImage(image, background: image == nil ? nil : palette.surface) }
  }

  func updateInteraction(selected: Bool, hovered: Bool) {
    isSelectedRow = selected
    isHoveredRow = hovered
    checkbox.isProminent = hovered
    applySelectionStyle(animated: true)
  }

  func clearResources() {
    thumbView.setImage(nil)
    appIconView.setImage(nil)
    onToggle = nil
    onCopy = nil
    onMoreMenu = nil
    clipElement = nil
    checkElement = nil
  }

  private func applySelectionStyle(animated: Bool) {
    let selected = isSelectedRow
    let emphasized = selected && LibraryTheme.current.emphasizesSelection && window?.isKeyWindow == true
    let onAccent = NSColor.alternateSelectedControlTextColor
    timeLabel.textColor = emphasized ? onAccent : selected ? palette.onSelected : palette.muted
    Study.set(titleLabel, titleText, style.inShelf ? 13.5 : 14, 560, emphasized ? onAccent : selected ? palette.accent : palette.ink)
    Study.set(metaLineLabel, metaText, 12, 400, emphasized ? onAccent : selected ? palette.onSelected : palette.muted)
    rowHighlight.palette = palette
    rowHighlight.setState(selected ? .selected : (isHoveredRow ? .hovered : .none), emphasized: emphasized, animated: animated)
  }

  override func layout() {
    super.layout()
    let h = style.height, left = FeedRowStyle.gutter, right = bounds.width - FeedRowStyle.gutter
    rowHighlight.frame = NSRect(x: left, y: 0, width: max(0, right - left), height: h)
    // The 14 pt box sits 6 pt inside the row; its click area is wider on every side.
    checkbox.frame = NSRect(x: left, y: ((h - 26) / 2).rounded(), width: 26, height: 26)
    let art = NSRect(x: left + 32, y: ((h - style.art.height) / 2).rounded(), width: style.art.width, height: style.art.height)
    thumbView.frame = art
    tile.frame = art

    let textX = art.maxX + style.gap, edge = right - 12
    let timeW = style.showsDate ? ceil(timeLabel.attributedStringValue.size().width) + 4 : 0
    timeLabel.isHidden = !style.showsDate
    Study.place(timeLabel, x: edge - timeW, midY: h / 2, width: timeW)
    let textW = max(40, edge - textX - (timeW > 0 ? timeW + style.gap : 0))
    let titleMid = h / 2 - (style.inShelf ? 9 : 10), metaMid = h / 2 + (style.inShelf ? 9.5 : 11)
    Study.place(titleLabel, x: textX - 2, midY: titleMid, width: textW + 2)
    let iconW: CGFloat = hasAppIcon ? 21 : 0
    if hasAppIcon { appIconView.frame = NSRect(x: textX, y: (metaMid - 7.5).rounded(), width: 15, height: 15) }
    Study.place(metaLineLabel, x: textX + iconW - 2, midY: metaMid, width: max(20, textW - iconW))
  }
}

private final class FeedLoadMoreCellView: NSTableCellView {
  private let button = OrbitPillButton(title: "Load More", fontSize: 12, textColor: LibraryPalette.subtleText, fill: LibraryPalette.cardElevated)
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
    button.setTitleText(loading ? "Loading…" : "Load More")
  }

  override func layout() {
    super.layout()
    let bw: CGFloat = 112
    let bh: CGFloat = 28
    let usable = bounds.width
    button.frame = NSRect(x: floor((usable - bw) / 2), y: floor((bounds.height - bh) / 2), width: bw, height: bh)
  }
}

// MARK: - Main Pure AppKit Library View Controller

private final class LibraryRootKeyView: NSView {
  var onCommandFind: (() -> Void)?
  var onCommandSettings: (() -> Void)?
  var onCommandUndo: (() -> Bool)?
  var onWindowChange: (() -> Void)?
  override var isFlipped: Bool { true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    onWindowChange?()
  }
  override var wantsUpdateLayer: Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    layer?.backgroundColor = LibraryTheme.current.windowFill.cgColor
  }

  required init?(coder: NSCoder) { nil }

  override func updateLayer() {
    layer?.backgroundColor = LibraryTheme.current.windowFill.cgColor
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    // Quick Look covers the page: no key goes to anything behind it.
    if let look = subviews.last(where: { $0 is QuickLookOverlay }) { return look.performKeyEquivalent(with: event) }
    if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command {
      let key = event.commandKey
      if key == "f" {
        onCommandFind?()
        return true
      }
      if key == "," {
        onCommandSettings?()
        return true
      }
      if key == "z", onCommandUndo?() == true {
        return true
      }
    }
    return super.performKeyEquivalent(with: event)
  }
}

@MainActor
final class OrbitLibraryViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
  var probeFeedTable: NSTableView? { feedTable }
  var probeCalendar: CalendarPage { calendarPage }
  var probeSessions: SessionsPage { sessions }
  var probeInspector: (count: String, canCopy: Bool, save: String, selectAll: String) {
    (selectedCount.isHidden ? "" : selectedCount.stringValue, copyPreviewBtn.isEnabled, primarySaveBtn.title, selectAllButton.title)
  }
  var probeCollections: CollectionsPage { collections }
  /// The details rows on screen, as label and value.
  var probeDetailRows: [(label: String, value: String)] { detailRowViews.filter { !$0.isHidden }.map(\.probeText) }
  var probeQuickLookOpen: Bool { quickLook != nil }
  func probeCheckbox(_ row: Int) -> StudyCheckbox? {
    (feedTable.view(atColumn: 0, row: row, makeIfNecessary: true) as? FeedClipCellView)?.checkbox
  }

  private enum FeedRow {
    case item(ItemSummary)
    case loadMore
  }

  private let model: LibraryViewModel
  private let theme = LibraryTheme.current

  // Root layers: ambient backdrop, sidebar rail, and the workspace (library or settings).
  private let backdrop: any LibraryBackdrop = LibraryTheme.current.makeBackdropView()
  private let workspace = FlippedLayerView()
  private let sidebarView = FlippedLayerView(fill: LibraryPalette.sidebar)
  private let sidebarDivider = FlippedLayerView(fill: LibraryPalette.border)

  // Sidebar
  private let brandMark = LogoBadge(frame: .zero)
  private let brandTitle = NSTextField(labelWithString: "Soltro")
  private let sidebarScroll = NSScrollView()
  private let sidebarDoc = FlippedLayerView()
  private let sidebarActivePill = SidebarActivePillView()
  private let categoryDisclosure = SidebarSectionButton(section: "Categories")
  private let appsDisclosure = SidebarSectionButton(section: "Apps")
  /// What a sidebar row opens. Its view lives as long as the row is listed.
  private enum SidebarItem: Hashable { case scope(LibraryScope), tool(WorkspaceTool), group(String), settings }
  private var sidebarViews: [SidebarItem: SidebarNavButton] = [:]
  /// The list's rows from top to bottom; Settings stands below it.
  private var sidebarOrder: [SidebarItem] = []
  private let workspaceHeading = NSTextField(labelWithString: ""), collectionsHeading = NSTextField(labelWithString: "")
  private lazy var addCollectionButton: StudyButton = {
    let add = StudyButton("", glyph: .plus, look: .plain, palette: study) { OrbitWorkspace.shared.editShelf(newCollection: true) }
    add.glyphSide = 15
    add.glyphColor = study.accent
    add.toolTip = "New collection"
    add.setAccessibilityLabel("New collection")
    return add
  }()
  private var lastSidebarWidth: CGFloat = 232
  private var lastLaidOutSize: NSSize = .zero
  private let sidebarFooterDivider = FlippedLayerView(fill: LibraryPalette.border)
  private let sidebarFooter = FlippedLayerView()
  private let sidebarPointer = PointerTracker()
  private weak var hoveredSidebarRow: SidebarNavButton?

  // The page beside the sidebar: one toolbar, then the section's own panes.
  /// One look for every section. Another theme or display option builds the views again.
  let study = StudyPalette.current()
  private let toolbar = StudyBox()
  private let toolbarLine = StudyGhostBox()
  private let toolbarTitle = NSTextField(labelWithString: "")
  private lazy var backButton = circle(.left, "Back to shelves") { [weak self] in self?.leaveShelf() }
  private lazy var appearanceButton = circle(.moon, "Dark appearance") { LibraryTheme.toggleAppearance() }
  private lazy var customizeButton = circle(.edit, "Customize shelf") { OrbitWorkspace.shared.editShelf(OrbitWorkspace.shared.data.current) }
  private lazy var toolbarAction = StudyButton("", palette: study) { [weak self] in self?.runToolbarAction() }

  // Clipboard and a shelf's detail share this pair of panes.
  private let libraryContainer = FlippedLayerView()
  private let headingLabel = NSTextField(labelWithString: "All Clips")
  private let statsLabel = NSTextField(labelWithString: "")
  private lazy var clearFiltersButton = StudyButton("Clear filters", palette: study) { [weak self] in self?.clearFilters() }
  // Four pages that are built when they are first needed: opening the history builds none of them.
  private var madeCollections: CollectionsPage?, madePinsQueue: PinsQueuePage?
  private var madeSessions: SessionsPage?, madeCalendar: CalendarPage?
  private var pageFrame = NSRect.zero, shelfTier = 2
  private var collections: CollectionsPage {
    if let page = madeCollections { return page }
    let page = CollectionsPage()
    madeCollections = page
    page.palette = study
    page.store = model.storeForIdleRelease
    page.onOpen = { [weak self] shelf, item in self?.openShelf(shelf, focusing: item) }
    page.onFloat = { shelf in OrbitWorkspace.shared.floatShelf?(shelf, NSEvent.mouseLocation) }
    page.onNotice = { [weak self] in self?.model.tell($0) }
    addPage(page)
    return page
  }
  private var pinsQueue: PinsQueuePage {
    if let page = madePinsQueue { return page }
    let page = PinsQueuePage()
    madePinsQueue = page
    page.palette = study
    page.model = model
    page.onBrowse = { [weak self] in self?.model.selectScope(.all) }
    page.onLook = { [weak self] item in self?.showQuickLook(item) }
    addPage(page)
    return page
  }
  private var sessions: SessionsPage {
    if let page = madeSessions { return page }
    let page = SessionsPage()
    madeSessions = page
    page.palette = study
    page.onActivity = { [weak self] in self?.model.selectSection(.tool(.activity)) }
    page.onFilter = { [weak self] in self?.syncToolbar(); self?.layoutAll() }
    page.onSearch = { [weak self] _ in self?.syncToolbar() }
    addPage(page)
    return page
  }
  private var calendarPage: CalendarPage {
    if let page = madeCalendar { return page }
    let page = CalendarPage(inNotch: false)
    madeCalendar = page
    page.palette = study
    addPage(page)
    return page
  }
  private func addPage(_ page: NSView) {
    page.isHidden = true
    workspace.addSubview(page, positioned: .below, relativeTo: toolbar.superview === workspace ? toolbar : nil)
    placePages()
  }
  private func placePages() {
    madeCollections?.tier = shelfTier
    madeCollections?.frame = pageFrame
    madeSessions?.frame = pageFrame
    madePinsQueue?.frame = pageFrame
    madeCalendar?.frame = pageFrame.insetBy(dx: LibraryFrame.margin, dy: 0)
  }
  func openDay(_ day: Date) { calendarPage.selectedDate = day }
  private var browsingShelves = false
  private lazy var exportViewBtn: StudyButton = {
    let button = StudyButton("", glyph: .save, look: .square, palette: study) { [weak self] in self?.exportView() }
    button.glyphSide = 16
    button.toolTip = "Export the text clips in this view to one private .txt file"
    button.setAccessibilityLabel("Export text clips")
    return button
  }()

  private func exportView() {
    Task { [weak self] in
      if await self?.model.exportCurrentViewToSecureText() != nil { self?.exportViewBtn.confirm("", spoken: "Exported") }
    }
  }

  private func circle(_ glyph: StudyIcon, _ name: String, _ run: @escaping () -> Void) -> StudyButton {
    let button = StudyButton("", glyph: glyph, look: .circle, palette: study, run: run)
    button.glyphSide = 15
    button.toolTip = name
    button.setAccessibilityLabel(name)
    return button
  }
  private let bannerView = ToastView(fill: LibraryPalette.floatingPill, border: LibraryPalette.borderStrong, borderWidth: 1, cornerRadius: LibraryTokens.radii.control + 2)
  private let bannerIcon = NSImageView()
  private let bannerText = NSTextField(labelWithString: "")
  private let bannerRevealBtn = OrbitPillButton(title: "Reveal", fontSize: 11.5, weight: .semibold, textColor: LibraryPalette.accent, fill: .clear, hoverFill: LibraryPalette.accentFill, cornerRadius: LibraryTokens.radii.small, horizontalPadding: 8)
  private var isBannerVisible = false

  // Left: search + feed
  private let historyScopes: [LibraryScope] = [.all, .texts, .images, .pinned]
  private lazy var historyFilter = StudySegments(["All", "Text", "Images", "Pinned"], palette: study)
  private let shelfForms: [ClipForm?] = [nil, .image, .text, .file]
  private lazy var shelfFilter = StudySegments(["All", "Images", "Text", "Files"], palette: study, padding: 13)
  private let sortIcon = NSImageView()
  private lazy var sortMenu = StudyPopUp(palette: study)
  private let footer = StudyBox()
  private let footerLine = StudyGhostBox()
  private lazy var selectAllButton = StudyButton("Select all", palette: study) { [weak self] in self?.model.toggleMarkAll() }
  private lazy var browseButton = StudyButton("Browse clipboard", palette: study) { [weak self] in self?.model.selectScope(.all) }
  private let footerHint = NSTextField(labelWithString: "")
  private let searchBox = FlippedLayerView(fill: nil, border: nil, borderWidth: 1, cornerRadius: 10)
  private let searchKey = StudyGhostBox(radius: 5)
  private let searchIcon = NSImageView()
  private let searchField = NSTextField()
  private let searchHintLabel = NSTextField(labelWithString: "⌘F")
  private let searchClearBtn = OrbitPillButton(title: "", symbol: "xmark.circle.fill", textColor: LibraryPalette.mutedText, fill: .clear, hoverFill: .clear, cornerRadius: LibraryTokens.radii.small, iconSize: 13, horizontalPadding: 0, deferSymbol: true)
  private var isSearchEditing = false
  private let feedBackdrop = FlippedLayerView()
  private let feedScroll = NSScrollView()
  private let feedTable = LibraryFeedTableView()
  private let feedEmptyView = FlippedLayerView()
  private let feedEmptyMark = OrbitBrandMarkView()
  private let feedEmptyTitle = NSTextField(labelWithString: "")
  private let feedEmptySubtitle = NSTextField(wrappingLabelWithString: "")
  private let feedEmptyClearBtn = OrbitPillButton(title: "Clear Search", fontSize: 12, textColor: LibraryPalette.primaryText, fill: LibraryPalette.cardElevated)

  // Right: preview card
  private let previewCard = FlippedLayerView()
  private let previewEdge = StudyGhostBox()
  private let mediaStage = StudyStage()
  /// The quiet sheet a text preview sits on; sized to the text like Finder sizes a preview.
  private let previewTextSheet = FlippedLayerView(cornerRadius: 8)
  private let previewTextScroll = NSScrollView()
  private let previewTextView = NSTextView(usingTextLayoutManager: false)
  private let previewImageView = ZoomableImageView()
  private var shownImageItemID: ItemID?
  private let previewSpinner = NSProgressIndicator()
  /// The spinner and the cold-feed "Loading…" notice start only after `OrbitMotion.durationQuick`,
  /// so a fast load never flashes either.
  private var spinnerDelayTask: Task<Void, Never>?
  private var coldLoadingTask: Task<Void, Never>?
  private var coldLoadingShown = false
  /// Rows already shown (or deliberately not staggered). Only rows outside it stagger in.
  private var staggerSeen: Set<ItemID> = []
  private var previewSpinnerRunning = false
  // Details (Finder column-view style): name, kind line, Information rows, quiet actions.
  private let previewDetails = FlippedLayerView()
  private let detailsDivider = FlippedLayerView(fill: LibraryPalette.border)
  private let detailsNameLabel = NSTextField(labelWithString: "")
  /// The source app's icon, or the category's when there is none. Pressing it shows the category.
  private let detailsBadge = CategoryBadgeView()
  private let detailsKindLabel = NSTextField(labelWithString: "")
  private let detailsHeading = NSTextField(labelWithString: "Information")
  private lazy var detailsMoreBtn: StudyButton = {
    let button = StudyButton("Show More", look: .link, palette: study) { [weak self] in
      guard let self else { return }
      self.detailsExpanded.toggle()
      self.syncPreviewPane()
      self.detailsRowsScroll.contentView.scroll(to: NSPoint(x: 0, y: self.detailsExpanded ? self.detailsRowsDoc.frame.height : 0))
    }
    button.fontWeight = 530
    button.padding = 4
    return button
  }()
  private let detailsCard = StudyGhostBox(radius: 11)
  private let detailsRowsScroll = NSScrollView()
  private let detailsRowsDoc = FlippedLayerView()
  private var detailRowViews: [PreviewDetailRowView] = []
  private var detailsExpanded = false
  private var detailsRowCount = 0
  private var detailRowHeight: CGFloat { model.tool == .shelves ? 31 : 25 }
  private static let collapsedDetailRows = 4
  /// Collapsed rows for the shown clip: four, plus Where / Source URL when it has one.
  private var collapsedRowLimit = 4
  private lazy var copyPreviewBtn: StudyButton = StudyButton("Copy", glyph: .copy, look: .copy, palette: study) { [weak self] in self?.copyPicked() }
  private lazy var primarySaveBtn: StudyButton = StudyButton("Save", glyph: .save, palette: study) { [weak self] in self?.savePicked() }
  private func copyPicked() { model.copyPicked { [weak self] in self?.copyPreviewBtn.confirm("Copied") } }
  private func savePicked() {
    Task { [weak self] in
      if await self?.model.savePicked() != nil { self?.primarySaveBtn.confirm("Saved") }
    }
  }
  private lazy var saveAsBtn = StudyButton("Save As…", palette: study) { [weak self] in
    guard let self else { return }
    Task { await self.model.savePicked(choosing: true) }
  }
  private lazy var pinButton = square(.pin, "Pin") { [weak self] in
    guard let self, let item = self.model.selectedItem else { return }
    self.model.togglePin(item)
  }
  private lazy var queueButton = square(.stack, "Add to queue") { [weak self] in
    guard let self else { return }
    if self.model.marks.count > 1 { return self.model.queuePicked() }
    if self.model.refusesChangedSelection() { return }
    guard let id = self.model.selectedItem?.id.rawValue else { return }
    OrbitWorkspace.shared.editQueue { queue in
      if queue.contains(id) { queue.removeAll { $0 == id } } else { queue.append(id) }
    }
    self.syncInspectorTools()
  }
  private lazy var lookButton = square(.expand, "Quick Look (Space)") { [weak self] in self?.showQuickLook() }
  private let actionRule = StudyGhostBox()
  private let selectedCount = NSTextField(labelWithString: "")
  private lazy var shelfMenu = StudyPopUp(palette: study)
  private var targetShelf: UUID?
  /// The shelf the menu shows and Add uses: the one picked while it still exists, else the open one, else the first.
  private var resolvedTargetShelf: UUID? {
    let data = OrbitWorkspace.shared.data
    return [targetShelf, data.current?.id].compactMap { $0 }.first { id in data.shelves.contains { $0.id == id } } ?? data.shelves.first?.id
  }
  private lazy var addToShelfBtn = StudyButton("Add to shelf", palette: study) { [weak self] in
    guard let self, let id = self.resolvedTargetShelf else { return }
    self.model.addPicked(to: id)
  }
  private lazy var showInClipboardBtn = StudyButton("Show in Clipboard", look: .plain, palette: study) { [weak self] in
    self?.model.showInClipboard()
  }
  private lazy var removeFromShelfBtn = StudyButton("Remove from shelf", look: .danger, palette: study) { [weak self] in
    self?.model.removePickedFromShelf()
  }
  private var quickLook: QuickLookOverlay?

  private func square(_ glyph: StudyIcon, _ name: String, _ run: @escaping () -> Void) -> StudyButton {
    let button = StudyButton("", glyph: glyph, look: .square, palette: study, run: run)
    button.glyphSide = 16
    button.toolTip = name
    button.setAccessibilityLabel(name)
    return button
  }

  /// The save folder for what Save would write, fixed at the top of the pane.
  private let pathBar = FlippedLayerView()
  private let folderIcon = NSImageView()
  private let folderPathLabel = NSTextField(labelWithString: "")
  private lazy var folderChangeBtn = StudyButton("Change", palette: study) { [weak self] in
    guard let self else { return }
    _ = self.model.chooseFolder(isImages: self.model.savesToImageFolder)
  }
  private lazy var folderRevealBtn = StudyButton("Reveal", palette: study) { [weak self] in
    guard let self else { return }
    self.model.revealInFinder(self.model.saveFolder)
  }

  // Empty preview
  private let previewEmptyView = FlippedLayerView()
  private let previewEmptyMark = OrbitBrandMarkView()
  private let previewEmptyTitle = NSTextField(labelWithString: "Nothing selected")
  private let previewEmptySubtitle = NSTextField(wrappingLabelWithString: "Hover or select a clip to see all of it here.")

  // Embedded Settings child VC (created lazily on demand, torn down on close)
  private var settingsVC: OrbitSettingsViewController?
  var previewTextScrollView: NSScrollView { previewTextScroll }
  var feedScrollFrame: NSRect { feedScroll.frame }
  var previewCardFrame: NSRect { previewCard.frame }
  /// The header's card (nil where the design has none), its text and button, and the cards below.
  struct HeaderLayout {
    let plate: NSRect?
    let heading, stats, button, search, preview: NSRect
  }
  var headerLayout: HeaderLayout {
    HeaderLayout(plate: nil, heading: headingLabel.frame,
                 stats: statsLabel.frame, button: exportViewBtn.frame, search: searchBox.frame, preview: previewCard.frame)
  }
  var previewGeometry: (content: NSRect, details: NSRect, textWidth: CGFloat, textScrollWidth: CGFloat) {
    let content = previewImageView.isHidden ? previewTextSheet.frame : previewImageView.frame
    return (content, previewDetails.frame, previewTextView.frame.width, previewTextScroll.contentSize.width)
  }
  var previewPathBarGeometry: (bar: NSRect, parts: [NSRect], actionsMaxY: CGFloat) {
    let parts = [folderIcon, folderPathLabel, folderRevealBtn, folderChangeBtn].map { pathBar.convert($0.frame, to: previewCard) }
    let actionsMaxY = [copyPreviewBtn, primarySaveBtn, saveAsBtn].map(\.frame.maxY).max() ?? 0
    return (pathBar.isHidden ? .zero : pathBar.frame, parts, actionsMaxY)
  }
  /// The path bar's visible boxes in the preview card's coordinates (round 7): the icon's glyph
  /// (the symbol's alignment rect where the image view draws it) and the path text's cap-height
  /// band above the baseline AppKit reports for the label. Probes compare their centres.
  var previewPathBarGlyphs: (icon: NSRect, text: NSRect) {
    var icon = NSRect.zero
    if let image = folderIcon.image {
      let b = folderIcon.bounds
      let origin = NSPoint(x: b.midX - image.size.width / 2, y: b.midY - image.size.height / 2)
      var glyph = image.alignmentRect.offsetBy(dx: origin.x, dy: origin.y)
      if folderIcon.isFlipped { glyph.origin.y = b.height - glyph.maxY }
      icon = folderIcon.convert(glyph, to: previewCard)
    }
    let label = folderPathLabel
    let capHeight = label.font?.capHeight ?? 0
    let baseline = label.frame.minY + label.firstBaselineOffsetFromTop
    let width = min(label.frame.width, ceil(label.attributedStringValue.size().width))
    let text = pathBar.convert(NSRect(x: label.frame.minX, y: baseline - capHeight, width: width, height: capHeight), to: previewCard)
    return (icon, text)
  }
  /// The details header (round 6): the title, the app + category badge and Show More, in the
  /// preview card's coordinates.
  /// The picture's size on screen and as decoded, in pixels (probes: a sharp preview at 2x).
  var probePreviewPixels: (shown: CGSize, decoded: CGSize)? {
    guard let image = model.selectedImagePreview, !previewImageView.isHidden else { return nil }
    let scale = view.window?.backingScaleFactor ?? 2
    return (CGSize(width: previewImageView.frame.width * scale, height: previewImageView.frame.height * scale), CGSize(width: image.width, height: image.height))
  }

  var probeInspectorParts: [(name: String, frame: NSRect)] {
    let parts: [(String, NSView)] = [
      ("path bar", pathBar), ("stage", mediaStage), ("name", detailsNameLabel), ("kind", detailsKindLabel), ("badge", detailsBadge),
      ("Information", detailsHeading), ("Show More", detailsMoreBtn), ("rows", detailsRowsScroll), ("shelf menu", shelfMenu), ("Add to shelf", addToShelfBtn),
      ("pin", pinButton), ("queue", queueButton), ("look", lookButton), ("Copy", copyPreviewBtn), ("Save", primarySaveBtn), ("Save As", saveAsBtn)]
    return parts.filter { !$0.1.isHiddenOrHasHiddenAncestor }.map { ($0.0, $0.1.convert($0.1.bounds, to: previewCard)) }
  }
  var previewHeaderGeometry: (title: NSRect, badge: NSRect, more: NSRect) {
    let convert = { (v: NSView) in self.previewDetails.convert(v.frame, to: self.previewCard) }
    return (convert(detailsNameLabel), detailsBadge.isHidden ? .zero : convert(detailsBadge), convert(detailsMoreBtn))
  }
  func probeHoverRow(_ row: Int?) { handleFeedHover(row) }
  /// Probes: the pointer at the middle of a feed row (window coordinates), or nil.
  func probePointer(atRow row: Int?, dx: CGFloat = 0) {
    guard let row else { probePointer = nil; return }
    let rect = feedTable.rect(ofRow: row)
    probePointer = feedTable.convert(NSPoint(x: rect.midX + dx, y: rect.midY), to: nil)
  }
  func probeMovePointer(dx: CGFloat, dy: CGFloat) {
    guard let p = probePointer else { return }
    probePointer = CGPoint(x: p.x + dx, y: p.y + dy)
  }
  func probeReloadFeed() { rebuildFeedRows() }
  var probePreviewEdge: CGPoint { CGPoint(x: previewCardInWindow.minX, y: previewCardInWindow.midY) }
  var probeSidebarScroll: NSScrollView { sidebarScroll }
  var probeSidebarRows: [(title: String, frame: NSRect, hovered: Bool, selected: Bool)] {
    (sidebarOrder + [.settings]).compactMap { sidebarViews[$0] }.map {
      ($0.titleText, $0.convert($0.visibleRect.intersection($0.bounds), to: nil), $0.showsHoverFill, $0.isAccessibilitySelected())
    }
  }
  func probeRowLayout(_ row: Int) -> LibraryRowLayout? {
    feedTable.layoutSubtreeIfNeeded()
    guard let cell = feedTable.view(atColumn: 0, row: row, makeIfNecessary: true) as? FeedClipCellView else { return nil }
    cell.layoutSubtreeIfNeeded()
    return cell.probeLayout
  }
  func probeRowIsStaggering(_ row: Int) -> Bool {
    feedTable.view(atColumn: 0, row: row, makeIfNecessary: false)?.layer?.animation(forKey: "orbit.enter.opacity") != nil
  }
  func probeScrollFeed(toRow row: Int) {
    feedTable.scrollRowToVisible(row)
    feedScroll.layoutSubtreeIfNeeded()
  }
  /// nil while no toast is showing.
  var probeToastBodyTakesClicks: Bool? {
    guard !bannerView.isHidden, let host = bannerView.superview else { return nil }
    let center = NSPoint(x: bannerView.frame.midX, y: bannerView.frame.midY)
    return bannerView.hitTest(center) != nil && host.hitTest(center) === bannerView
  }
  var probeToastActionButton: NSView? {
    guard !bannerView.isHidden, !bannerRevealBtn.isHidden else { return nil }
    return bannerRevealBtn
  }
  var probeToastText: String? {
    guard !bannerView.isHidden else { return nil }
    return bannerText.stringValue
  }
  func probeRow(of id: ItemID) -> Int? {
    feedRows.firstIndex { if case .item(let item) = $0 { return item.id == id } else { return false } }
  }

  private var rowStyle = FeedRowStyle()
  private var feedRows: [FeedRow] = []
  private var hoveredRowIndex: Int?
  private var dropsThumbnailLoads = false
  private var lastPreviewItemID: ItemID?
  private var lastPreviewFromHover = false
  private var textStyleKey: [Bool] = []
  private var liveCounts: [Int] = []
  /// A click or key chose the previewed clip: hover leaves it alone until the pointer leaves the
  /// feed and comes back.
  private var selectionLockedByClick = false
  /// The pointer's last sample in the feed (window coordinates), for `HoverAim`.
  private var aimSample: (point: CGPoint, time: ContinuousClock.Instant)?
  /// Probes only: stands in for the real pointer.
  var probePointer: CGPoint?
  private var hoverIntentTask: Task<Void, Never>?
  /// The feed was reloaded under a resting pointer: that re-arms hover, but is not a pointer move,
  /// so it never ends a click lock.
  private var isRefreshingHoverAfterReload = false
  /// The clip whose rest timer was running when a reload began. The pointer was already resting on
  /// it, so the reload's re-hover must re-arm that timer instead of being treated as a new arrival.
  private var hoverRestingItemAtReload: ItemID?
  private var windowObservers: [NSObjectProtocol] = []
  private weak var observedWindow: NSWindow?

  private let initialSize: NSSize

  init(model: LibraryViewModel, initialSize: NSSize = LibraryWindow.defaultWindowSize()) {
    self.model = model
    self.initialSize = initialSize
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { nil }

  override func loadView() {
    let root = LibraryRootKeyView(frame: NSRect(origin: .zero, size: initialSize))
    root.onCommandFind = { [weak self] in
      guard let self else { return }
      guard !self.searchBox.isHidden else { return }
      self.view.window?.makeFirstResponder(self.searchField)
    }
    root.onCommandSettings = { [weak self] in
      self?.model.openSettingsSection()
    }
    root.onCommandUndo = { [weak self] in
      guard let self else { return false }
      if let editor = self.view.window?.firstResponder as? NSTextView,
         editor.isFieldEditor,
         editor.undoManager?.canUndo == true {
        return false
      }
      // A deleted clip goes first: its Undo ends after a few seconds, and the queue's stays.
      if self.model.canUndoDelete { return self.model.undoPendingDelete() }
      guard self.model.tool == .queue, OrbitWorkspace.shared.canUndoQueue else { return false }
      OrbitWorkspace.shared.undoQueueEdit()
      return true
    }
    root.onWindowChange = { [weak self] in self?.observeWindowActivity() }
    view = root

    root.addSubview(backdrop)
    root.addSubview(workspace)
    root.addSubview(sidebarView)
    root.addSubview(sidebarDivider)

    setupSidebar()
    setupLibraryWorkspace()
    workspace.addSubview(toolbar)
    workspace.addSubview(bannerView)
    OrbitWorkspace.shared.onLibraryChange = { [weak self] activity in self?.workspaceChanged(activity: activity) }

    model.onChange = { [weak self] kind in
      self?.handleModelChange(kind)
    }
    model.onRemoved = { [weak self] ids in self?.madeCollections?.drop(Set(ids.map(\.rawValue))) }
    // Another section has its folders built again on the way back.
    model.onMayHaveLost = { [weak self] in if self?.model.tool == .shelves { self?.madeCollections?.askLost() } }
    model.onUndoAnnouncement = { [weak self] notice in
      guard let self else { return }
      NSAccessibility.post(element: self.view, notification: .announcementRequested, userInfo: [
        .announcement: notice,
        .priority: NSAccessibilityPriorityLevel.medium.rawValue,
      ])
    }

    syncAll()
  }

  // MARK: Backdrop activity (paused when hidden, occluded, minimized, or the app is inactive)

  private func observeWindowActivity() {
    let center = NotificationCenter.default
    windowObservers.forEach { center.removeObserver($0) }
    windowObservers.removeAll()
    observedWindow = view.window
    guard let window = view.window else {
      backdrop.setActive(false)
      return
    }
    let names: [(Notification.Name, AnyObject?)] = [
      (NSWindow.didChangeOcclusionStateNotification, window),
      (NSWindow.didMiniaturizeNotification, window),
      (NSWindow.didDeminiaturizeNotification, window),
      (NSApplication.didBecomeActiveNotification, NSApp),
      (NSApplication.didResignActiveNotification, NSApp),
    ]
    for (name, object) in names {
      windowObservers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.updateBackdropActivity() }
      })
    }
    // AppKit resets every scroll view to the system style when "Show scroll bars" changes; keep
    // ours overlay so a legacy scroller never takes width from the feed or the preview text.
    windowObservers.append(center.addObserver(forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        LibraryTokens.styleOverlayScroller(self.feedScroll)
        LibraryTokens.styleOverlayScroller(self.previewTextScroll)
        LibraryTokens.styleOverlayScroller(self.detailsRowsScroll)
      }
    })
    // Sidebar hover: rows move under a resting pointer on scroll, and only a key window tracks it.
    windowObservers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: sidebarScroll.contentView, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.refreshSidebarHover() }
    })
    windowObservers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: feedScroll.contentView, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.staggerNewlyVisibleRows()
        // Rows that a key or a reload moved only light up: the choice stays with the key.
        self?.refreshFeedHover(quietly: NSApp.currentEvent?.type != .scrollWheel)
      }
    })
    windowObservers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.refreshSidebarHover()
        self?.refreshFeedHover(quietly: true)
        self?.refreshFeedSelectionHighlights()
      }
    })
    windowObservers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.updateSidebarHover(atWindowPoint: nil)
        self?.refreshFeedHover(quietly: true)
        self?.refreshFeedSelectionHighlights()
      }
    })
    updateBackdropActivity()
  }

  /// Bench-only override so backdrop cost can be measured without activating the app.
  private var benchBackdropOverride: Bool?

  func benchForceBackdrop(_ on: Bool?) {
    benchBackdropOverride = on
    updateBackdropActivity()
  }

  private func updateBackdropActivity() {
    if let benchBackdropOverride {
      backdrop.setActive(benchBackdropOverride)
      return
    }
    guard let window = view.window else {
      backdrop.setActive(false)
      return
    }
    let visible = window.isVisible && window.occlusionState.contains(.visible) && !window.isMiniaturized
    // Reduce Motion is the backdrop's own concern: it observes the setting live. Folding it in
    // here left the backdrop paused after Reduce Motion was turned off until the next focus change.
    backdrop.setActive(visible && NSApp.isActive)
  }

  // MARK: Setup

  private func setupSidebar() {
    sidebarView.addSubview(brandMark)
    sidebarView.addSubview(brandTitle)

    // No scroller at all in the sidebar; trackpad and wheel scrolling still work.
    sidebarScroll.drawsBackground = false
    sidebarScroll.hasVerticalScroller = false
    sidebarScroll.hasHorizontalScroller = false
    sidebarScroll.borderType = .noBorder
    sidebarScroll.verticalScrollElasticity = .allowed
    sidebarScroll.documentView = sidebarDoc
    sidebarView.addSubview(sidebarScroll)

    sidebarView.addSubview(sidebarFooterDivider)
    sidebarView.addSubview(sidebarFooter)
    sidebarActivePill.palette = study
    sidebarDoc.addSubview(sidebarActivePill)
    for (label, text) in [(workspaceHeading, "Workspace"), (collectionsHeading, "Collections")] {
      Study.set(label, text, 12, 600, study.sideDim)
      sidebarDoc.addSubview(label)
    }
    sidebarDoc.addSubview(addCollectionButton)
    for header in [categoryDisclosure, appsDisclosure] {
      header.palette = study
      header.onSetExpanded = { [weak self, weak header] expanded in
        guard let self, let header else { return }
        self.model.settings.setLibrarySectionCollapsed(!expanded, section: header.section)
        if !expanded { self.view.window?.makeFirstResponder(header) }
        if expanded { self.model.loadStats() }
        self.syncSidebar(animatedSections: true)
      }
    }

    // One tracking area for the whole sidebar, never replaced, so no row can miss its exit.
    sidebarPointer.onPointer = { [weak self] point in self?.updateSidebarHover(atWindowPoint: point) }
    sidebarView.addTrackingArea(NSTrackingArea(
      rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
      owner: sidebarPointer, userInfo: nil
    ))
    sidebarScroll.contentView.postsBoundsChangedNotifications = true
    feedScroll.contentView.postsBoundsChangedNotifications = true
  }

  // MARK: Sidebar hover

  /// Highlights the sidebar row at `point`, and only that one.
  private func updateSidebarHover(atWindowPoint point: NSPoint?, animated: Bool = true) {
    let row = point.flatMap { point in
      sidebarViews.values.first {
        // `visibleRect` leaves out what is scrolled away, but reaches past the row's own bounds.
        $0.visibleRect.intersection($0.bounds).contains($0.convert(point, from: nil))
      }
    }
    guard row !== hoveredSidebarRow else { return }
    hoveredSidebarRow?.setHovered(false, animated: animated)
    row?.setHovered(true, animated: animated)
    hoveredSidebarRow = row
  }

  /// The rows moved or were replaced under a pointer that may be resting on them.
  private func refreshSidebarHover() {
    let tracking = probePointer != nil || view.window?.isKeyWindow == true
    updateSidebarHover(atWindowPoint: tracking ? pointerInWindow() : nil, animated: false)
  }



  /// The list's rows moved under a resting pointer, or it left while no event said so.
  private func refreshFeedHover(quietly: Bool) {
    guard let point = pointerInWindow() else { return }
    let was = isRefreshingHoverAfterReload
    isRefreshingHoverAfterReload = was || quietly
    feedTable.updateHover(atWindowPoint: point)
    isRefreshingHoverAfterReload = was
  }

  private func setupLibraryWorkspace() {
    workspace.addSubview(libraryContainer)
    for v in [backButton, searchBox, toolbarTitle, appearanceButton, customizeButton, toolbarAction, toolbarLine] as [NSView] {
      toolbar.addSubview(v)
    }
    headingLabel.usesSingleLineMode = true
    headingLabel.lineBreakMode = .byTruncatingTail
    statsLabel.usesSingleLineMode = true
    statsLabel.lineBreakMode = .byTruncatingTail
    historyFilter.setAccessibilityLabel("Clipboard filter")
    historyFilter.onPick = { [weak self] i in
      guard let self else { return }
      self.model.selectScope(self.historyScopes[i])
    }
    shelfFilter.setAccessibilityLabel("Shelf filter")
    shelfFilter.onPick = { [weak self] i in
      guard let self else { return }
      self.model.shelfForm = self.shelfForms[i]
    }
    sortIcon.image = StudyIcon.sort.image(15)
    sortMenu.showsFill = false
    sortMenu.fontSize = 12
    sortMenu.setAccessibilityLabel("Sort clips by")
    sortMenu.setChoices(ClipOrder.allCases.map(\.rawValue), selected: ClipOrder.allCases.firstIndex(of: model.clipOrder) ?? 0)
    sortMenu.onPick = { [weak self] i in
      self?.model.clipOrder = ClipOrder.allCases[i]
      self?.layoutAll()
    }
    for v in [headingLabel, statsLabel, clearFiltersButton, exportViewBtn, historyFilter, shelfFilter, sortIcon, sortMenu] as [NSView] {
      libraryContainer.addSubview(v)
    }
    for v in [footerLine, selectAllButton, footerHint, browseButton] as [NSView] { footer.addSubview(v) }

    // Search: one quiet field, focus shown by an accent ring.
    searchIcon.image = StudyIcon.search.image(16)
    searchIcon.imageScaling = .scaleNone
    searchField.isBordered = false
    searchField.drawsBackground = false
    searchField.focusRingType = .none
    searchField.font = .study(13)
    searchField.delegate = self
    searchHintLabel.alignment = .center
    searchClearBtn.toolTip = "Clear search"
    searchClearBtn.isHidden = true
    searchClearBtn.onPress = { [weak self] in self?.clearSearch() }
    searchBox.layer?.shadowOffset = .zero
    searchBox.layer?.shadowRadius = 0
    searchBox.layer?.shadowOpacity = 0
    searchBox.addSubview(searchKey)
    searchBox.addSubview(searchIcon)
    searchBox.addSubview(searchField)
    searchBox.addSubview(searchHintLabel)
    searchBox.addSubview(searchClearBtn)
    // Feed table
    let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("feed"))
    col.resizingMask = .autoresizingMask
    feedTable.addTableColumn(col)
    feedTable.headerView = nil
    feedTable.backgroundColor = .clear
    feedTable.style = .plain
    feedTable.selectionHighlightStyle = .none
    feedTable.intercellSpacing = .zero
    feedTable.focusRingType = .none
    feedTable.setAccessibilityLabel("Clips")
    for isLocal in [true, false] { feedTable.setDraggingSourceOperationMask(.copy, forLocal: isLocal) }
    feedTable.dataSource = self
    feedTable.delegate = self
    feedTable.target = self
    feedTable.action = #selector(clickedFeedRow)
    feedTable.onHoverRow = { [weak self] row in self?.handleFeedHover(row) }
    feedTable.onContextMenuForRow = { [weak self] row in self?.contextMenu(forRow: row) }
    feedTable.onArrowStep = { [weak self] delta in self?.stepSelectionByKeyboard(delta) }
    feedTable.onCopySelected = { [weak self] in
      self?.model.copyPickedByKey()
    }
    feedTable.onDeleteSelected = { [weak self] in self?.model.deletePickedByKey() }
    feedTable.onQuickLook = { [weak self] in self?.showQuickLook() }
    feedTable.onMarkAll = { [weak self] in self?.model.toggleMarkAll() }
    feedTable.onShowMenu = { [weak self] in
      guard let self, let id = self.model.selectedID, let row = self.probeRow(of: id) else { return }
      self.feedTable.scrollRowToVisible(row)
      let cell = self.feedTable.view(atColumn: 0, row: row, makeIfNecessary: true) as? FeedClipCellView
      if let cell { cell.onMoreMenu?(cell) }
    }
    feedTable.onToggleMark = { [weak self] in self?.model.toggleMarkByKey() }

    libraryContainer.addSubview(feedBackdrop)
    feedScroll.drawsBackground = false
    feedScroll.hasVerticalScroller = true
    feedScroll.hasHorizontalScroller = false
    feedScroll.autohidesScrollers = true
    feedScroll.borderType = .noBorder
    feedScroll.documentView = feedTable
    feedScroll.automaticallyAdjustsContentInsets = false
    feedScroll.contentInsets = NSEdgeInsets(top: 3, left: 0, bottom: 12, right: 0)
    LibraryTokens.styleOverlayScroller(feedScroll)
    feedBackdrop.addSubview(feedScroll)
    libraryContainer.addSubview(footer)

    feedEmptyView.isHidden = true
    feedEmptyMark.alphaValue = 0.45
    feedEmptyTitle.font = .systemFont(ofSize: LibraryTokens.type.body + 1, weight: .semibold)
    feedEmptyTitle.textColor = LibraryPalette.primaryText
    feedEmptyTitle.alignment = .center
    feedEmptyTitle.lineBreakMode = .byTruncatingMiddle
    feedEmptySubtitle.font = .systemFont(ofSize: LibraryTokens.type.body - 0.5)
    feedEmptySubtitle.textColor = LibraryPalette.subtleText
    feedEmptySubtitle.alignment = .center
    feedEmptyClearBtn.onPress = { [weak self] in self?.clearSearch() }
    feedEmptyView.addSubview(feedEmptyMark)
    feedEmptyView.addSubview(feedEmptyTitle)
    feedEmptyView.addSubview(feedEmptySubtitle)
    feedEmptyView.addSubview(feedEmptyClearBtn)
    libraryContainer.addSubview(feedEmptyView)

    // Preview card
    libraryContainer.addSubview(previewCard)
    // Plain TextKit 1 contiguous layout + a non-auto-hiding (overlay) scroller prevents the
    // scroller-width oscillation loop (issue 220) when previewing long wrapping text. Overlay
    // scrollers take no width, and the 20 pt text inset keeps the knob off the text.
    previewTextScroll.wantsLayer = true
    previewTextScroll.drawsBackground = false
    previewTextScroll.hasVerticalScroller = true
    previewTextScroll.hasHorizontalScroller = false
    previewTextScroll.autohidesScrollers = false
    previewTextScroll.borderType = .noBorder
    LibraryTokens.styleOverlayScroller(previewTextScroll)
    previewTextView.isEditable = false
    previewTextView.isSelectable = true
    previewTextView.drawsBackground = false
    previewTextView.isRichText = false
    previewTextView.textColor = LibraryPalette.primaryText
    previewTextView.insertionPointColor = LibraryPalette.accent
    previewTextView.selectedTextAttributes = [.backgroundColor: LibraryPalette.accent.withAlphaComponent(theme.isLight ? 0.22 : 0.30)]
    previewTextView.textContainerInset = NSSize(width: 20, height: 16)
    previewTextView.minSize = .zero
    previewTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    previewTextView.isVerticallyResizable = true
    previewTextView.isHorizontallyResizable = false
    previewTextView.autoresizingMask = [.width]
    previewTextView.textContainer?.widthTracksTextView = true
    previewTextView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
    previewTextView.layoutManager?.allowsNonContiguousLayout = false
    previewTextScroll.documentView = previewTextView
    mediaStage.onClick = { [weak self] in self?.showQuickLook() }
    previewCard.addSubview(mediaStage)
    previewCard.addSubview(pathBar)
    previewCard.addSubview(previewTextSheet)
    previewCard.addSubview(previewTextScroll)

    previewImageView.cornerRadius = LibraryTokens.radii.small
    previewImageView.showsAsSurface = true
    previewImageView.onNeedsResolution = { [weak self] pixels in
      guard let self else { return }
      // Zoom in: decode bigger (capped). Back to fit: decode smaller, which retires the big copy.
      self.model.decodeSelectedImage(maxPixelSize: pixels) { [weak self] id, image in
        guard let self, self.shownImageItemID == id else { return }
        self.previewImageView.setImage(image, pixelSize: self.model.selectedImagePixelSize)
      }
    }
    previewCard.addSubview(previewImageView)

    previewSpinner.style = .spinning
    previewSpinner.controlSize = .small
    previewSpinner.isDisplayedWhenStopped = false
    previewSpinner.setAccessibilityLabel("Loading preview")
    previewCard.addSubview(previewSpinner)

    previewCard.addSubview(detailsDivider)
    previewCard.addSubview(previewDetails)
    previewDetails.addSubview(detailsCard)
    for label in [detailsNameLabel, detailsKindLabel, detailsHeading] {
      label.usesSingleLineMode = true
      label.lineBreakMode = .byTruncatingTail
      previewDetails.addSubview(label)
    }
    detailsHeading.setAccessibilityRole(.staticText)
    previewDetails.addSubview(detailsBadge)
    previewDetails.addSubview(detailsMoreBtn)
    // Same issue-220 rules as the text preview: overlay scroller, never auto-hiding.
    detailsRowsScroll.drawsBackground = false
    detailsRowsScroll.hasVerticalScroller = true
    detailsRowsScroll.hasHorizontalScroller = false
    detailsRowsScroll.autohidesScrollers = false
    detailsRowsScroll.borderType = .noBorder
    LibraryTokens.styleOverlayScroller(detailsRowsScroll)
    detailsRowsScroll.documentView = detailsRowsDoc
    previewDetails.addSubview(detailsRowsScroll)

    shelfMenu.setAccessibilityLabel("Destination shelf")
    shelfMenu.onPick = { [weak self] i in
      let shelves = OrbitWorkspace.shared.data.shelves
      if shelves.indices.contains(i) { self?.targetShelf = shelves[i].id }
    }
    showInClipboardBtn.padding = 2
    removeFromShelfBtn.padding = 2
    for v in [shelfMenu, addToShelfBtn, showInClipboardBtn, removeFromShelfBtn] as [NSView] { previewDetails.addSubview(v) }
    copyPreviewBtn.fontSize = 13
    selectedCount.alignment = .center
    for v in [selectedCount, pinButton, queueButton, lookButton, actionRule, copyPreviewBtn, primarySaveBtn, saveAsBtn] as [NSView] {
      previewCard.addSubview(v)
    }

    folderIcon.image = StudyIcon.folder.image(16)
    folderIcon.imageScaling = .scaleNone
    folderPathLabel.usesSingleLineMode = true
    folderPathLabel.lineBreakMode = .byTruncatingMiddle
    folderChangeBtn.toolTip = "Choose the folder this kind of clip saves to"
    folderRevealBtn.toolTip = "Show the folder in Finder"
    for v in [folderIcon, folderPathLabel, folderRevealBtn, folderChangeBtn] as [NSView] { pathBar.addSubview(v) }
    previewCard.addSubview(previewEdge)

    previewEmptyMark.alphaValue = 0.45
    previewEmptyTitle.font = .systemFont(ofSize: LibraryTokens.type.body + 1, weight: .semibold)
    previewEmptyTitle.textColor = LibraryPalette.primaryText
    previewEmptyTitle.alignment = .center
    previewEmptySubtitle.font = .systemFont(ofSize: LibraryTokens.type.body - 0.5)
    previewEmptySubtitle.textColor = LibraryPalette.subtleText
    previewEmptySubtitle.alignment = .center
    previewEmptyView.addSubview(previewEmptyMark)
    previewEmptyView.addSubview(previewEmptyTitle)
    previewEmptyView.addSubview(previewEmptySubtitle)
    previewCard.addSubview(previewEmptyView)

    // Floating toast overlay (zero layout shift on the 50/50 split)
    bannerView.isHidden = true
    bannerView.layer?.shadowColor = NSColor.black.cgColor
    bannerView.layer?.shadowOpacity = theme.colors.shadowOpacity
    bannerView.layer?.shadowRadius = 10
    bannerView.layer?.shadowOffset = CGSize(width: 0, height: -2)
    bannerView.layer?.masksToBounds = false
    bannerIcon.imageScaling = .scaleProportionallyDown
    bannerText.font = .systemFont(ofSize: 12, weight: .medium)
    bannerText.textColor = LibraryPalette.primaryText
    bannerText.usesSingleLineMode = true
    bannerText.lineBreakMode = .byTruncatingTail
    bannerRevealBtn.onPress = { [weak self] in
      guard let action = self?.model.statusBanner?.action else { return }
      switch action {
      case .reveal(let url): self?.model.revealInFinder(url)
      case .undoDelete: self?.model.undoPendingDelete()
      }
    }
    bannerView.addSubview(bannerIcon)
    bannerView.addSubview(bannerText)
    bannerView.addSubview(bannerRevealBtn)
    bannerView.revealButton = bannerRevealBtn
    applyStudy()
  }

  /// Colours the parts, once: no section has colours of its own.
  private func applyStudy() {
    let p = study
    workspace.fillColor = p.page
    previewCard.fillColor = p.panel
    sidebarDivider.fillColor = p.sep
    searchBox.fillColor = p.surface
    previewTextSheet.fillColor = p.paper
    for box in [workspace, libraryContainer, previewCard, sidebarDivider, previewTextSheet] { box.applyLayerStyle() }
    for line in [toolbarLine, footerLine, previewEdge, actionRule] { line.fill = p.sep }
    searchKey.fill = p.paper
    searchKey.stroke = p.sep
    detailsCard.fill = p.paper
    detailsCard.stroke = p.sep
    detailsDivider.fillColor = p.sep
    detailsDivider.applyLayerStyle()
    sidebarFooterDivider.fillColor = p.sep
    sidebarFooterDivider.applyLayerStyle()
    for b in [backButton, appearanceButton, customizeButton, toolbarAction, clearFiltersButton, exportViewBtn, selectAllButton, browseButton,
              detailsMoreBtn, copyPreviewBtn, primarySaveBtn, saveAsBtn, pinButton, queueButton, lookButton, addToShelfBtn,
              showInClipboardBtn, removeFromShelfBtn, folderChangeBtn, folderRevealBtn] { b.palette = p }
    showInClipboardBtn.textColor = p.ink
    historyFilter.palette = p
    shelfFilter.palette = p
    sortMenu.palette = p
    shelfMenu.palette = p
    sortIcon.contentTintColor = p.muted
    searchIcon.contentTintColor = p.dim
    folderIcon.contentTintColor = p.dim
    searchField.textColor = p.ink
    Study.set(searchHintLabel, "⌘F", 12, 400, p.dim)
    Study.set(footerHint, "Space for Quick Look", 12, 400, p.muted)
    Study.set(toolbarTitle, "Soltro Library", 14, 600, p.ink)
    appearanceButton.glyph = p.isLight ? .moon : .sun
    appearanceButton.isEnabled = LibraryTheme.current.design.switchesLightAndDark
    appearanceButton.toolTip = !appearanceButton.isEnabled ? "Paper is always light" : p.isLight ? "Dark appearance" : "Light appearance"
    appearanceButton.setAccessibilityLabel(appearanceButton.toolTip)
    mediaStage.palette = p
    Study.set(brandTitle, "Soltro", 22, 670, p.ink, kern: -0.9)
    previewTextView.insertionPointColor = p.accent
    updateSearchChrome()
  }

  override func viewDidLayout() {
    super.viewDidLayout()
    guard view.bounds.size != lastLaidOutSize else { return }
    layoutAll()
  }

  // MARK: Toolbar and shelves

  private var searchesPage: Bool { browsingShelves }

  private func syncToolbar() {
    let history = model.activeSection == .library, detail = model.tool == .shelves && !browsingShelves
    let activity = model.tool == .activity, agents = model.tool == .agents
    backButton.isHidden = !detail
    customizeButton.isHidden = !detail
    let searches = history || detail || browsingShelves || activity
    searchBox.isHidden = !searches
    toolbarTitle.isHidden = searches
    toolbarAction.isHidden = !searches && !agents
    let name = history ? "Search clipboard" : detail ? "Search this shelf" : activity ? "Search activity" : "Search shelves and items"
    searchField.placeholderAttributedString = NSAttributedString(string: name, attributes: [
      .foregroundColor: study.muted, .font: NSFont.study(13), .kern: -0.16])
    searchField.setAccessibilityLabel(history ? "Search clips" : name)
    let wanted = browsingShelves ? collections.query : activity ? sessions.query : model.query
    if searchField.stringValue != wanted { searchField.stringValue = wanted; updateSearchChrome() }
    let creates = browsingShelves || activity
    toolbarAction.look = creates ? .primary : .pill
    toolbarAction.glyph = creates ? .plus : detail ? .pop : nil
    toolbarAction.title = browsingShelves ? "New shelf" : activity ? "Start a timer" : agents ? "…" : detail ? "Float shelf" : "Open in notch"
    toolbarAction.setAccessibilityLabel(agents ? "More agent actions" : toolbarAction.title)
    toolbarAction.isEnabled = !history || OrbitWorkspace.shared.openClipboard != nil || LibraryWindow.benchOffscreen
  }

  private func runToolbarAction() {
    let hub = OrbitWorkspace.shared
    if model.tool == .activity || model.tool == .agents {
      sessions.startMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: toolbarAction.bounds.height + 4), in: toolbarAction)
    } else if model.activeSection == .library { hub.openClipboard?() }
    else if browsingShelves { hub.editShelf(in: model.shelfGroup) }
    else if let shelf = hub.data.current { hub.floatShelf?(shelf, NSEvent.mouseLocation) }
  }

  /// Opens a shelf from the grid, on one of its items when that item's row was chosen.
  func openShelf(_ id: UUID, focusing item: ItemID?) {
    let typing = searchField.currentEditor() != nil // whoever types in the search stays there
    model.focusWanted = item
    model.openShelf(id)
    showShelfGrid(false)
    syncSidebar()
    if !typing { view.window?.makeFirstResponder(feedTable) } // the page that had the keyboard is hidden
  }

  /// Back returns to the grid as it was: same collection, search, filter and scroll position.
  private func leaveShelf() {
    let typing = searchField.currentEditor() != nil
    showShelfGrid(true)
    syncSidebar()
    if !typing, let id = OrbitWorkspace.shared.data.current?.id { collections.focusShelf(id) }
  }

  private func clearFilters() {
    searchField.stringValue = ""
    updateSearchChrome()
    if !model.query.isEmpty { model.updateQuery("") }
    if model.scope != .all { model.selectScope(.all) }
  }

  private func workspaceChanged(activity: Bool) {
    guard !activity else {
      madeSessions?.refresh()
      syncLiveCounts()
      return
    }
    syncInspectorTools()
    // The details name the clip's shelves: an add or a removal changes them while the clip stays shown.
    if let item = model.selectedItem { syncDetails(item: item, category: LibraryCategory.classify(item), isImage: item.panel == .images) }
    refreshWorkspace()
    syncSidebar()
  }

  /// Session ticks change only the sidebar's counts; the rows themselves stay under the pointer.
  private func syncLiveCounts() {
    let now = OrbitWorkspace.shared.data.sessions
    let counts = [now.filter { $0.state == .running }.count, now.filter { $0.agent != nil && $0.state == .attention }.count]
    guard counts != liveCounts else { return }
    liveCounts = counts
    syncSidebar()
  }

  /// Brings the clip another page asked for into view, loading further pages until it appears.
  private func followFocus() {
    guard let wanted = model.focusWanted, !model.isLoadingPage else { return }
    if let row = probeRow(of: wanted), let item = model.items.first(where: { $0.id == wanted }) {
      model.focusWanted = nil
      lockSelection()
      lastPreviewFromHover = false
      model.selectItem(item)
      feedTable.scrollRowToVisible(row)
    } else if model.hasMorePages, model.items.count < 5_000 { model.loadMore() }
    else {
      model.focusWanted = nil
      model.showBanner(model.hasMorePages ? "That clip is too far back to show here. Search for it, or use it from its shelf."
        : "That clip is no longer in this list.", revealURL: nil, isError: true)
    }
  }

  func showQuickLook(_ item: ItemSummary? = nil) {
    guard quickLook == nil, let item = item ?? model.selectedItem else { return }
    let overlay = QuickLookOverlay(item: item, store: model.storeForIdleRelease, palette: study, hint: model.selectedID == item.id ? model.selectedImagePreview : nil)
    let returnFocus = view.window?.firstResponder
    overlay.onClose = { [weak self, weak overlay, weak returnFocus] in
      overlay?.removeFromSuperview()
      self?.quickLook = nil
      self?.model.quickLooked = nil
      if let returnFocus { self?.view.window?.makeFirstResponder(returnFocus) }
    }
    overlay.frame = view.bounds
    overlay.autoresizingMask = [.width, .height]
    view.addSubview(overlay)
    quickLook = overlay
    model.quickLooked = item.id
    model.onQuickLookedGone = { [weak self] in self?.quickLook?.onClose?() }
    model.dropGonePreviews() // The list can still show a row whose clip has just gone.
    view.window?.makeFirstResponder(overlay)
  }

  // MARK: Checked clips

  private func syncMarks() {
    feedTable.enumerateAvailableRowViews { rowView, row in
      guard self.feedRows.indices.contains(row), case .item(let item) = self.feedRows[row],
            let cell = rowView.view(atColumn: 0) as? FeedClipCellView else { return }
      cell.setChecked(self.model.marks.contains(item.id))
    }
    syncInspectorTools()
    layoutFooter()
    layoutPreviewCard()
  }

  /// Everything whose state depends on what the actions would act on.
  private func syncInspectorTools() {
    let picked = model.picked, forms = picked.map(\.form), kind = ClipSaveKind(forms), hub = OrbitWorkspace.shared
    selectAllButton.title = model.allMarked ? "Deselect all" : "Select all"
    selectAllButton.isHidden = model.items.isEmpty
    let n = model.marks.count, over = model.overLimit, limit = ClipBundle.limit.formatted(.number)
    let tooMany = "Copy, Save and Delete take up to \(limit) clips at a time"
    selectedCount.isHidden = n == 0
    Study.set(selectedCount, "\(n.formatted(.number)) selected" + (over ? ", up to \(limit) at a time" : ""), 12, 400, study.muted)
    selectedCount.toolTip = over ? tooMany : nil
    copyPreviewBtn.isEnabled = !over && ClipSaveKind.canCopy(forms)
    primarySaveBtn.isEnabled = !over
    saveAsBtn.isEnabled = !over
    saveAsBtn.toolTip = over ? tooMany : "Choose where to save it"
    copyPreviewBtn.toolTip = copyPreviewBtn.isEnabled ? "Copy to the clipboard (Return)" : over ? tooMany : "Copy takes one image or any number of texts"
    primarySaveBtn.title = "Save " + kind.label
    primarySaveBtn.toolTip = over ? tooMany : kind == .archive ? "Save \(n) clips to one archive" : "Save to the folder above"
    let item = model.selectedItem
    pinButton.isOn = item?.isPinned == true
    pinButton.glyphFilled = pinButton.isOn
    pinButton.onInk = .study(0xC17B08)
    pinButton.onFill = .study(0xFFA914, 0x19)
    pinButton.toolTip = pinButton.isOn ? "Unpin" : "Pin"
    pinButton.setAccessibilityLabel(pinButton.toolTip)
    // Pin acts on the clip shown above, and the queue button too, or on all checked clips while that is one of
    // them. With only other clips checked that is not what Copy and Save act on.
    let oneTarget = picked.isEmpty || picked.map(\.id) == [item?.id]
    let queuesAll = n > 1 && item.map { model.marks.contains($0.id) } == true
    queueButton.isOn = !queuesAll && item.map { hub.data.queue.contains($0.id.rawValue) } ?? false
    queueButton.toolTip = queuesAll ? "Add \(n.formatted(.number)) clips to queue" : queueButton.isOn ? "Remove from queue" : "Add to queue"
    queueButton.setAccessibilityLabel(queueButton.toolTip)
    pinButton.isEnabled = oneTarget
    queueButton.isEnabled = oneTarget || queuesAll && !over
    if !oneTarget { pinButton.toolTip = "Pin works on one clip. Clear the checks, or right-click a clip." }
    if queuesAll, over { queueButton.toolTip = "The queue takes up to \(limit) clips at a time" }
    else if !oneTarget, !queuesAll { queueButton.toolTip = "The clip shown isn’t checked. Right-click a checked clip to add them all." }
    let shelves = hub.data.shelves, target = resolvedTargetShelf
    if targetShelf != nil, targetShelf != target { targetShelf = nil } // its shelf was deleted
    shelfMenu.setChoices(shelves.map(\.label), selected: shelves.firstIndex { $0.id == target } ?? 0)
    let folder = model.saveFolder
    Study.set(folderPathLabel, (folder.path as NSString).abbreviatingWithTildeInPath, 12, 550, study.dim, kern: 0)
    folderPathLabel.font = .code(12, .medium)
    folderPathLabel.attributedStringValue = NSAttributedString(string: folderPathLabel.stringValue, attributes: [
      .font: NSFont.code(12, .medium), .foregroundColor: study.dim, .paragraphStyle: {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        return style
      }()])
    folderPathLabel.toolTip = folder.path
    folderPathLabel.setAccessibilityLabel((model.savesToImageFolder ? "Images save to " : "Texts and files save to ") + folderPathLabel.stringValue)
  }

  /// The list and the inspector still show another section's clips and are hidden: they are drawn
  /// when they come on screen.
  private var listWaits = false
  /// An emptied list is the exception, so cleared clips leave the hidden rows too.
  private var skipsList: Bool { listWaits && libraryContainer.isHidden && (!model.items.isEmpty || model.keepsClipboard) }
  private var shownSection: LibrarySection?
  /// Where Clipboard's list was when another section opened.
  private var clipboardTop: CGFloat = 0

  /// The place of Clipboard's list.
  var listTop: CGFloat {
    get { model.activeSection == .library ? feedScroll.contentView.bounds.minY : clipboardTop }
    set {
      clipboardTop = newValue
      guard model.activeSection == .library else { listWaits = true; return }
      view.layoutSubtreeIfNeeded()
      scrollList(to: newValue)
    }
  }
  private func scrollList(to top: CGFloat) {
    let clip = feedScroll.contentView
    clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: top), size: clip.bounds.size)).origin)
    feedScroll.reflectScrolledClipView(clip)
  }

  private func showWaitingList() {
    guard listWaits, !libraryContainer.isHidden else { return }
    listWaits = false
    rebuildFeedRows()
    syncHeaderStats()
    syncInspectorTools()
    layoutFooter()
    syncPreviewPane()
    if model.activeSection == .library { scrollList(to: clipboardTop) }
  }

  private func handleModelChange(_ kind: LibraryViewModel.ChangeKind) {
    switch kind {
    case .marks: if !skipsList { syncMarks() }
    case .layout:
      if shownSection == .library { clipboardTop = feedScroll.contentView.bounds.minY }
      shownSection = model.activeSection
      syncSectionVisibility()
      syncSidebarSelection()
      layoutAll()
      showWaitingList()
    case .listSwapped: listWaits = true // the change of section that follows draws the list
    case .totals:
      if !skipsList { syncHeaderStats() }
    case .sidebar:
      syncSidebar()
      if !skipsList { syncHeaderStats() }
    case .sidebarSelection:
      syncSidebarSelection()
      syncHeaderStats()
    case .feed:
      if !skipsList {
        rebuildFeedRows()
        syncHeaderStats()
        syncInspectorTools()
        layoutFooter()
      }
      if model.tool == .queue {
        // A clear, a limit or the panel can have taken pins away, and the queue's clips don't tell.
        if pinsAt != model.removals { pinsAt = model.removals; pinsQueue.reload() }
        pinsQueue.syncQueue()
      }
      if browsingShelves { madeCollections?.readReturned() }
      followFocus()
    case .feedAppMetadata:
      madePinsQueue?.showAppNames()
      guard !skipsList else { return }
      rebuildFeedRows(forceReload: true)
      syncHeaderStats()
    case .feedLoadingStarted:
      if model.items.isEmpty && model.isLoadingPage {
        scheduleColdLoadingNotice()
      }
    case .feedAppended(let addedCount):
      guard !skipsList else { return }
      appendFeedRows(addedCount: addedCount)
      syncHeaderStats()
      syncInspectorTools()
      followFocus()
    case .loadMoreState:
      updateLoadMoreCellState()
    case .preview:
      guard !skipsList else { return }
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
    shownSection = model.activeSection
    lastSidebarWidth = currentSidebarWidth(for: view.bounds.width)
    syncSectionVisibility()
    syncSidebar()
    syncHeaderStats()
    syncBanner()
    rebuildFeedRows()
    syncPreviewPane()
    layoutAll()
  }

  private func showShelfGrid(_ show: Bool) {
    let isBack = show && !browsingShelves
    browsingShelves = show
    libraryContainer.isHidden = show
    if show { collectionsAt = model.removals }
    if isBack { madeCollections?.dropUnsure() }
    if show { collections.isHidden = false; collections.reload(group: model.shelfGroup) }
    else { madeCollections?.isHidden = true; madeCollections?.pause() }
    syncToolbar()
    layoutAll()
    showWaitingList()
  }

  private func refreshWorkspace() {
    guard let page = model.tool else { return }
    if browsingShelves { collections.reload(group: model.shelfGroup); return }
    if page == .queue { pinsQueue.reload() }
    if model.workspaceIDs != nil {
      model.loadFirstPage(keepingLoadedCount: true)
      syncHeaderStats()
    }
  }

  /// What was being typed on the Settings page, while that page is shown.
  func takeSettingsEntry() -> OrbitSettingsViewController.EntryState? {
    model.activeSection == .settings ? settingsVC?.takeEntryState(textFocusOnly: true) : nil
  }

  func selectSettings(_ tab: OrbitSettingsViewController.Tab) { settingsVC?.select(tab) }

  func restoreSettingsEntry(_ entry: OrbitSettingsViewController.EntryState) {
    guard let settingsVC, let window = view.window else { return }
    settingsVC.restore(entry, in: window)
  }

  private var collectionsAt = 0, pinsAt = 0, shownPage: WorkspaceTool?

  private func syncSectionVisibility() {
    let page = model.tool, history = model.activeSection == .library
    // Only a page that was left: the one on screen, or behind an open shelf, keeps its folders, search
    // and place, and hears of a removed clip by itself.
    if shownPage != .shelves, collectionsAt != model.removals { collectionsAt = model.removals; madeCollections?.forget() }
    if shownPage != .queue, pinsAt != model.removals { pinsAt = model.removals; madePinsQueue?.forget() }
    shownPage = page
    browsingShelves = page == .shelves
    if page == .calendar { calendarPage.isHidden = false } else { madeCalendar?.isHidden = true }
    if page == .activity || page == .agents { sessions.show(agents: page == .agents) } else { madeSessions?.stop() }
    if browsingShelves { collections.isHidden = false; collections.reload(group: model.shelfGroup) }
    else { madeCollections?.isHidden = true; madeCollections?.stop() }
    if page == .queue { pinsQueue.isHidden = false; pinsQueue.reload() }
    else { madePinsQueue?.isHidden = true; madePinsQueue?.stop() }
    historyFilter.isHidden = !history
    sortMenu.isHidden = !history
    sortIcon.isHidden = !history
    syncToolbar()
    let showingSettings = model.activeSection == .settings
    libraryContainer.isHidden = !history
    if showingSettings {
      let isNew = settingsVC == nil // building its view fills it
      if isNew {
        let vc = OrbitSettingsViewController(settings: model.settings) { [weak self] url in
          self?.model.revealInFinder(url)
        }
        vc.onOpenInWindow = { [weak self] tab in self?.model.onOpenSettingsWindow(tab) }
        addChild(vc)
        workspace.addSubview(vc.view)
        settingsVC = vc
      }
      settingsVC?.view.isHidden = false
      if !isNew { settingsVC?.reopen() }
    } else {
      settingsVC?.view.isHidden = true
    }
  }

  private func currentSidebarWidth(for totalWidth: CGFloat) -> CGFloat {
    totalWidth >= 980 ? 222 : totalWidth >= 874 ? 188 : 166
  }

  /// Where each row of the sidebar ends, and all of them with the space under the last.
  private var sidebarRowEnds: [CGFloat] = [], sidebarRowsEnd: CGFloat = 0

  /// Brings the sidebar's rows up to date in place. Every row has the same place in every section:
  /// Clipboard's own filters come last and stay there, so nothing above them ever moves for them.
  private func syncSidebar(animatedSections: Bool = false) {
    let animated = animatedSections && !OrbitMotion.reduceMotion
    let pal = study, hub = OrbitWorkspace.shared
    let sideInset: CGFloat = lastSidebarWidth >= 222 ? 13 : 9
    let w = max(140, lastSidebarWidth - 1 - sideInset * 2)
    var y: CGFloat = 0
    var order: [SidebarItem] = [], ends: [CGFloat] = []

    func glide(_ view: NSView, to frame: NSRect, fadingIn: Bool = false) {
      if fadingIn { view.alphaValue = 0 }
      NSAnimationContext.runAnimationGroup { context in
        context.duration = SidebarSectionButton.animationDuration
        context.timingFunction = CAMediaTimingFunction(name: .easeOut)
        view.animator().frame = frame
        view.animator().alphaValue = 1
      }
    }

    func add(_ item: SidebarItem, _ title: String, _ look: SidebarNavButton.Look, count: Int? = nil, height: CGFloat) {
      order.append(item)
      let frame = NSRect(x: 0, y: y, width: w, height: height)
      y += height
      ends.append(y)
      if let row = sidebarViews[item] {
        row.show(title, look: look, count: count)
        if row.frame != frame { if animated { glide(row, to: frame) } else { row.frame = frame } }
        return
      }
      let row = makeSidebarRow(item)
      row.show(title, look: look, count: count)
      row.frame = frame
      sidebarDoc.addSubview(row)
      if animated { glide(row, to: frame, fadingIn: true) }
    }

    func addSubhead(_ label: NSTextField, height: CGFloat) {
      y += 9
      Study.place(label, x: 8, midY: y + height / 2, width: w - 40)
      y += height + 8
    }

    func addSectionHeading(_ header: SidebarSectionButton) -> Bool {
      y += 6
      let expanded = !model.settings.librarySectionCollapsed(header.section)
      header.setExpanded(expanded, animated: animatedSections)
      let frame = NSRect(x: 0, y: y, width: w, height: 28)
      if header.superview == nil { header.frame = frame; sidebarDoc.addSubview(header) }
      else if header.frame != frame { if animated { glide(header, to: frame) } else { header.frame = frame } }
      y += 28
      return expanded
    }

    func addTool(_ tool: WorkspaceTool) {
      var look = SidebarNavButton.Look(glyph: tool.glyph, tint: tool.tint(pal), usesSharedPill: true)
      var count: Int?
      if tool == .activity {
        count = hub.data.sessions.filter { $0.state == .running }.count
        look.isLive = (count ?? 0) > 0
        look.spokenCount = "\(count ?? 0) running"
      } else if tool == .agents {
        count = hub.data.sessions.filter { $0.agent != nil && $0.state == .attention }.count
        look.spokenCount = "\(count ?? 0) waiting"
      }
      add(.tool(tool), tool.title, look, count: count, height: 33)
      y += 4
    }

    add(.scope(.all), "Clipboard", .init(glyph: .clips, usesSharedPill: true), height: 33)
    y += 4
    addTool(.shelves)
    addTool(.queue)
    addSubhead(workspaceHeading, height: 15)
    for tool in [WorkspaceTool.activity, .agents, .calendar] { addTool(tool) }

    addSubhead(collectionsHeading, height: 22)
    let addFrame = NSRect(x: w - 30, y: y - 30, width: 24, height: 22)
    if addCollectionButton.frame != addFrame { addCollectionButton.frame = addFrame }
    for (i, name) in hub.data.groups.enumerated() {
      let shelves = hub.data.shelves.filter { $0.group == name }.count
      add(.group(name), name, .init(dot: ShelfTint.dot(i), usesSharedPill: true, spokenCount: "\(shelves) \(shelves == 1 ? "shelf" : "shelves")"), count: shelves, height: 33)
      y += 4
    }

    // Filters of Clipboard, each with its count.
    y += 4
    if addSectionHeading(categoryDisclosure) {
      for category in LibraryCategory.allCases where category != .images {
        add(.scope(.category(category)), category.displayName, .init(glyph: category.glyph, tint: pal.accent, isFacet: true),
            count: model.categoryCounts[category], height: 32)
      }
    }
    if let apps = model.stats?.topApps, !apps.isEmpty {
      if addSectionHeading(appsDisclosure) {
        for bucket in apps {
          add(.scope(.app(bucket.bundleID)), model.appDisplayName(for: bucket.bundleID),
              .init(glyph: .tiles, tint: pal.muted, appIcon: model.appInfos[bucket.bundleID]?.icon, isFacet: true), count: model.appCount(bucket.bundleID), height: 32)
        }
      }
    } else { appsDisclosure.removeFromSuperview() }

    sidebarOrder = order
    let listed = Set(order)
    for (item, row) in sidebarViews where item != .settings && !listed.contains(item) {
      let focused = view.window?.firstResponder === row
      row.removeFromSuperview()
      sidebarViews[item] = nil
      if focused { view.window?.makeFirstResponder(sidebarViews[.scope(.all)]) }
    }
    sidebarRowEnds = ends
    sidebarRowsEnd = y + 12
    placeSidebarList()

    // Footer: Settings only. Export folders live in Settings → Exports and in the inspector.
    let settings = sidebarViews[.settings] ?? makeSidebarRow(.settings)
    settings.show("Settings", look: .init(glyph: .edit, tint: pal.dim), count: nil)
    settings.isButtonTabStop = true
    settings.frame = NSRect(x: sideInset, y: 4, width: w, height: 33)
    if settings.superview == nil { sidebarFooter.addSubview(settings) }
    syncSidebarSelection()
  }

  private func makeSidebarRow(_ item: SidebarItem) -> SidebarNavButton {
    let row = SidebarNavButton(shortcutHint: item == .settings ? "⌘," : nil, palette: study)
    row.onPress = { [weak self] in self?.openSidebarItem(item) }
    if item != .settings { row.onMove = { [weak self] step in self?.moveSidebarSelection(from: item, by: step) } }
    sidebarViews[item] = row
    return row
  }

  private func openSidebarItem(_ item: SidebarItem) {
    switch item {
    case .settings: model.openSettingsSection()
    // From another section: back to Clipboard as it was. From Clipboard itself: all of it.
    case .scope(.all) where model.activeSection != .library: model.selectSection(.library)
    case .scope(let scope):
      // A second press of the shown filter clears it.
      model.selectScope(isShown(item) && Self.isFacet(scope) ? .all : scope)
    case .tool(.shelves): openShelfGrid(nil)
    case .tool(let tool): model.selectSection(.tool(tool))
    case .group(let name): openShelfGrid(name)
    }
  }

  private func openShelfGrid(_ group: String?) {
    model.shelfGroup = group
    if model.tool == .shelves { showShelfGrid(true); syncSidebarSelection() }
    else { model.selectSection(.tool(.shelves)) }
  }

  /// Whether the row is drawn as the open one. Clipboard is, while one of its filters is chosen.
  private func isShown(_ item: SidebarItem) -> Bool {
    switch item {
    case .settings: model.activeSection == .settings
    case .scope(let scope): model.activeSection == .library && (scope == .all || scope == model.scope)
    case .tool(let tool): model.tool == tool && !(tool == .shelves && browsingShelves && model.shelfGroup != nil)
    case .group(let name): model.tool == .shelves && browsingShelves && model.shelfGroup == name
    }
  }

  /// Which row is chosen. The highlight is on it at once: gliding, it stood between two rows.
  private func syncSidebarSelection() {
    let outer = Self.isFacet(model.scope)
    var lit: NSRect?, stop: SidebarNavButton?
    for (item, row) in sidebarViews {
      let on = isShown(item)
      row.setSelected(on)
      row.isOuterSection = item == .scope(.all) && outer
      row.isListTabStop = on && item != .settings && !row.isOuterSection
      if row.isListTabStop { stop = row }
      if on, row.look.usesSharedPill { lit = row.frame }
    }
    if stop == nil { sidebarViews[.scope(.all)]?.isListTabStop = true }
    sidebarActivePill.isHidden = lit == nil
    if let lit, sidebarActivePill.frame != lit { sidebarActivePill.frame = lit }
    refreshSidebarHover()
  }

  private static func isFacet(_ scope: LibraryScope) -> Bool {
    switch scope {
    case .category, .app: true
    default: false
    }
  }

  private func moveSidebarSelection(from item: SidebarItem, by step: Int) {
    guard let index = sidebarOrder.firstIndex(of: item) else { return }
    let next = sidebarOrder[min(max(index + step, 0), sidebarOrder.count - 1)]
    guard next != item, let row = sidebarViews[next] else { return }
    view.window?.makeFirstResponder(row)
    row.scrollToVisible(row.bounds)
    openSidebarItem(next)
  }

  private func syncHeaderStats() {
    guard !skipsList else { return }
    let shelf = OrbitWorkspace.shared.data.current, detail = model.tool == .shelves
    let title = detail ? shelf?.name ?? "Shelf" : model.scopeHeading
    LibraryFrame.heading(headingLabel, title, study.ink)
    historyFilter.selected = historyScopes.firstIndex(of: model.scope) ?? (Self.isFacet(model.scope) ? -1 : 0)
    shelfFilter.selected = shelfForms.firstIndex { $0 == model.shelfForm } ?? 0
    shelfFilter.isHidden = !detail
    let filtered = model.scope != .all || !model.query.isEmpty
    clearFiltersButton.isHidden = detail || !filtered
    func clips(_ n: Int, more: Bool = false) -> String { "\(n.formatted(.number))\(more ? "+" : "") \(n == 1 && !more ? "clip" : "clips")" }
    var text = ""
    if detail {
      let n = shelf?.ids.count ?? 0, narrowed = !model.query.isEmpty || model.shelfForm != nil
      let shown = narrowed ? model.items.count : n
      text = "\(shelf?.group ?? "") · \(shown.formatted(.number))\(narrowed && model.hasMorePages ? "+" : "") \(shown == 1 ? "item" : "items")"
    } else if let totals = model.totals {
      var known: Int?
      // The full count is still to say it: no number until then, rather than one that changes.
      var waits = false
      if model.query.isEmpty {
        switch model.scope {
        case .all: known = totals.totalItems
        case .texts: known = totals.textItems
        case .images: known = totals.imageItems
        case .pinned: known = totals.pinnedItems
        case .category(let c):
          known = model.categoryCounts[c]
          waits = model.categoryCounts.isEmpty && model.isCounting && totals.totalItems > 0 && !model.settings.librarySectionCollapsed("Categories")
        case .app(let id):
          known = model.appCount(id)
          waits = (model.stats == nil || model.countFailed) && model.isCounting
        }
      }
      // Rows of the view before this one count for nothing here.
      let hasRows = model.showsCurrentView
      if let known { text = clips(known) }
      else if hasRows, !waits { text = clips(model.items.count, more: model.hasMorePages) }
      // Today's count is known for the whole history, or once a filtered view is fully loaded.
      if model.scope == .all, model.query.isEmpty { text += " · \(totals.todayItems.formatted(.number)) today" }
      else if hasRows, !waits, !model.hasMorePages {
        text += " · \(model.items.filter { Calendar.current.isDateInToday($0.lastCopiedAt) }.count.formatted(.number)) today"
      }
    }
    Study.set(statsLabel, text, 12, 400, study.muted)
    layoutLeftPane()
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
    if banner.isUndoDelete {
      bannerIcon.image = NSImage(systemSymbolName: "trash", accessibilityDescription: "Deleted")
      bannerIcon.contentTintColor = LibraryPalette.subtleText
    } else {
      bannerIcon.image = NSImage(
        systemSymbolName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
        accessibilityDescription: banner.isError ? "Error" : "Done"
      )
      bannerIcon.contentTintColor = banner.isError ? LibraryPalette.warning : LibraryPalette.success
    }
    bannerText.stringValue = banner.message
    switch banner.action {
    case .reveal:
      bannerRevealBtn.setTitleText("Reveal")
      bannerRevealBtn.toolTip = nil
      bannerRevealBtn.isHidden = false
    case .undoDelete:
      bannerRevealBtn.setTitleText("Undo")
      bannerRevealBtn.toolTip = "Undo delete (⌘Z)"
      bannerRevealBtn.isHidden = false
    case nil:
      bannerRevealBtn.isHidden = true
    }
    layoutToastOverlay()
    NSAccessibility.post(element: bannerView, notification: .announcementRequested, userInfo: [
      .announcement: banner.announcement ?? banner.message,
      .priority: NSAccessibilityPriorityLevel.medium.rawValue,
    ])
    if entering {
      OrbitMotion.animateEntrance(
        bannerView.layer,
        fromOffsetY: -6,
        fromScale: OrbitMotion.scaleEnter,
        fromOpacity: 0,
        duration: OrbitMotion.durationFast,
        timing: OrbitMotion.easeSmoothOut
      )
    }
  }

  private func updateLoadMoreCellState() {
    guard let lastIdx = feedRows.indices.last, case .loadMore = feedRows[lastIdx],
          let cell = feedTable.view(atColumn: 0, row: lastIdx, makeIfNecessary: false) as? FeedLoadMoreCellView
    else { return }
    cell.configure(loading: model.isLoadingMore)
  }

  private func appendFeedRows(addedCount: Int) {
    let hadLoadMore: Bool
    if let last = feedRows.last, case .loadMore = last {
      hadLoadMore = true
    } else {
      hadLoadMore = false
    }
    let oldItemCount = hadLoadMore ? feedRows.count - 1 : feedRows.count
    // Fall back to a full reload if the table fell out of sync with the model.
    guard oldItemCount + addedCount == model.items.count else {
      rebuildFeedRows()
      return
    }
    let needsLoadMore = model.nextCursor != nil || model.workspaceOffset != nil
    if addedCount == 0 && hadLoadMore == needsLoadMore {
      updateLoadMoreCellState()
      return
    }

    var newRows = feedRows
    if hadLoadMore { newRows.removeLast() }
    if addedCount > 0 {
      for item in model.items[oldItemCount..<model.items.count] {
        newRows.append(.item(item))
      }
    }
    if needsLoadMore { newRows.append(.loadMore) }
    feedRows = newRows

    feedTable.beginUpdates()
    if hadLoadMore && !needsLoadMore {
      feedTable.removeRows(at: IndexSet(integer: oldItemCount), withAnimation: [])
    }
    if addedCount > 0 {
      feedTable.insertRows(at: IndexSet(integersIn: oldItemCount..<(oldItemCount + addedCount)), withAnimation: [])
    }
    if !hadLoadMore && needsLoadMore {
      feedTable.insertRows(at: IndexSet(integer: model.items.count), withAnimation: [])
    }
    feedTable.endUpdates()

    if needsLoadMore { updateLoadMoreCellState() }
    markFeedRowsSeen()
  }

  private func rowHeight(for feedRow: FeedRow) -> CGFloat {
    switch feedRow {
    case .item: return rowStyle.height + FeedRowStyle.spacing
    case .loadMore: return 48
    }
  }

  private func configureFeedCell(_ cell: FeedClipCellView, item: ItemSummary, row: Int) {
    let appInfo = item.sourceApp.flatMap { model.appInfos[$0] }
    let appName = item.sourceApp.map { model.appDisplayName(for: $0) }
    cell.configure(
      item: item,
      appName: appName,
      appIcon: appInfo?.icon,
      thumbnail: model.thumbnail(for: item),
      selected: model.selectedID == item.id,
      hovered: hoveredRowIndex == row,
      checked: model.marks.contains(item.id),
      palette: study,
      style: rowStyle
    )
    cell.onToggle = { [weak self, weak cell] in
      guard let self, let cell, cell.isDescendant(of: self.feedTable), cell.itemID == item.id else { return }
      self.lastPreviewFromHover = false
      self.lockSelection()
      self.model.toggleMark(item)
      cell.setChecked(self.model.marks.contains(item.id)) // the button flips itself, even when refused
      // The list keeps the keyboard, so arrows and Space go on from the checked row.
      if NSApp.currentEvent?.type == .leftMouseUp || NSApp.currentEvent?.type == .leftMouseDown {
        self.view.window?.makeFirstResponder(self.feedTable)
      }
    }
    for key in ["orbit.enter.opacity", "orbit.enter.transform"] { cell.layer?.removeAnimation(forKey: key) }
    cell.onCopy = { [weak self, weak cell] copied in
      guard let self, let cell, cell.isDescendant(of: self.feedTable), cell.itemID == item.id else { return }
      self.model.copy(item, onCopied: copied)
    }
    cell.onMoreMenu = { [weak self] anchor in
      guard let self, anchor.isDescendant(of: self.feedTable),
            self.model.items.contains(where: { $0.id == item.id }) else { return }
      if let probe = LibraryWindow.probeMoreMenu { probe(item.id); return }
      let menu = self.model.marks.count > 1 && self.model.marks.contains(item.id) ? self.buildSelectionMenu() : self.buildMenu(for: item)
      menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 2), in: anchor)
    }
  }

  private func rebuildFeedRows(forceReload: Bool = false) {
    // One continuous list (owner, round 4): the time column says when, without day headings.
    let oldRows = feedRows
    var rows: [FeedRow] = model.items.map { .item($0) }
    if model.nextCursor != nil || model.workspaceOffset != nil {
      rows.append(.loadMore)
    }
    let isEmpty = model.items.isEmpty && !model.isLoadingPage
    // A cold, still-empty feed says "Loading…" once the load has run for the spinner delay.
    if model.items.isEmpty && model.isLoadingPage {
      scheduleColdLoadingNotice()
    } else {
      cancelColdLoadingNotice()
    }
    let showEmpty = isEmpty || coldLoadingShown
    feedEmptyView.isHidden = !showEmpty
    // Asked before the list is hidden: AppKit then gives its keyboard to the next view, in the sidebar.
    let listHadKeyboard = (view.window?.firstResponder as? NSView)?.isDescendant(of: feedScroll) == true
    feedScroll.isHidden = showEmpty
    if showEmpty, listHadKeyboard { view.window?.makeFirstResponder(searchField) }
    if isEmpty { syncFeedEmptyState() }
    let restingBeforeReload = restingHoverItemID()
    let place = model.keepsPlace ? feedPlace() : []
    model.keepsPlace = false

    if !forceReload && !oldRows.isEmpty && !rows.isEmpty && !showEmpty && feedTable.numberOfRows == oldRows.count {
      // Reuse existing visible FeedClipCellView instances in place rather than tearing down
      // and reallocating all ~20 row views via NSTableView.reloadData() on every scope switch.
      let oldCount = oldRows.count
      let newCount = rows.count
      let sharedCount = min(oldCount, newCount)
      var heightChanged = IndexSet()
      var kindChanged = IndexSet()
      for r in 0..<sharedCount {
        if rowHeight(for: oldRows[r]) != rowHeight(for: rows[r]) {
          heightChanged.insert(r)
        }
        let oldIsLoadMore: Bool
        if case .loadMore = oldRows[r] { oldIsLoadMore = true } else { oldIsLoadMore = false }
        let newIsLoadMore: Bool
        if case .loadMore = rows[r] { newIsLoadMore = true } else { newIsLoadMore = false }
        if oldIsLoadMore != newIsLoadMore {
          kindChanged.insert(r)
        }
      }

      feedRows = rows
      if oldCount != newCount || !heightChanged.isEmpty || !kindChanged.isEmpty {
        feedTable.beginUpdates()
        if newCount < oldCount {
          feedTable.removeRows(at: IndexSet(integersIn: newCount..<oldCount), withAnimation: [])
        } else if newCount > oldCount {
          feedTable.insertRows(at: IndexSet(integersIn: oldCount..<newCount), withAnimation: [])
        }
        if !heightChanged.isEmpty {
          feedTable.noteHeightOfRows(withIndexesChanged: heightChanged)
        }
        if !kindChanged.isEmpty {
          feedTable.reloadData(forRowIndexes: kindChanged, columnIndexes: IndexSet(integer: 0))
        }
        feedTable.endUpdates()
      }

      hoveredRowIndex = nil
      feedTable.enumerateAvailableRowViews { rowView, row in
        guard row >= 0, row < self.feedRows.count, !kindChanged.contains(row) else { return }
        switch self.feedRows[row] {
        case .item(let item):
          if let cell = rowView.view(atColumn: 0) as? FeedClipCellView {
            self.configureFeedCell(cell, item: item, row: row)
          }
        case .loadMore:
          if let cell = rowView.view(atColumn: 0) as? FeedLoadMoreCellView {
            cell.configure(loading: self.model.isLoadingMore)
            cell.onLoadMore = { [weak self] in self?.model.loadMore() }
          }
        }
      }
      markFeedRowsSeen()
      dropThumbnailLoads() // rows that show another clip now
    } else {
      feedRows = rows
      hoveredRowIndex = nil // before the new rows are drawn, or the old index lights one of them
      feedTable.reloadData()
      markFeedRowsSeen()
    }
    restoreFeedPlace(place)
    isRefreshingHoverAfterReload = true
    hoverRestingItemAtReload = restingBeforeReload
    feedTable.refreshHover(atWindowPoint: pointerInWindow())
    hoverRestingItemAtReload = nil
    isRefreshingHoverAfterReload = false
  }

  /// The clips in view and how far each is from the top edge. Empty at the top, where new clips should appear.
  private func feedPlace() -> [(id: ItemID, y: CGFloat)] {
    let top = feedTable.visibleRect.minY
    guard top > 1 else { return [] }
    return feedVisibleItems().map { ($0.id, feedTable.rect(ofRow: $0.row).minY - top) }
  }

  /// Puts the first of those clips that is still listed back where it was.
  private func restoreFeedPlace(_ place: [(id: ItemID, y: CGFloat)]) {
    guard let kept = place.first(where: { model.containsItem($0.id) }), let row = probeRow(of: kept.id) else { return }
    let moved = feedTable.rect(ofRow: row).minY - feedTable.visibleRect.minY - kept.y
    guard abs(moved) > 0.5 else { return }
    let clip = feedScroll.contentView
    clip.scroll(to: clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: moved)).origin)
    feedScroll.reflectScrolledClipView(clip)
  }

  // MARK: Feed stagger

  private func feedVisibleItems() -> [(row: Int, id: ItemID)] {
    let range = feedTable.rows(in: feedTable.visibleRect)
    guard range.length > 0 else { return [] }
    return (range.location..<(range.location + range.length)).compactMap { row in
      guard row < feedRows.count, case .item(let item) = feedRows[row] else { return nil }
      return (row, item.id)
    }
  }

  /// After a reload (first page, search, scope change, refresh) what is on screen just appears.
  /// Rows added by `loadMore` stay unseen so they stagger in; rows below the fold stagger in
  /// when they are first scrolled into view.
  private func markFeedRowsSeen() {
    feedScroll.layoutSubtreeIfNeeded()  // settle any scroll clamp from a shorter list before sampling
    let appended = model.appendedByLoadMore
    if staggerSeen.count > 256 {
      staggerSeen.formIntersection(model.itemIDs)
    } else if !staggerSeen.isEmpty {
      staggerSeen = staggerSeen.filter { model.containsItem($0) }
    }
    for entry in feedVisibleItems() where !appended.contains(entry.id) { staggerSeen.insert(entry.id) }
    if !appended.isEmpty {
      // Layout of the new rows happens on the next turn; animate them once their views exist.
      Task { @MainActor [weak self] in self?.staggerNewlyVisibleRows() }
    }
  }

  private func staggerNewlyVisibleRows() {
    model.appendedByLoadMore = []
    var burst = 0
    for entry in feedVisibleItems() where !staggerSeen.contains(entry.id) {
      staggerSeen.insert(entry.id)
      guard burst < OrbitMotion.staggerMaxBurst,
            let cell = feedTable.view(atColumn: 0, row: entry.row, makeIfNecessary: true) else { continue }
      OrbitMotion.animateStagger(cell.layer, index: burst)
      burst += 1
    }
  }

  private func scheduleColdLoadingNotice() {
    guard coldLoadingTask == nil, !coldLoadingShown else { return }
    coldLoadingTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(OrbitMotion.durationQuick))
      guard !Task.isCancelled, let self else { return }
      coldLoadingTask = nil
      guard model.items.isEmpty, model.isLoadingPage else { return }
      coldLoadingShown = true
      feedEmptyTitle.stringValue = "Loading…"
      feedEmptySubtitle.stringValue = ""
      feedEmptyClearBtn.isHidden = true
      feedEmptyView.isHidden = false
      feedScroll.isHidden = true
      layoutFeedEmptyState()
    }
  }

  private func cancelColdLoadingNotice() {
    coldLoadingTask?.cancel()
    coldLoadingTask = nil
    coldLoadingShown = false
  }

  private func syncFeedEmptyState() {
    let query = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
    if !query.isEmpty {
      feedEmptyTitle.stringValue = "No matches for “\(query)”"
      feedEmptySubtitle.stringValue = "Try fewer words, or clear the search."
      feedEmptyClearBtn.isHidden = false
    } else {
      feedEmptyClearBtn.isHidden = true
      if let tool = model.tool {
        feedEmptyTitle.stringValue = tool == .queue ? "Queue is empty" : "Empty shelf"
        feedEmptySubtitle.stringValue = tool == .queue ? "Right-click a clip and choose Add to Queue." :
          "Right-click a clip and choose Add to Shelf, or shake a dragged file."
        layoutFeedEmptyState()
        return
      }
      switch model.scope {
      case .pinned:
        feedEmptyTitle.stringValue = "No pinned clips"
        feedEmptySubtitle.stringValue = "Pin the clips you reuse and they stay here, past every limit."
      case .images:
        feedEmptyTitle.stringValue = "No images yet"
        feedEmptySubtitle.stringValue = "Copied images and screenshots show up here."
      default:
        feedEmptyTitle.stringValue = "Nothing here yet"
        feedEmptySubtitle.stringValue = "Copy something and it shows up here."
      }
    }
    layoutFeedEmptyState()
  }

  private func startPreviewSpinnerAfterDelay() {
    guard spinnerDelayTask == nil, !previewSpinnerRunning else { return }
    spinnerDelayTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(OrbitMotion.durationQuick))
      guard !Task.isCancelled, let self else { return }
      spinnerDelayTask = nil
      previewSpinnerRunning = true
      previewSpinner.startAnimation(nil)
    }
  }

  private func stopPreviewSpinner() {
    spinnerDelayTask?.cancel()
    spinnerDelayTask = nil
    previewSpinnerRunning = false
    previewSpinner.stopAnimation(nil)
  }

  private func syncPreviewPane() {
    guard let item = model.selectedItem else {
      lastPreviewItemID = nil
      previewTextView.string = ""
      textStatsCache = nil
      detailRowViews.forEach { $0.clear() }
      folderPathLabel.stringValue = ""
      previewEmptyView.isHidden = false
      pathBar.isHidden = true
      previewDetails.isHidden = true
      detailsDivider.isHidden = true
      previewTextSheet.isHidden = true
      previewTextScroll.isHidden = true
      previewImageView.isHidden = true
      clearZoomImage()
      stopPreviewSpinner()
      return
    }

    let itemChanged = lastPreviewItemID != nil && lastPreviewItemID != item.id
    // Hover swaps get a 120 ms opacity settle; clicks and arrow keys swap instantly.
    let shouldSubtleTransition = itemChanged && lastPreviewFromHover && !OrbitMotion.reduceMotion
    lastPreviewItemID = item.id

    previewEmptyView.isHidden = true
    pathBar.isHidden = false
    previewDetails.isHidden = false
    detailsDivider.isHidden = false

    let isImage = item.panel == .images
    let category = LibraryCategory.classify(item)

    if model.isLoadingDetail && model.selectedTextPreview == nil && model.selectedImagePreview == nil {
      previewTextSheet.isHidden = true
      previewTextScroll.isHidden = true
      previewImageView.isHidden = true
      clearZoomImage()
      startPreviewSpinnerAfterDelay()
    } else if isImage {
      previewTextSheet.isHidden = true
      previewTextScroll.isHidden = true
      previewTextView.string = ""
      if let cgImage = model.selectedImagePreview {
        stopPreviewSpinner()
        previewImageView.isHidden = false
        let isNewItem = shownImageItemID != item.id
        if isNewItem {
          // A new selection always opens at fit, even when it has the same size as the last one.
          model.cancelImageResolution()
          previewImageView.setImage(cgImage, pixelSize: model.selectedImagePixelSize)
          previewImageView.resetToFit()
          shownImageItemID = item.id
        }
        if isNewItem, shouldSubtleTransition {
          OrbitMotion.animateEntrance(previewImageView.layer, fromOpacity: 0.6, duration: 0.12, timing: OrbitMotion.easeOut)
        }
      } else {
        previewImageView.isHidden = true
        clearZoomImage()
        if model.isLoadingDetail {
          startPreviewSpinnerAfterDelay()
        } else {
          stopPreviewSpinner()
        }
      }
    } else {
      stopPreviewSpinner()
      previewImageView.isHidden = true
      clearZoomImage()
      previewTextSheet.isHidden = false
      previewTextScroll.isHidden = false
      let text = model.selectedTextPreview ?? item.title
      let t = LibraryTokens.type
      // Clipboard shows a page. A shelf's card centres short text on the stage, as the study does.
      let centred = model.tool == .shelves && category != .code && category != .files
      let font: NSFont = category == .code ? .code(t.code + 0.5, .regular)
        : centred ? .study(17, 520) : .study(category == .files ? 13 : 15)
      let dark = category == .code
      let paragraph = NSMutableParagraphStyle()
      paragraph.lineHeightMultiple = centred ? 1.22 : 1.28
      paragraph.alignment = centred ? .center : .natural
      let ink = dark ? NSColor.study(0xE6F4FE) : category == .links ? study.accent : study.ink
      previewTextSheet.fillColor = dark ? .study(0x171B24) : centred ? nil : study.paper
      previewTextSheet.borderColor = dark || centred ? nil : study.sep
      previewTextSheet.borderWidth = dark || centred ? 0 : 1
      previewTextSheet.applyLayerStyle()
      if itemChanged || previewTextView.string != text || textStyleKey != [centred, dark, study.isLight] {
        textStyleKey = [centred, dark, study.isLight]
        previewTextView.textStorage?.setAttributedString(NSAttributedString(
          string: text,
          attributes: [
            .font: font,
            .foregroundColor: ink,
            .paragraphStyle: paragraph,
          ]
        ))
        previewTextScroll.contentView.scroll(to: .zero)
      }
      if shouldSubtleTransition {
        for layer in [previewTextSheet.layer, previewTextScroll.layer] {
          OrbitMotion.animateEntrance(layer, fromOpacity: 0.6, duration: 0.12, timing: OrbitMotion.easeOut)
        }
      }
    }

    syncDetails(item: item, category: category, isImage: isImage)

    syncInspectorTools()
    layoutPreviewCard()
  }

  /// Counts for the text details; the preview text is bounded, so a capped count reads "32,768+".
  private struct TextStats { let characters: String; let words: String; let lines: String }
  private var textStatsCache: (id: ItemID, length: Int, stats: TextStats)?

  private func textStats(for id: ItemID, text: String) -> TextStats {
    let length = text.utf16.count
    if let cached = textStatsCache, cached.id == id, cached.length == length { return cached.stats }
    let capped = text.count >= LibraryViewModel.textPreviewLimit
    let suffix = capped ? "+" : ""
    var words = 0
    var lines = text.isEmpty ? 0 : 1
    var inWord = false
    for scalar in text.unicodeScalars {
      if scalar == "\n" { lines += 1 }
      let isSpace = CharacterSet.whitespacesAndNewlines.contains(scalar)
      if !isSpace, !inWord { words += 1 }
      inWord = !isSpace
    }
    let stats = TextStats(
      characters: text.count.formatted(.number) + suffix,
      words: words.formatted(.number) + suffix,
      lines: lines.formatted(.number) + suffix
    )
    textStatsCache = (id, length, stats)
    return stats
  }

  /// Name, kind line and the Information rows (shape only: counts, sizes, dates, app).
  private func syncDetails(item: ItemSummary, category: LibraryCategory, isImage: Bool) {
    let facts = model.selectedFacts
    let size = facts.map { ByteCountFormatter.string(fromByteCount: Int64($0.byteCount), countStyle: .file) }
    // Like a file name, without repeating the content shown right above it.
    let inShelf = model.tool == .shelves
    let textKinds: [LibraryCategory: String] = [.links: "Web link", .code: "Code", .files: "File"]
    let kindName = isImage ? (facts?.formatName ?? "Image") : textKinds[category] ?? "Plain text"
    let app = item.sourceApp.map { model.appDisplayName(for: $0) }
    let noun = isImage ? "Image" : kindName
    for label in [detailsNameLabel, detailsKindLabel] { label.alignment = inShelf ? .center : .natural }
    Study.set(detailsNameLabel, app.map { "\(noun) from \($0)" } ?? noun, inShelf ? 16 : 15, 600, study.ink, kern: inShelf ? -0.4 : -0.2)
    let icon = item.sourceApp.flatMap { model.appInfos[$0]?.icon }
    detailsBadge.isHidden = inShelf
    detailsBadge.configure(category: category, appName: app, appIcon: icon)
    detailsBadge.onPress = { [weak self] in
      self?.model.selectScope(category == .images ? .images : .category(category))
    }
    let kindLine = isImage ? [kindName, app, inShelf ? nil : size]
      : inShelf ? [kindName, app] : [category.displayName, size]
    Study.set(detailsKindLabel, kindLine.compactMap { $0 }.joined(separator: " · "), 12, 400, study.muted)
    Study.set(detailsHeading, "Information", 13, 600, study.ink)
    detailsHeading.isHidden = inShelf
    detailsCard.isHidden = !inShelf

    func date(_ value: Date) -> String { value.formatted(date: .abbreviated, time: .shortened) }
    struct Row {
      let label: String
      let value: String
      var icon: CGImage? = nil
      var tooltip: String? = nil
      var dimmed = false
      var action: (() -> Void)? = nil
      var actionName: String? = nil
    }
    // Finder's order: dates, then properties, then provenance. A shelf's card has just two.
    let shelfNames = OrbitWorkspace.shared.data.shelves.filter { $0.ids.contains(item.id.rawValue) }.map(\.name).joined(separator: ", ")
    var rows: [Row] = inShelf ? [
      Row(label: "Shelves", value: shelfNames.isEmpty ? "None" : shelfNames),
      Row(label: "Format", value: kindName),
    ] : [
      Row(label: "First copied", value: date(item.firstCopiedAt)),
      Row(label: "Last copied", value: date(item.lastCopiedAt)),
      Row(label: "Times copied", value: item.numberOfCopies.formatted(.number)),
    ]
    var stats: TextStats?
    if inShelf {} else if isImage {
      let px = model.selectedImagePixelSize
      if px.width > 0, px.height > 0 { rows.append(Row(label: "Dimensions", value: "\(Int(px.width)) × \(Int(px.height))")) }
    } else if let text = model.selectedTextPreview {
      let computed = textStats(for: item.id, text: text)
      stats = computed
      rows.append(Row(label: "Characters", value: computed.characters))
    }
    // Where / Source URL (round 4): important, so it stays in the collapsed rows. Display only.
    var collapsed = Self.collapsedDetailRows
    if !inShelf, let location = model.location(for: item) {
      collapsed += 1
      switch location.kind {
      case .file:
        let full = location.url.path
        let short = (full as NSString).abbreviatingWithTildeInPath
        rows.append(location.exists
          ? Row(label: "Where", value: short, tooltip: full,
                action: { [weak self] in self?.model.openLocation(location) }, actionName: "Reveal in Finder")
          : Row(label: "Where", value: short + " (moved or deleted)", tooltip: full, dimmed: true))
      case .web:
        let full = location.url.absoluteString
        rows.append(Row(label: "Source URL", value: full, tooltip: full,
                        action: { [weak self] in self?.model.openLocation(location) }, actionName: "Open"))
      }
    }
    // Show More
    if let stats {
      rows.append(Row(label: "Words", value: stats.words))
      rows.append(Row(label: "Lines", value: stats.lines))
    }
    if !inShelf, isImage, let profile = facts?.colorProfile { rows.append(Row(label: "Colour profile", value: profile)) }
    if !inShelf {
      if let size { rows.append(Row(label: "Size", value: size)) }
      if let bundleID = item.sourceApp {
        rows.append(Row(label: "Source", value: model.appDisplayName(for: bundleID), icon: model.appInfos[bundleID]?.icon))
      } else {
        rows.append(Row(label: "Source", value: "Unknown app"))
      }
      rows.append(Row(label: "Format", value: kindName))
      rows.append(Row(label: "Category", value: category.displayName))
      rows.append(Row(label: "Shelves", value: shelfNames.isEmpty ? "None" : shelfNames))
    }

    collapsedRowLimit = collapsed
    detailsMoreBtn.isHidden = rows.count <= collapsed
    detailsMoreBtn.title = detailsExpanded ? "Show Less" : "Show More"
    let shown = detailsExpanded ? rows.count : min(collapsed, rows.count)
    while detailRowViews.count < shown {
      let row = PreviewDetailRowView()
      detailsRowsDoc.addSubview(row)
      detailRowViews.append(row)
    }
    for (index, view) in detailRowViews.enumerated() {
      if index < shown {
        let row = rows[index]
        view.configure(
          label: row.label, value: row.value, icon: row.icon, showsSeparator: index < shown - 1,
          tooltip: row.tooltip, dimmed: row.dimmed, action: row.action, actionName: row.actionName, palette: study
        )
        view.isHidden = false
      } else {
        view.isHidden = true
        view.clear()
      }
    }
    detailsRowCount = shown
  }

  private func refreshFeedSelectionHighlights() {
    for rowIndex in 0..<feedRows.count {
      guard case .item(let item) = feedRows[rowIndex],
            let cell = feedTable.view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? FeedClipCellView else {
        continue
      }
      cell.updateInteraction(selected: model.selectedID == item.id, hovered: hoveredRowIndex == rowIndex)
    }
  }

  private func updateVisibleThumbnail(for id: ItemID) {
    for rowIndex in 0..<feedRows.count {
      guard case .item(let item) = feedRows[rowIndex], item.id == id,
            let cell = feedTable.view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? FeedClipCellView else {
        continue
      }
      cell.updateThumbnail(model.thumbnail(for: item))
    }
  }

  private func clearSearch() {
    searchField.stringValue = ""
    updateSearchChrome()
    sendSearch()
  }

  private func sendSearch() {
    if browsingShelves { collections.query = searchField.stringValue }
    else if model.tool == .activity { sessions.query = searchField.stringValue } else { model.updateQuery(searchField.stringValue) }
  }

  private func updateSearchChrome() {
    let hasQuery = !searchField.stringValue.isEmpty
    let wasClearHidden = searchClearBtn.isHidden
    if hasQuery {
      searchClearBtn.ensureSymbolLoaded()
    }
    searchClearBtn.isHidden = !hasQuery
    searchHintLabel.isHidden = hasQuery || isSearchEditing
    if hasQuery && wasClearHidden {
      OrbitMotion.animateEntrance(searchClearBtn.layer, fromScale: 0.9, fromOpacity: 0, duration: 0.14)
    }
    searchKey.isHidden = searchHintLabel.isHidden
    searchBox.fillColor = isSearchEditing ? study.paper : study.surface
    searchBox.borderColor = isSearchEditing ? study.accent : study.sep
    searchBox.borderWidth = isSearchEditing ? 2 : 1
    searchBox.applyLayerStyle()
    searchIcon.contentTintColor = study.dim
  }

  // MARK: Layout (4/8 pt grid)

  private func layoutAll() {
    let bounds = view.bounds
    guard bounds.width > 0, bounds.height > 0 else { return }
    lastLaidOutSize = bounds.size
    let sidebarW = currentSidebarWidth(for: bounds.width)
    if sidebarW != lastSidebarWidth {
      lastSidebarWidth = sidebarW
      syncSidebar()
    }
    backdrop.frame = bounds
    sidebarView.frame = NSRect(x: 0, y: 0, width: sidebarW, height: bounds.height)
    sidebarDivider.frame = NSRect(x: sidebarW - 1, y: 0, width: 1, height: bounds.height)

    // Sidebar: the logo and name sit under the window's own traffic lights.
    let inset: CGFloat = sidebarW >= 222 ? 13 : 9
    brandMark.frame = NSRect(x: inset + 10, y: 58, width: 35, height: 35)
    Study.place(brandTitle, x: inset + 54, midY: 76, width: max(60, sidebarW - inset - 60))
    let footerH: CGFloat = 41
    sidebarFooter.frame = NSRect(x: 0, y: bounds.height - footerH, width: sidebarW, height: footerH)
    sidebarFooterDivider.frame = NSRect(x: inset, y: bounds.height - footerH - 1, width: sidebarW - inset * 2, height: 1)
    placeSidebarList()
    refreshSidebarHover()

    let deskW = max(0, bounds.width - sidebarW)
    workspace.frame = NSRect(x: sidebarW, y: 0, width: deskW, height: bounds.height)
    settingsVC?.view.frame = NSRect(x: LibraryFrame.margin, y: LibraryFrame.toolbar + LibraryFrame.settingsTop, width: max(0, deskW - LibraryFrame.margin * 2),
                                    height: max(0, bounds.height - LibraryFrame.toolbar - LibraryFrame.settingsTop - 20))
    layoutToolbar(width: deskW)
    let page = NSRect(x: 0, y: LibraryFrame.toolbar, width: deskW, height: max(0, bounds.height - LibraryFrame.toolbar))
    libraryContainer.frame = page
    pageFrame = page
    shelfTier = sidebarW >= 222 ? 2 : sidebarW >= 188 ? 1 : 0
    placePages()

    if !libraryContainer.isHidden { layoutPanes(page) }
    layoutToastOverlay()
  }

  /// The sidebar's list ends under its last whole row, so none stands half behind Settings.
  private func placeSidebarList() {
    let top: CGFloat = 105, inset: CGFloat = lastSidebarWidth >= 222 ? 13 : 9, w = max(140, lastSidebarWidth - 1 - inset * 2)
    let room = max(0, view.bounds.height - top - 42)
    let height = sidebarRowsEnd <= room ? room : sidebarRowEnds.last { $0 <= room } ?? room
    let frame = NSRect(x: inset, y: top, width: w, height: height)
    if sidebarScroll.frame != frame { sidebarScroll.frame = frame }
    let doc = NSRect(x: 0, y: 0, width: w, height: max(sidebarRowsEnd, height))
    if sidebarDoc.frame != doc { sidebarDoc.frame = doc }
  }

  /// Clipboard's list and inspector, or an open shelf's.
  private func layoutPanes(_ page: NSRect) {
    let deskW = page.width
    let leftW = LibraryFrame.columnX(in: deskW)
    let style = FeedRowStyle.make(pane: leftW, desk: deskW, inShelf: model.tool == .shelves)
    let restyled = style != rowStyle
    rowStyle = style
    previewCard.frame = NSRect(x: leftW, y: 0, width: deskW - leftW, height: page.height)
    previewEdge.frame = NSRect(x: 0, y: 0, width: 1, height: page.height)
    layoutLeftPane()
    if restyled, !feedRows.isEmpty { rebuildFeedRows(forceReload: true) }
    layoutPreviewCard()
  }

  private func layoutToolbar(width: CGFloat) {
    let h = LibraryFrame.toolbar, pad: CGFloat = 21, mid = h / 2
    toolbar.frame = NSRect(x: 0, y: 0, width: width, height: h)
    toolbarLine.frame = NSRect(x: 0, y: h - 1, width: width, height: 1)
    var x = pad
    if !backButton.isHidden {
      backButton.frame = NSRect(x: x, y: mid - 17, width: 34, height: 34)
      x += 44
    }
    Study.place(toolbarTitle, x: pad - 2, midY: mid, width: 160)
    var right = width - pad
    if !toolbarAction.isHidden {
      let primary = toolbarAction.look == .primary
      toolbarAction.padding = primary ? 16 : 12
      let w = toolbarAction.naturalWidth, bh: CGFloat = primary ? 28 : 29
      toolbarAction.frame = NSRect(x: right - w, y: (mid - bh / 2).rounded(), width: w, height: bh)
      right -= w + 10
    }
    if !customizeButton.isHidden {
      customizeButton.frame = NSRect(x: right - 34, y: mid - 17, width: 34, height: 34)
      right -= 44
    }
    appearanceButton.frame = NSRect(x: right - 34, y: mid - 17, width: 34, height: 34)
    let searchW = max(120, min(335, width * 0.5, right - 44 - x))
    searchBox.frame = NSRect(x: x, y: mid - 17.5, width: searchW, height: 35)
    searchIcon.frame = NSRect(x: 12, y: 9.5, width: 16, height: 16)
    searchKey.frame = NSRect(x: searchW - 40, y: 9, width: 28, height: 17)
    Study.place(searchHintLabel, x: searchW - 40, midY: 17.5, width: 28)
    searchClearBtn.frame = NSRect(x: searchW - 30, y: 7.5, width: 20, height: 20)
    let fieldH = ceil(searchField.fittingSize.height)
    searchField.frame = NSRect(x: 34, y: floor((35 - fieldH) / 2), width: max(40, searchW - 80), height: fieldH)
  }

  private func layoutLeftPane() {
    let w = previewCard.frame.minX, h = libraryContainer.bounds.height
    guard w > 0, h > 0 else { return }
    let detail = model.tool == .shelves, deskW = libraryContainer.bounds.width
    let top = LibraryFrame.listTop, tight = deskW <= 755, pad: CGFloat = deskW <= 870 ? 11 : 19
    exportViewBtn.frame = NSRect(x: w - 20 - 24, y: 17, width: 27, height: 27)
    clearFiltersButton.frame = NSRect(x: exportViewBtn.frame.minX - 6 - clearFiltersButton.naturalWidth, y: 17,
                                      width: clearFiltersButton.naturalWidth, height: 27)
    let edge = clearFiltersButton.isHidden ? exportViewBtn.frame.minX : clearFiltersButton.frame.minX
    Study.place(headingLabel, x: LibraryFrame.headingX, midY: LibraryFrame.headingY, width: edge - 26)
    Study.place(statsLabel, x: LibraryFrame.headingX, midY: LibraryFrame.noteY, width: w - 38)
    if detail {
      shelfFilter.place(at: NSPoint(x: pad, y: LibraryFrame.filterY), padding: deskW > 780 ? 13 : 8)
    } else {
      historyFilter.place(at: NSPoint(x: pad, y: LibraryFrame.filterY), padding: tight ? 5 : deskW <= 870 ? 6 : 10, fontSize: tight ? 11 : 12)
      let sortW = min(sortMenu.fittingTitleWidth + 34, tight ? 78 : 130)
      sortMenu.frame = NSRect(x: w - pad - sortW, y: 79, width: sortW, height: 21)
      sortIcon.isHidden = tight || sortMenu.isHidden
      sortIcon.frame = NSRect(x: sortMenu.frame.minX - 20, y: 82, width: 15, height: 15)
    }
    let footH = LibraryFrame.footer(in: h)
    footer.frame = NSRect(x: 0, y: h - footH, width: w, height: footH)
    layoutFooter()
    let feed = NSRect(x: 0, y: top, width: w, height: max(60, h - footH - top))
    feedBackdrop.frame = feed
    feedScroll.frame = feedBackdrop.bounds
    feedTable.tableColumns.first?.width = max(120, feedScroll.contentSize.width)
    feedEmptyView.frame = feed
    layoutFeedEmptyState()
  }

  private func layoutFooter() {
    let w = footer.bounds.width, h = footer.bounds.height, detail = model.tool == .shelves
    let pad: CGFloat = libraryContainer.bounds.width > 780 ? 19 : 13
    footerLine.frame = NSRect(x: 0, y: 0, width: w, height: 1)
    let allW = max(selectAllButton.naturalWidth, Study.width("Deselect all", .study(12.5, 500)) + 22)
    selectAllButton.frame = NSRect(x: pad, y: ((h - 28) / 2).rounded(), width: model.allMarked ? allW : selectAllButton.naturalWidth, height: 28)
    browseButton.isHidden = !detail
    footerHint.isHidden = detail
    browseButton.frame = NSRect(x: w - pad - browseButton.naturalWidth, y: ((h - 28) / 2).rounded(), width: browseButton.naturalWidth, height: 28)
    let hintW = ceil(footerHint.attributedStringValue.size().width) + 5
    Study.place(footerHint, x: w - pad - hintW + 1, midY: h / 2, width: hintW)
  }

  private func layoutFeedEmptyState() {
    let r = feedEmptyView.bounds
    guard r.width > 0 else { return }
    let midY = floor(r.height / 2)
    feedEmptyMark.frame = NSRect(x: floor((r.width - 40) / 2), y: midY - 64, width: 40, height: 28)
    feedEmptyTitle.frame = NSRect(x: 24, y: midY - 24, width: max(0, r.width - 48), height: 20)
    let subW = min(320, r.width - 48)
    feedEmptySubtitle.frame = NSRect(x: floor((r.width - subW) / 2), y: midY, width: subW, height: 36)
    feedEmptyClearBtn.frame = NSRect(x: floor((r.width - 112) / 2), y: midY + 44, width: 112, height: 28)
  }

  private func layoutToastOverlay() {
    guard !bannerView.isHidden else { return }
    let area = workspace.bounds
    let revealW: CGFloat = bannerRevealBtn.isHidden ? 0 : max(44, ceil(bannerRevealBtn.fittingWidth))
    let textW = min(area.width - 120, ceil(bannerText.fittingSize.width) + 2)
    let toastW = min(area.width - 24, 34 + textW + (revealW > 0 ? revealW + 8 : 14))
    let toastH: CGFloat = 34
    bannerView.frame = NSRect(x: floor((area.width - toastW) / 2), y: area.height - 72 - toastH, width: toastW, height: toastH)
    bannerIcon.frame = NSRect(x: 11, y: 9, width: 16, height: 16)
    if revealW > 0 {
      bannerRevealBtn.frame = NSRect(x: toastW - revealW - 5, y: 5, width: revealW, height: 24)
    }
    bannerText.frame = NSRect(x: 33, y: 8, width: max(56, toastW - 40 - (revealW > 0 ? revealW + 4 : 0)), height: 18)
  }

  private func layoutPreviewCard() {
    let pw = previewCard.bounds.width
    let ph = previewCard.bounds.height
    guard pw > 0, ph > 0 else { return }

    previewEmptyView.frame = previewCard.bounds
    let midY = floor(ph / 2)
    previewEmptyMark.frame = NSRect(x: floor((pw - 44) / 2), y: midY - 64, width: 44, height: 30)
    previewEmptyTitle.frame = NSRect(x: 24, y: midY - 24, width: pw - 48, height: 20)
    let subW = min(300, pw - 48)
    previewEmptySubtitle.frame = NSRect(x: floor((pw - subW) / 2), y: midY, width: subW, height: 36)

    // Destination, a stage of one fixed height, the facts, then the actions: nothing here moves
    // when the clip changes. Long details scroll in their own area.
    let detail = model.tool == .shelves, window = view.bounds.height, short = window < 600
    let pad: CGFloat = detail && libraryContainer.bounds.width <= 780 ? 14 : 21
    let width = max(40, pw - pad * 2)
    let headH: CGFloat = 54, footH: CGFloat = 59
    layoutPathBar(NSRect(x: 0, y: 0, width: pw, height: headH))
    let stageH: CGFloat = detail ? min(max(0.26 * (window + 150), 100), short ? 161 : 226)
      : short ? min(max(window - 403, 110), 178) : min(max(window - 438, 144), 350)
    let stage = NSRect(x: pad, y: headH, width: width, height: min(stageH, max(60, ph - headH - footH - 150)))
    mediaStage.isFlat = !detail
    mediaStage.frame = stage
    let media = stage.insetBy(dx: 13, dy: 13), scale = view.window?.backingScaleFactor ?? 2
    model.previewBox = CGSize(width: media.width * scale, height: media.height * scale)
    layoutMedia(in: media)
    previewSpinner.frame = NSRect(x: stage.midX - 8, y: stage.midY - 8, width: 16, height: 16)

    layoutActions(NSRect(x: 0, y: ph - footH, width: pw, height: footH))
    Study.place(selectedCount, x: 0, midY: ph - footH - 8, width: pw)

    let body = NSRect(x: 0, y: stage.maxY, width: pw, height: max(0, ph - footH - (selectedCount.isHidden ? 0 : 16) - stage.maxY))
    previewDetails.frame = body
    let rowH = detailRowHeight, rowsWanted = CGFloat(detailsRowCount) * rowH
    detailsDivider.isHidden = detail || model.selectedItem == nil
    detailsDivider.frame = NSRect(x: pad, y: stage.maxY, width: width, height: 1)
    let badge: CGFloat = detailsBadge.isHidden ? 0 : 26
    var y: CGFloat
    if detail {
      Study.place(detailsNameLabel, x: pad, midY: 27, width: width)
      Study.place(detailsKindLabel, x: pad, midY: 49, width: width)
      y = 73
    } else {
      Study.place(detailsNameLabel, x: pad - 1, midY: 22, width: width - badge - 10)
      Study.place(detailsKindLabel, x: pad - 1, midY: 43, width: width - badge - 10)
      detailsBadge.frame = NSRect(x: pad + width - badge - 1, y: 18, width: badge, height: badge)
      Study.place(detailsHeading, x: pad - 2, midY: 78, width: 120)
      let moreW = detailsMoreBtn.naturalWidth
      detailsMoreBtn.frame = NSRect(x: pad + width - moreW, y: 67, width: moreW, height: 21)
      y = 94
    }
    // The shelf row keeps its place under the facts; the facts give up height first.
    let tail: CGFloat = detail ? 12 + 28 + 6 + 27 : 12 + 30
    let inset: CGFloat = detail ? 7 : 0
    // Whole rows only: a half row at the edge reads as a mistake.
    let rowsH = max(rowH, floor(min(rowsWanted, body.height - y - tail - inset * 2 - 4) / rowH) * rowH)
    if detail {
      detailsCard.frame = NSRect(x: pad, y: y, width: width, height: rowsH + inset * 2)
      y += inset
    }
    let rows = detail ? NSRect(x: pad + 13, y: y, width: width - 26, height: rowsH) : NSRect(x: pad, y: y, width: width, height: rowsH)
    if detailsRowsScroll.frame != rows { detailsRowsScroll.frame = rows }
    let doc = NSSize(width: rows.width, height: max(rowsH, rowsWanted))
    if detailsRowsDoc.frame.size != doc { detailsRowsDoc.setFrameSize(doc) }
    for (index, row) in detailRowViews.enumerated() where !row.isHidden {
      row.frame = NSRect(x: 0, y: CGFloat(index) * rowH, width: rows.width, height: rowH)
    }
    y += rowsH + inset + 12
    let addW = addToShelfBtn.naturalWidth
    addToShelfBtn.frame = NSRect(x: pad + width - addW, y: y, width: addW, height: 30)
    shelfMenu.frame = NSRect(x: pad, y: y + 1, width: max(60, width - addW - 8), height: 28)
    showInClipboardBtn.isHidden = !detail
    removeFromShelfBtn.isHidden = !detail
    showInClipboardBtn.frame = NSRect(x: pad, y: y + 34, width: showInClipboardBtn.naturalWidth, height: 27)
    let removeW = removeFromShelfBtn.naturalWidth
    removeFromShelfBtn.frame = NSRect(x: pad + width - removeW, y: y + 34, width: removeW, height: 27)
    let room = y + 30 <= body.height + 2
    shelfMenu.isHidden = !room
    addToShelfBtn.isHidden = !room
  }

  /// Utilities, a hairline, then Copy, Save and Save As, centred. Narrow panes drop the saved
  /// format first, then the icons, so every label stays whole.
  private func layoutActions(_ bar: NSRect) {
    let w = bar.width, tight = w <= 458, narrow = w <= 400
    let gap: CGFloat = tight ? 6 : 9, tool = tight ? 26.0 : 30.0, toolGap: CGFloat = tight ? 0 : 2
    for b in [copyPreviewBtn, primarySaveBtn, saveAsBtn] {
      b.fontSize = tight ? 12.5 : 13
      b.padding = narrow ? 8 : tight ? 9 : 13
      b.fontWeight = 460
    }
    copyPreviewBtn.padding += 2
    let kind = ClipSaveKind(model.picked.map(\.form)).label
    primarySaveBtn.title = narrow ? "Save" : "Save " + kind
    primarySaveBtn.setAccessibilityLabel("Save " + kind)
    let copyW = max(tight ? 76 : 90, copyPreviewBtn.naturalWidth)
    let widths = [copyW, primarySaveBtn.naturalWidth, saveAsBtn.naturalWidth]
    let tools: CGFloat = tool * 3 + toolGap * 2
    let total: CGFloat = tools + gap * 4 + 5 + widths.reduce(0, +)
    var x = max(4, ((w - total) / 2).rounded())
    let mid = bar.minY + 29
    for b in [pinButton, queueButton, lookButton] {
      b.frame = NSRect(x: x, y: mid - 15, width: tool, height: 30)
      x += tool + toolGap
    }
    x += gap - toolGap + 2
    actionRule.frame = NSRect(x: x, y: mid - 9, width: 1, height: 18)
    x += 3 + gap
    for (b, width) in zip([copyPreviewBtn, primarySaveBtn, saveAsBtn], widths) {
      b.frame = NSRect(x: x, y: mid - 16, width: width, height: 32)
      x += width + gap
    }
  }

  private func layoutMedia(in area: NSRect) {
    previewImageView.frame = imageFrame(in: area)
    let size = textSheetSize(in: area.size)
    let sheet = NSRect(x: (area.midX - size.width / 2).rounded(), y: (area.midY - size.height / 2).rounded(), width: size.width, height: size.height)
    previewTextSheet.frame = sheet
    let scroll = sheet.insetBy(dx: 1, dy: 1)
    if previewTextScroll.frame != scroll { previewTextScroll.frame = scroll }
    let textWidth = previewTextScroll.contentSize.width
    if previewTextView.frame.width != textWidth {
      // widthTracksTextView keeps the container inside the text insets.
      previewTextView.setFrameSize(NSSize(width: textWidth, height: previewTextView.frame.height))
    }
  }

  /// A page only as large as its text, up to the whole stage. Long text is not measured.
  private func textSheetSize(in area: NSSize) -> NSSize {
    guard !previewTextScroll.isHidden, let storage = previewTextView.textStorage, storage.length > 0 else { return area }
    guard storage.length <= 2_000 else { return area }
    let inset = previewTextView.textContainerInset, pad = (previewTextView.textContainer?.lineFragmentPadding ?? 5) * 2
    let extra = NSSize(width: inset.width * 2 + pad + 4, height: inset.height * 2 + 4)
    let used = storage.boundingRect(with: NSSize(width: max(40, area.width - extra.width), height: .greatestFiniteMagnitude),
                                    options: [.usesLineFragmentOrigin, .usesFontLeading])
    return NSSize(width: min(area.width, ceil(used.width) + extra.width), height: min(area.height, ceil(used.height) + extra.height))
  }

  private func layoutPathBar(_ frame: NSRect) {
    pathBar.frame = frame
    let mid = frame.height / 2, narrow = frame.width <= 400, pad: CGFloat = narrow ? 12 : 18
    let changeW = narrow ? folderChangeBtn.naturalWidth : max(72, folderChangeBtn.naturalWidth)
    let revealW = narrow ? folderRevealBtn.naturalWidth : max(72, folderRevealBtn.naturalWidth)
    let h: CGFloat = 30
    folderChangeBtn.frame = NSRect(x: frame.width - pad - changeW, y: (mid - h / 2).rounded(), width: changeW, height: h)
    folderRevealBtn.frame = NSRect(x: folderChangeBtn.frame.minX - 8 - revealW, y: (mid - h / 2).rounded(), width: revealW, height: h)
    folderIcon.frame = NSRect(x: pad, y: mid - 8, width: 16, height: 16)
    let x = folderIcon.frame.maxX + 8
    let w = min(ceil(folderPathLabel.attributedStringValue.size().width) + 6, folderRevealBtn.frame.minX - 8 - x)
    // The path shares the buttons' centre line by the middle of its capitals, not of its frame.
    let labelH = ceil(folderPathLabel.intrinsicContentSize.height), caps = folderPathLabel.font?.capHeight ?? 0
    folderPathLabel.frame = pathBar.backingAlignedRect(
      NSRect(x: x, y: mid - (folderPathLabel.firstBaselineOffsetFromTop - caps / 2), width: max(0, w), height: labelH), options: .alignAllEdgesNearest)
  }

  /// The image's actual size in points: its pixels at the display's scale.
  private func naturalImageSize() -> CGSize {
    var px = model.selectedImagePixelSize
    if px.width <= 0 || px.height <= 0, let image = model.selectedImagePreview {
      px = CGSize(width: image.width, height: image.height)
    }
    let scale = view.window?.backingScaleFactor ?? 2
    return CGSize(width: px.width / scale, height: px.height / scale)
  }

  private func imageFrame(in rect: NSRect) -> NSRect {
    let natural = naturalImageSize()
    guard natural.width > 0, natural.height > 0 else { return rect }
    // Contained, and enlarged to fill the stage the way the study does, though never past four times.
    let fit = min(rect.width / natural.width, rect.height / natural.height, 4)
    let size = NSSize(width: max(1, floor(natural.width * fit)), height: max(1, floor(natural.height * fit)))
    return NSRect(x: rect.minX + floor((rect.width - size.width) / 2), y: rect.minY + floor((rect.height - size.height) / 2), width: size.width, height: size.height)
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
    sendSearch()
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
    // Down arrow / Return move from the search field into the results.
    if commandSelector == #selector(NSResponder.moveDown(_:)) || commandSelector == #selector(NSResponder.insertNewline(_:)) {
      if browsingShelves { return collections.focusItems() }
      guard !feedTable.isHiddenOrHasHiddenAncestor else { return true } // Activity has no clip list to enter
      view.window?.makeFirstResponder(feedTable)
      if model.selectedID == nil { stepSelectionByKeyboard(1) }
      return true
    }
    if commandSelector == #selector(NSResponder.cancelOperation(_:)), !searchField.stringValue.isEmpty {
      clearSearch()
      return true
    }
    return false
  }

  // MARK: - Feed Table DataSource & Delegate

  /// Rows drag onto floating shelves and into other apps. A checked row carries every checked clip with it;
  /// several of them stay inside Orbit.
  func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
    guard feedRows.indices.contains(row), case .item(let item) = feedRows[row] else { return nil }
    let checked = model.marks.contains(item.id)
    if checked, model.refusesChangedSelection() { return nil }
    if checked, model.marks.ids.count > 1 { return ClipDrag.item(for: model.marks.ids.map(\.rawValue)) }
    return ClipDrag.item(for: item.id, in: model.store, tell: { [weak model] in model?.tell($0) })
  }

  func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                 endedAt screenPoint: NSPoint, operation: NSDragOperation) {
    ClipDrag.end(operation)
  }

  func numberOfRows(in tableView: NSTableView) -> Int {
    feedRows.count
  }

  func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
    rowHeight(for: feedRows[row])
  }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    switch feedRows[row] {
    case .item(let item):
      let id = NSUserInterfaceItemIdentifier("ClipCell")
      let cell = (tableView.makeView(withIdentifier: id, owner: self) as? FeedClipCellView) ?? {
        let v = FeedClipCellView()
        v.identifier = id
        return v
      }()
      configureFeedCell(cell, item: item, row: row)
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

  func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) { dropThumbnailLoads() }

  /// Rows come and go in one go, and a clip can change to another row: look once, when they are in place.
  private func dropThumbnailLoads() {
    guard model.loadsThumbnails, !dropsThumbnailLoads else { return }
    dropsThumbnailLoads = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      dropsThumbnailLoads = false
      var shown = Set<ItemID>()
      feedTable.enumerateAvailableRowViews { rowView, _ in
        if let id = (rowView.view(atColumn: 0) as? FeedClipCellView)?.itemID { shown.insert(id) }
      }
      model.keepThumbnailLoads(for: shown)
    }
  }

  @objc private func clickedFeedRow() {
    let row = feedTable.clickedRow
    guard row >= 0, row < feedRows.count else { return }
    if case .item(let item) = feedRows[row] {
      lastPreviewFromHover = false
      lockSelection()
      model.resetMarks()
      model.selectItem(item)
    }
  }

  private func lockSelection() {
    hoverIntentTask?.cancel()
    selectionLockedByClick = true
    if let point = pointerInWindow() { aimSample = (point, .now) }
  }

  private func pointerInWindow() -> CGPoint? {
    if let probePointer { return probePointer }
    // A bench off-screen window takes no mouse events; the real pointer must not drive its hover.
    if LibraryWindow.benchOffscreen { return nil }
    return view.window?.mouseLocationOutsideOfEventStream
  }

  private var previewCardInWindow: CGRect {
    previewCard.convert(previewCard.bounds, to: nil)
  }

  private func stepSelectionByKeyboard(_ delta: Int) {
    let itemIndices = feedRows.indices.filter {
      if case .item = feedRows[$0] { return true }
      return false
    }
    guard !itemIndices.isEmpty else { return }
    let currentPos = itemIndices.firstIndex { idx in
      if case .item(let item) = feedRows[idx] { return item.id == model.selectedID }
      return false
    }
    if delta > 0, let currentPos, currentPos == itemIndices.count - 1, model.nextCursor != nil || model.workspaceOffset != nil {
      model.loadMore()
      return
    }
    let nextPos: Int
    if let currentPos {
      nextPos = max(0, min(itemIndices.count - 1, currentPos + delta))
    } else if let next = model.nextInPlace, let gap = itemIndices.firstIndex(where: {
      if case .item(let item) = feedRows[$0] { return item.id == next }
      return false
    }) {
      // Right after a delete nothing is chosen: Down takes the clip that is in its place now, Up the one above.
      // After the last row that clip is already the one above.
      let up = model.nextIsAbove ? gap : gap - 1
      nextPos = max(0, min(itemIndices.count - 1, delta > 0 ? up + 1 : up))
    } else {
      nextPos = delta > 0 ? 0 : itemIndices.count - 1
    }
    let rowIdx = itemIndices[nextPos]
    if case .item(let item) = feedRows[rowIdx] {
      // Keyboard navigation stays instant with zero animation (emil-design-eng).
      lastPreviewFromHover = false
      lockSelection()
      model.selectItem(item)
      feedTable.scrollRowToVisible(rowIdx)
    }
  }

  /// The clip under the pointer while its rest timer is still running, else nil.
  private func restingHoverItemID() -> ItemID? {
    guard let task = hoverIntentTask, !task.isCancelled, let row = hoveredRowIndex,
          row >= 0, row < feedRows.count, case .item(let item) = feedRows[row] else { return nil }
    return item.id
  }

  private func handleFeedHover(_ row: Int?) {
    let previous = hoveredRowIndex
    hoveredRowIndex = row
    for idx in [previous, row].compactMap({ $0 }) where idx >= 0 && idx < feedRows.count {
      if case .item(let item) = feedRows[idx],
         let cell = feedTable.view(atColumn: 0, row: idx, makeIfNecessary: false) as? FeedClipCellView {
        cell.updateInteraction(selected: model.selectedID == item.id, hovered: hoveredRowIndex == idx)
      }
    }
    hoverIntentTask?.cancel()
    let point = pointerInWindow()
    guard let row, row >= 0, row < feedRows.count else {
      // Off the rows: nothing to aim from when the pointer comes back.
      aimSample = nil
      return
    }
    guard case .item(let item) = feedRows[row], model.selectedID != item.id else {
      if let point { aimSample = (point, .now) }
      // Back on the shown clip: a hover preview still loading for another row must not land.
      if case .item = feedRows[row] { model.cancelPendingHoverPreview() }
      return
    }
    let mode = HoverPreviewMode.current
    // With clips checked, only a click or a key moves the focus, so the actions never shift.
    guard mode != .off, model.marks.isEmpty else { return }
    guard !(isRefreshingHoverAfterReload && selectionLockedByClick && item.id != hoverRestingItemAtReload) else {
      if let point { aimSample = (point, .now) }
      return
    }
    // Instant previews at once unless a click chose the current clip; then, like Gentle, the
    // pointer must rest on another row first (which ends the lock).
    if mode == .instant, !selectionLockedByClick {
      previewFromHover(item)
      return
    }
    // Rest timer, re-armed on every row change: rows crossed on the way to the preview pane are
    // skipped, a row the pointer stays on is previewed.
    if let point { _ = isAimingAtPreview(point) } // records this sample
    hoverIntentTask = Task { [weak self] in
      var last = point
      while true {
        try? await Task.sleep(for: HoverPreviewMode.restDelay)
        guard !Task.isCancelled, let self, self.hoveredRowIndex == row,
              row < self.feedRows.count, case .item(let current) = self.feedRows[row] else { return }
        let now = self.pointerInWindow()
        let moved = now.flatMap { n in last.map { hypot(n.x - $0.x, n.y - $0.y) } } ?? 0
        if moved > 2, let now, self.isAimingAtPreview(now) {
          last = now
          continue
        }
        self.selectionLockedByClick = false
        self.hoverIntentTask = nil
        self.previewFromHover(current)
        return
      }
    }
  }

  /// Aim is judged from the pointer's last sample (under half a second old), never from where it
  /// settled long ago: a stale anchor made every rightward drift look like aiming, and hover
  /// seemed stuck.
  private func isAimingAtPreview(_ point: CGPoint) -> Bool {
    defer { aimSample = (point, .now) }
    guard let sample = aimSample, ContinuousClock.now - sample.time < .milliseconds(450) else { return false }
    return HoverAim.isAiming(from: sample.point, to: point, target: previewCardInWindow)
  }

  private func previewFromHover(_ item: ItemSummary) {
    lastPreviewFromHover = true
    model.hoverItem(item)
  }

  private func contextMenu(forRow row: Int) -> NSMenu? {
    guard row >= 0, row < feedRows.count, case .item(let item) = feedRows[row] else { return nil }
    if model.marks.count > 1, model.marks.contains(item.id) { return buildSelectionMenu() }
    return buildMenu(for: item)
  }

  /// Every command names how many clips it will act on.
  ///
  /// A sort keeps the checks while its first page loads. Then the commands show disabled under a
  /// line that says why: the menu never opens empty, and VoiceOver reads something.
  func buildSelectionMenu() -> NSMenu {
    let marks = model.marks.marks, token = model.viewToken, n = marks.count
    let key = n > 1 ? model.currentViewKey : nil
    let menu = NSMenu()
    menu.autoenablesItems = false
    if key == nil {
      menu.addItem(disabledMenuItem(n > 1 ? "Loading clips…" : OrbitLibraryViewController.selectionChanged))
      menu.addItem(.separator())
    }
    // Select All can finish or a refresh can prune marks while AppKit tracks this menu.
    // Never reinterpret its command as an action on a different set or the focused row.
    // A refused command says so, as a checked command refused after it started does.
    let target: () -> LibraryViewModel? = { [weak model] in
      guard let model else { NSSound.beep(); return nil }
      guard let key, model.viewToken == token, model.currentViewKey == key, model.marks.marks == marks else {
        model.showBanner(OrbitLibraryViewController.selectionChanged, revealURL: nil, isError: true)
        return nil
      }
      return model
    }
    let over = model.overLimit
    if key != nil, over {
      menu.addItem(disabledMenuItem("Copy, Save, Delete and Add to Queue take up to \(ClipBundle.limit.formatted(.number)) clips"))
      menu.addItem(.separator())
    }
    func command(_ title: String, limited: Bool = true, _ action: @escaping () -> Void) -> NSMenuItem {
      key == nil || (limited && over) ? disabledMenuItem(title) : makeMenuItem(title, action: action)
    }
    let kind = ClipSaveKind(marks.map(\.form))
    if ClipSaveKind.canCopy(marks.map(\.form)) {
      menu.addItem(command("Copy \(n) Clips") { target()?.copyPicked() })
    }
    menu.addItem(command("Save \(n) Clips to \(kind == .text ? ".txt" : "ZIP")") {
      guard target() != nil else { return }
      Task { await target()?.savePicked() }
    })
    let add = disabledMenuItem("Add \(n) Clips to Shelf")
    if key != nil {
      let shelves = NSMenu()
      for shelf in OrbitWorkspace.shared.data.shelves {
        shelves.addItem(makeMenuItem(shelf.label) { target()?.addPicked(to: shelf.id) })
      }
      add.submenu = shelves
      add.isEnabled = true
    }
    menu.addItem(add)
    menu.addItem(command("Add \(n) Clips to Queue") { target()?.queuePicked() })
    if model.tool == .shelves {
      menu.addItem(command("Remove \(n) Clips from Shelf", limited: false) { target()?.removePickedFromShelf() })
    }
    menu.addItem(.separator())
    menu.addItem(command("Delete \(n) Clips") { target()?.deletePicked() })
    return menu
  }

  /// What a checked command says when the checks or the view changed before it ran.
  static let selectionChanged = "Selection changed. Check the clips and try again."

  private func disabledMenuItem(_ title: String) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    item.isEnabled = false
    return item
  }

  private func buildMenu(for item: ItemSummary) -> NSMenu {
    let menu = NSMenu()
    menu.addItem(makeMenuItem("Copy") { [weak self] in self?.model.copy(item) })
    if item.panel == .text {
      menu.addItem(makeMenuItem("Copy as Plain Text") { [weak self] in self?.model.copy(item, plainText: true) })
      if ClipForm(item) == .text {
        let changes = NSMenu()
        for change in TextChange.allCases {
          changes.addItem(change.isOffered(for: item)
            ? makeMenuItem(change.menuTitle) { [weak self] in self?.model.copyChanged(item, change) }
            : disabledMenuItem(change.menuTitle))
        }
        let changed = NSMenuItem(title: "Copy Changed", action: nil, keyEquivalent: "")
        changed.submenu = changes
        menu.addItem(changed)
      }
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
    let hub = OrbitWorkspace.shared
    let id = item.id.rawValue
    let shelves = NSMenu()
    for shelf in hub.data.shelves {
      let entry = makeMenuItem(shelf.label) { hub.update { $0.add(id, to: shelf.id) } }
      entry.state = shelf.ids.contains(id) ? .on : .off
      shelves.addItem(entry)
    }
    shelves.addItem(.separator())
    shelves.addItem(makeMenuItem("New Shelf…") { hub.editShelf(adding: id) })
    let add = NSMenuItem(title: "Add to Shelf", action: nil, keyEquivalent: "")
    add.submenu = shelves
    menu.addItem(add)
    if model.tool == .shelves, let current = hub.data.current {
      if item.representationTypes.contains(PasteboardTypes.fileURL) {
        menu.addItem(makeMenuItem("Reveal in Finder") { [weak self] in self?.model.handleShelfFile(item, action: .reveal) })
        menu.addItem(makeMenuItem("Save a Copy…") { [weak self] in self?.model.handleShelfFile(item, action: .save) })
        menu.addItem(makeMenuItem("AirDrop…") { [weak self] in self?.model.handleShelfFile(item, action: .airDrop) })
      } else if item.panel == .images {
        menu.addItem(makeMenuItem("Convert to PNG…") { [weak self] in self?.model.convertShelfImage(item, to: .png) })
        menu.addItem(makeMenuItem("Convert to JPEG…") { [weak self] in self?.model.convertShelfImage(item, to: .jpeg) })
      }
      let move = NSMenuItem(title: "Move to Shelf", action: nil, keyEquivalent: "")
      let destinations = NSMenu()
      for shelf in hub.data.shelves where shelf.id != current.id {
        destinations.addItem(makeMenuItem(shelf.label) {
          hub.update { $0.moveItem(id, from: current.id, to: shelf.id) }
        })
      }
      if !destinations.items.isEmpty { move.submenu = destinations; menu.addItem(move) }
      menu.addItem(makeMenuItem("Remove from Shelf") {
        hub.update { record in
          if let i = record.shelves.firstIndex(where: { $0.id == current.id }) {
            record.shelves[i].ids.removeAll { $0 == id }
          }
        }
      })
    }
    if hub.data.queue.contains(id) {
      menu.addItem(makeMenuItem("Remove from Queue") { hub.editQueue { $0.removeAll { $0 == id } } })
      if model.tool == .queue {
        for (title, delta) in [("Move Earlier", -1), ("Move Later", 1)] {
          menu.addItem(makeMenuItem(title) {
            hub.editQueue { queue in
              if let i = queue.firstIndex(of: id), queue.indices.contains(i + delta) { queue.swapAt(i, i + delta) }
            }
          })
        }
      }
    } else {
      menu.addItem(makeMenuItem("Add to Queue") { hub.editQueue { if !$0.contains(id) { $0.append(id) } } })
    }
    menu.addItem(.separator())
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

  // MARK: - Bench-only driving (screenshots of synthetic data; see `LibraryWindow.benchDrive`)

  /// Drops the shown image and any pending zoom decode, so nothing image-sized stays resident.
  private func clearZoomImage() {
    model.cancelImageResolution()
    previewImageView.setImage(nil, pixelSize: .zero)
    shownImageItemID = nil
  }

  func benchZoom(_ steps: CGFloat) {
    for _ in 0..<max(0, Int(steps)) { _ = previewImageView.accessibilityPerformIncrement() }
  }

  func benchSelect(index: Int) {
    guard model.items.indices.contains(index) else { return }
    lastPreviewFromHover = false
    lockSelection()
    model.selectItem(model.items[index])
  }

  func benchScrollFeedToEnd() {
    guard !feedRows.isEmpty else { return }
    feedTable.scrollRowToVisible(feedRows.count - 1)
  }

  func benchExpandDetails(_ expanded: Bool) {
    detailsExpanded = expanded
    syncPreviewPane()
  }

  func benchSelectFirst(images: Bool) {
    guard let item = model.items.first(where: { ($0.panel == .images) == images }) else { return }
    lastPreviewFromHover = false
    lockSelection()
    model.selectItem(item)
  }

  func teardown() {
    let center = NotificationCenter.default
    windowObservers.forEach { center.removeObserver($0) }
    windowObservers.removeAll()
    (view as? LibraryRootKeyView)?.onWindowChange = nil
    backdrop.setActive(false)
    sidebarPointer.onPointer = nil
    hoverIntentTask?.cancel()
    spinnerDelayTask?.cancel()
    spinnerDelayTask = nil
    coldLoadingTask?.cancel()
    coldLoadingTask = nil
    staggerSeen.removeAll()
    model.onChange = nil
    model.onUndoAnnouncement = nil
    feedTable.onHoverRow = nil
    feedTable.onContextMenuForRow = nil
    feedTable.onArrowStep = nil
    feedTable.onCopySelected = nil
    feedTable.onDeleteSelected = nil
    feedTable.dataSource = nil
    feedTable.delegate = nil
    feedTable.enumerateAvailableRowViews { rowView, _ in
      (rowView.view(atColumn: 0) as? FeedClipCellView)?.clearResources()
    }
    for button in [bannerRevealBtn, searchClearBtn] {
      button.cancelFeedback()
    }
    feedTable.onQuickLook = nil
    feedTable.onToggleMark = nil
    feedTable.onShowMenu = nil
    feedTable.onMarkAll = nil
    quickLook?.removeFromSuperview()
    quickLook = nil
    madeCollections?.forget()
    madePinsQueue?.forget()
    madeSessions?.close()
    OrbitWorkspace.shared.onLibraryChange = nil
    feedRows.removeAll()
    feedTable.reloadData()
    backdrop.removeFromSuperview()
    previewImageView.onNeedsResolution = nil
    clearZoomImage()
    detailRowViews.forEach { $0.clear() }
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
