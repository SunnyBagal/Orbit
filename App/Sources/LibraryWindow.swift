import AppKit
import ClipCore
import Darwin
import ImageIO
import os
import QuartzCore
import UniformTypeIdentifiers

/// Top-level section displayed in the Orbit Library window.
enum LibrarySection: Equatable {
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
    onDeleted: @escaping (ItemID) -> Void = { _ in }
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
        deleteUndoWindow: Self.deleteUndoWindow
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
      window.title = "Orbit"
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
        model?.selectSection(.library)
        model?.reloadAll()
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
  /// being typed on the Settings page.
  private func applyCurrentDesign() {
    guard let window, let model, let old = viewController else { return }
    let size = window.contentView?.bounds.size ?? window.contentLayoutRect.size
    let entry = old.takeSettingsEntry()
    old.teardown()
    let vc = OrbitLibraryViewController(model: model)
    vc.view.frame = NSRect(origin: .zero, size: size)
    LibraryTheme.current.style(window)
    window.contentViewController = vc
    window.setContentSize(size)
    viewController = vc
    if model.activeSection == .settings { model.openSettingsSection() }
    model.reloadAll()
    if let entry {
      window.layoutIfNeeded() // the first layout builds the fields again
      vc.restoreSettingsEntry(entry)
    }
    if !OrbitMotion.reduceMotion {
      OrbitMotion.animateEntrance(vc.view.layer, fromOpacity: 0.35, duration: 0.15, timing: OrbitMotion.easeOut)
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

  private final class PendingLibraryDelete {
    let ids: [ItemID]
    let storeToken: Int
    let userDeleteToken: Int?
    let previousSelectedID: ItemID?
    var timerTask: Task<Void, Never>?
    var finalized = false

    init(ids: [ItemID], storeToken: Int, userDeleteToken: Int?, previousSelectedID: ItemID?) {
      self.ids = ids
      self.storeToken = storeToken
      self.userDeleteToken = userDeleteToken
      self.previousSelectedID = previousSelectedID
    }
  }

  enum ChangeKind {
    case layout
    case feed
    case feedAppMetadata
    case feedLoadingStarted
    case feedAppended(addedCount: Int)
    case loadMoreState
    case preview
    case sidebar
    case sidebarSelection
    case banner
    case thumbnail(ItemID)
  }

  private let store: ClipStore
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
  var canUndoDelete: Bool { pendingDelete.map { !$0.finalized } ?? false }
  var onUndoAnnouncement: ((String) -> Void)?

  var onChange: ((ChangeKind) -> Void)?

  var activeSection: LibrarySection {
    didSet { if activeSection != oldValue { onChange?(.layout) } }
  }
  var scope: LibraryScope = .all
  var query = ""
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
  /// Rows the last `loadMore` added; the feed staggers them in once, then clears this.
  var appendedByLoadMore: Set<ItemID> = []
  var stats: LibraryStats?
  var selectedID: ItemID?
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
  private var hoverDebounceTask: Task<Void, Never>?
  /// A hover preview is loading (the shown clip swaps only when it arrives).
  private var hoverLoadPending = false
  private var searchDebounceTask: Task<Void, Never>?
  private var appLookupTask: Task<Void, Never>?
  private var bannerTask: Task<Void, Never>?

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
    deleteUndoWindow: TimeInterval = 0
  ) {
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

  /// Synchronously adopts an already-completed initial page before `loadView()` -> `syncAll()`.
  /// Never blocks: returns `false` if the background fetch is still running.
  func adoptReadyInitialPage(_ prefetch: InitialPagePrefetch) -> Bool {
    guard let completed = prefetch.readyPage() else { return false }
    isLoadingPage = false
    isLoadingMore = false
    guard let loaded = completed else { return true }
    items = loaded.items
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
  func removeDeletedItem(_ id: ItemID) {
    removeDeletedItems([id])
  }

  func removeDeletedItems(_ ids: [ItemID]) {
    guard !ids.isEmpty else { return }
    let removedSet = Set(ids)
    destructiveGeneration &+= 1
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
    for id in removedSet {
      thumbnailTasks.removeValue(forKey: id)?.cancel()
      locationTasks.removeValue(forKey: id)?.cancel()
      let key = id.rawValue as NSString
      textPreviewCache.removeObject(forKey: key)
      imagePreviewCache.removeObject(forKey: key)
      thumbnailCache.removeObject(forKey: key)
      imagePixelSizes.removeValue(forKey: id)
      factsCache.removeValue(forKey: id)
      locationCache.removeValue(forKey: id)
    }
    items.removeAll { removedSet.contains($0.id) }
    if selectedRemoved {
      cancelImageResolution()
      selectedImagePixelSize = .zero
      selectItem(nil)
    }
    onChange?(.feed)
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
    items.removeAll()
    nextCursor = nil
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
    scheduleRefresh()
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
      onChange?(.sidebarSelection)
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

  func loadFirstPage(
    keepingLoadedCount: Bool = false,
    reloadStatsAfter: Bool = false,
    joining prefetch: InitialPagePrefetch? = nil
  ) {
    pageTask?.cancel()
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
    // libraryPage clamps to 200 rows; beyond that the reload keeps the first 200.
    let limit = keepingLoadedCount ? min(max(50, items.count), 200) : 50
    // Start SQLite work immediately off-main without waiting for a MainActor task hop.
    let fetchTask: Task<LibraryPage?, Never>? = prefetch == nil
      ? Task.detached(priority: .userInitiated) {
          try? store.libraryPage(filter: filter, after: nil, limit: limit)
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
      if let loaded {
        items = loaded.items
        nextCursor = loaded.next
        resolveApps(for: loaded.items.compactMap(\.sourceApp))
        if let selectedID, !containsItem(selectedID) {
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
      if statsReloadOwed || stats == nil {
        loadStats()
      }
    }
  }

  func loadMore() {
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
      }
      onChange?(.feedAppended(addedCount: addedCount))
    }
  }

  func loadStats() {
    statsReloadOwed = false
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

  func selectItem(_ item: ItemSummary?) {
    if let item, !containsItem(item.id) { return }
    hoverDebounceTask?.cancel()
    detailTask?.cancel()
    hoverLoadPending = false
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
    let isImage = item.panel == .images
    detailTask = Task { [weak self] in
      if isImage {
        let decoded: (CGImage, CGSize, ClipFacts)? = await Task.detached(priority: .userInitiated) {
          // Decode from the payload file: the multi-MB original is never loaded into memory.
          Self.decodeImage(store: store, id: id, maxPixelSize: 1_200)
        }.value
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
        selectedTextPreview = resolved
        onChange?(.preview)
      }
    }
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
        let image: CGImage? = await Task.detached(priority: .utility) {
          if asDocument { return DocumentIcon.make(for: item) }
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

  /// `onCopied` runs only if something was copied. When the caller shows its own confirmation
  /// (a check flash) and the write succeeded with no notice, no toast is raised on top of it.
  /// Menu and keyboard copies pass nil and still get the short toast.
  func copy(_ item: ItemSummary, plainText: Bool = false, onCopied: (@MainActor () -> Void)? = nil) {
    guard containsItem(item.id) else { return }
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
        onStoreMutated()
        reloadAll()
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
      storeToken = try store.stageDelete(ids)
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
    guard let pending = pendingDelete, !pending.finalized else { return false }
    pending.finalized = true
    pending.timerTask?.cancel()
    pending.timerTask = nil
    pendingDelete = nil
    if let token = pending.userDeleteToken {
      userDeletes?.clearFlusher(token)
    }
    if statusBanner?.isUndoDelete == true { clearBanner() }

    let restored: [ItemID]
    do {
      restored = try store.undoStagedDelete(token: pending.storeToken)
    } catch {
      let failure = StorageFailure(error)
      let deferred = pending.userDeleteToken.map { userDeletes?.end($0, failure: failure) ?? false } ?? false
      if !deferred {
        showBanner("Couldn't undo the delete. Try again.", revealURL: nil, isError: true)
      }
      return false
    }
    if let token = pending.userDeleteToken {
      _ = userDeletes?.end(token, failure: nil)
    }
    guard !restored.isEmpty else { return false }
    selectedID = pending.previousSelectedID ?? pending.ids.first
    onStoreMutated()
    reloadAll()
    let notice = restored.count == 1 ? "Restored clip" : "Restored \(restored.count) clips"
    onUndoAnnouncement?(notice)
    return true
  }

  private func commitPendingDeleteNow(_ pending: PendingLibraryDelete) {
    guard !pending.finalized else { return }
    pending.finalized = true
    pending.timerTask?.cancel()
    pending.timerTask = nil
    if pendingDelete === pending { pendingDelete = nil }
    if let token = pending.userDeleteToken {
      userDeletes?.clearFlusher(token)
    }
    if statusBanner?.isUndoDelete == true { clearBanner() }

    let store = self.store
    let deletes = self.userDeletes
    let onStoreMutated = self.onStoreMutated
    let onDeleted = self.onDeleted
    let storeToken = pending.storeToken
    let ids = pending.ids
    let userDeleteToken = pending.userDeleteToken
    let previousSelectedID = pending.previousSelectedID
    let committed: @MainActor @Sendable () -> Void = {
      for id in ids { onDeleted(id) }
    }
    // Keep commit alive even if the Library window closes before SQLite finishes.
    Task { [weak self] in
      let failure: StorageFailure? = await Task.detached(priority: .userInitiated) {
        do {
          _ = try store.commitStagedDelete(token: storeToken, onCommit: {
            DispatchQueue.main.async { committed() }
          })
          return nil
        } catch { return StorageFailure(error) }
      }.value
      let ok = failure == nil
      let deferred = userDeleteToken.map { deletes?.end($0, failure: failure) ?? false } ?? false
      if !ok && !deferred {
        _ = await Task.detached(priority: .userInitiated) {
          try? store.undoStagedDelete(token: storeToken)
        }.value
      }
      onStoreMutated()
      guard let self else { return }
      if !ok && !deferred {
        if let prev = previousSelectedID { self.selectedID = prev }
        self.reloadAll()
        self.showBanner("Couldn't delete the clip. Try again.", revealURL: nil, isError: true)
      } else if ok {
        self.reloadAll()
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
    let token = deletes?.begin()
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
            try store.delete(ids[0], onCommit: { DispatchQueue.main.async { committed() } })
          } else {
            try store.delete(ids, onCommit: { DispatchQueue.main.async { committed() } })
          }
          return nil
        } catch { return StorageFailure(error) }
      }.value
      let ok = failure == nil
      // During a quit a failure becomes the next launch's notice instead of a banner.
      let deferred = token.map { deletes?.end($0, failure: failure) ?? false } ?? false
      guard let self else { return }
      // A thrown delete did not commit. Rewrites are batched separately; only
      // success removes the rows locally, before either refresh can fail.
      for id in ids {
        let key = id.rawValue as NSString
        textPreviewCache.removeObject(forKey: key)
        imagePreviewCache.removeObject(forKey: key)
        thumbnailCache.removeObject(forKey: key)
      }
      if ok { committed() }
      onStoreMutated()
      reloadAll()
      if ok {
        showBanner(isSingle ? "Deleted clip" : "Deleted \(ids.count) clips", revealURL: nil, isError: false)
      } else if !deferred {
        showBanner(
          isSingle ? "Couldn't delete the clip. Try again." : "Couldn't delete the clips. Try again.",
          revealURL: nil,
          isError: true
        )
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
        showBanner("Couldn't write the file. Try another folder.", revealURL: nil, isError: true)
      }
    }
  }

  /// Exports the current view's text clips, including pages not loaded yet, to one `0600` `.txt` file.
  @discardableResult
  func exportCurrentViewToSecureText() async -> URL? {
    let filter = LibraryFilter(scope: scope, query: query)
    let directory = settings.resolvedSecureTextExportDirectory
    let label = scopeHeading
    let store = self.store
    enum ExportOutcome: Sendable {
      case empty
      case exported(URL, Int)
      case failed
    }
    let outcome: ExportOutcome = await Task.detached(priority: .userInitiated) {
      do {
        var textItems: [ItemSummary] = []
        var cursor: PageCursor?
        repeat {
          let page = try store.libraryPage(filter: filter, after: cursor, limit: 200)
          let remaining = 5_000 - textItems.count
          if remaining > 0 {
            textItems.append(contentsOf: page.items.lazy.filter { $0.panel == .text }.prefix(remaining))
          }
          cursor = page.next
        } while cursor != nil && textItems.count < 5_000
        guard let written = try Self.writeSecureTextExport(of: textItems, from: store, into: directory, label: label) else {
          return .empty
        }
        return .exported(written.url, written.count)
      } catch {
        return .failed
      }
    }.value
    switch outcome {
    case .empty:
      showBanner("No text clips here. Pick a view with some.", revealURL: nil, isError: true)
      return nil
    case .exported(let url, let count):
      showBanner("Exported \(count) clips to \(url.lastPathComponent)", revealURL: url, isError: false)
      return url
    case .failed:
      showBanner("Couldn't export. Try another folder.", revealURL: nil, isError: true)
      return nil
    }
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
      showBanner("Couldn't save the image. Try another folder.", revealURL: nil, isError: true)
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
    if let pending = pendingDelete, !pending.finalized {
      commitPendingDeleteNow(pending)
    }
    onChange = nil
    onUndoAnnouncement = nil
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
    stats = nil
    statsReloadOwed = false
  }

  /// `hold` is how long the toast stays. Quick confirmations pass a short hold; deletes, errors,
  /// notices and Reveal toasts keep the 5 s default so the person has time to read or act.
  private func showBanner(_ message: String, revealURL: URL?, isError: Bool, hold: TimeInterval = 5) {
    showBanner(message, action: revealURL.map(BannerAction.reveal), isError: isError, hold: hold, announcement: nil)
  }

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

  /// Decodes the selected image at the size the zoom view asks for (capped), off the main thread.
  /// Only the newest request survives; `completion` runs on the main actor and only while the
  /// same item is still selected, so a stale decode never lands on a newer selection.
  func decodeSelectedImage(maxPixelSize: Int, completion: @escaping @MainActor (ItemID, CGImage) -> Void) {
    resolutionTask?.cancel()
    guard let id = selectedID else { return }
    let store = self.store
    let pixels = max(64, min(maxPixelSize, Self.maxZoomDecodePixels))
    resolutionTask = Task { [weak self] in
      let decoded = await Task.detached(priority: .userInitiated) {
        Self.decodeImage(store: store, id: id, maxPixelSize: pixels)
      }.value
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

  private nonisolated static func decodeImage(store: ClipStore, id: ItemID, maxPixelSize: Int) -> (CGImage, CGSize, ClipFacts)? {
    guard let preview = try? store.previewSource(id) else { return nil }
    let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
    let source: CGImageSource?
    if let url = preview.imageURL {
      source = CGImageSourceCreateWithURL(url as CFURL, uncached)
    } else if let data = preview.imageData {
      source = CGImageSourceCreateWithData(data as CFData, uncached)
    } else {
      source = nil
    }
    guard let source, let image = downsampleImage(source, maxPixelSize: maxPixelSize) else { return nil }
    var size = CGSize(width: image.width, height: image.height)
    if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
       let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int {
      let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
      size = (5...8).contains(orientation) ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }
    return (image, size, imageFacts(source, byteCount: preview.byteCount))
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

/// One Information row in the preview's details: label left in the secondary colour, value right,
/// a hairline under it (Finder's column-view preview).
private final class PreviewDetailRowView: NSView {
  private let keyLabel = NSTextField(labelWithString: "")
  private let valueLabel = NSTextField(labelWithString: "")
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
    keyLabel.font = .systemFont(ofSize: LibraryTokens.type.meta + 0.5)
    keyLabel.textColor = LibraryPalette.subtleText
    valueLabel.font = .monospacedDigitSystemFont(ofSize: LibraryTokens.type.meta + 0.5, weight: .regular)
    valueLabel.textColor = LibraryPalette.primaryText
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
    tooltip: String? = nil, dimmed: Bool = false, action: (() -> Void)? = nil, actionName: String? = nil
  ) {
    keyLabel.stringValue = label
    valueLabel.stringValue = value
    valueLabel.textColor = dimmed ? LibraryPalette.mutedText : (action != nil ? LibraryPalette.accent : LibraryPalette.primaryText)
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
  private let iconView = CGImageLayerView(gravity: .resizeAspect, cornerRadius: 3)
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
    setAccessibilityElement(false)
    wantsLayer = true
    layerContentsRedrawPolicy = .never

    if let bundled {
      bundled.isTemplate = true
      imageView.image = bundled
      imageView.contentTintColor = LibraryPalette.primaryText
      imageView.imageScaling = .scaleProportionallyDown
      imageView.setAccessibilityElement(false)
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
    moon.fillColor = LibraryPalette.primaryText.cgColor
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
  override var acceptsFirstResponder: Bool { isEnabled && !ownedByKeyGroup }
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

  private func applyColors() {
    layer?.backgroundColor = LibraryPalette.sidebarSelectedFill.cgColor
    layer?.cornerRadius = LibraryTokens.radii.row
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
  /// The scope this row selects, so focus can return to it after the sidebar is rebuilt.
  var scopeTarget: LibraryScope?
  /// Roving Tab stop: the sidebar list is one Tab stop (its selected row), like a source list.
  var isListTabStop = false
  /// A standalone row (Settings) is a Tab stop under Full Keyboard Access, like a button.
  var isButtonTabStop = false
  private let iconView = NSImageView()
  private let appIconLayer = CGImageLayerView(gravity: .resizeAspect, cornerRadius: 4)
  private let titleField = NSTextField(labelWithString: "")
  private let countField = NSTextField(labelWithString: "")
  private let shortcutField = NSTextField(labelWithString: "")
  let titleText: String
  private let symbolName: String?
  private let hasAppIcon: Bool
  private let countValue: Int?
  private var isSelected = false
  private var usesSharedPill = false
  private var isHovered = false

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  init(
    title: String,
    symbol: String? = nil,
    appIcon: CGImage? = nil,
    count: Int? = nil,
    shortcutHint: String? = nil,
    selected: Bool,
    usesSharedPill: Bool = false
  ) {
    self.titleText = title
    self.symbolName = symbol
    self.hasAppIcon = appIcon != nil
    self.countValue = count
    self.isSelected = selected
    self.usesSharedPill = usesSharedPill
    super.init(frame: .zero)
    wantsLayer = true
    layerContentsRedrawPolicy = .never

    if let appIcon {
      appIconLayer.setImage(appIcon)
      addSubview(appIconLayer)
    } else if let symbol, let raw = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
      // Notion-sized icons: a clear glyph with some weight, not a hairline.
      let config = NSImage.SymbolConfiguration(pointSize: Self.symbolPointSize, weight: selected ? .semibold : .medium)
      iconView.image = raw.withSymbolConfiguration(config) ?? raw
      iconView.imageScaling = .scaleProportionallyDown
      addSubview(iconView)
    }

    titleField.lineBreakMode = .byTruncatingTail
    titleField.usesSingleLineMode = true
    addSubview(titleField)

    if let count, count > 0 {
      countField.stringValue = count.formatted(.number)
      countField.font = .monospacedDigitSystemFont(ofSize: LibraryTokens.type.meta, weight: .regular)
      countField.alignment = .right
      addSubview(countField)
    } else if let shortcutHint, !shortcutHint.isEmpty {
      shortcutField.stringValue = shortcutHint
      shortcutField.font = .systemFont(ofSize: LibraryTokens.type.meta, weight: .regular)
      shortcutField.textColor = LibraryPalette.mutedText
      shortcutField.alignment = .right
      addSubview(shortcutField)
    }

    applyTextColors()
    applyStyle(animated: false)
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
    let radius = LibraryTokens.radii.row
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
    if let countValue, countValue > 0 { return "\(titleText), \(countValue) clips" }
    return titleText
  }
  override func isAccessibilitySelected() -> Bool { isSelected }
  override func accessibilityPerformPress() -> Bool {
    onPress?()
    return true
  }

  /// Sidebar proportions after Notion's: ~14–15 pt labels, ~20 pt icons, 30–32 pt rows.
  static let labelSize: CGFloat = 14
  static let symbolPointSize: CGFloat = 15
  static let iconSide: CGFloat = 20
  static let iconX: CGFloat = 10

  private func applyTextColors() {
    let color: NSColor = isSelected || isHovered ? LibraryPalette.primaryText : LibraryPalette.sidebarInactiveText
    titleField.attributedStringValue = NSAttributedString(
      string: titleText,
      attributes: [
        .font: NSFont.systemFont(ofSize: Self.labelSize, weight: isSelected ? .medium : .regular),
        .foregroundColor: color,
      ]
    )
    iconView.contentTintColor = isSelected ? LibraryPalette.accent : (isHovered ? LibraryPalette.subtleText : LibraryPalette.sidebarInactiveIcon)
    countField.textColor = LibraryPalette.mutedText
  }

  /// Whether the row is drawn with the hover fill (probes).
  var showsHoverFill: Bool { layer?.backgroundColor == LibraryPalette.hoverFill.cgColor }

  private func applyStyle(animated: Bool) {
    let showSelfFill = isSelected && !usesSharedPill
    let bg: NSColor = showSelfFill
      ? LibraryPalette.sidebarSelectedFill
      : (isHovered && !isSelected ? LibraryPalette.hoverFill : .clear)
    CATransaction.begin()
    CATransaction.setDisableActions(!animated || OrbitMotion.reduceMotion)
    CATransaction.setAnimationDuration(isHovered ? 0.10 : 0.16)
    CATransaction.setAnimationTimingFunction(OrbitMotion.easeOut)
    layer?.backgroundColor = bg.cgColor
    layer?.cornerRadius = LibraryTokens.radii.row
    layer?.cornerCurve = .continuous
    CATransaction.commit()
  }

  override func layout() {
    super.layout()
    let w = bounds.width
    let h = bounds.height
    let iconSide = Self.iconSide
    let iconX = Self.iconX
    iconView.frame = NSRect(x: iconX, y: floor((h - iconSide) / 2), width: iconSide, height: iconSide)
    appIconLayer.frame = NSRect(x: iconX, y: floor((h - iconSide) / 2), width: iconSide, height: iconSide)

    var trailing: CGFloat = 8
    if countField.superview != nil {
      let cw = max(24, ceil(countField.fittingSize.width) + 2)
      countField.frame = NSRect(x: w - 10 - cw, y: floor((h - 15) / 2), width: cw, height: 15)
      trailing = cw + 16
    } else if shortcutField.superview != nil {
      let sw = max(24, ceil(shortcutField.fittingSize.width) + 2)
      shortcutField.frame = NSRect(x: w - 10 - sw, y: floor((h - 15) / 2), width: sw, height: 15)
      trailing = sw + 16
    }
    let titleX = iconX + iconSide + 10
    let titleH = ceil(titleField.fittingSize.height)
    titleField.frame = NSRect(x: titleX, y: floor((h - titleH) / 2), width: max(40, w - titleX - trailing), height: titleH)
  }

  /// Updates selection styling in place so scope switches glide the shared pill without
  /// tearing down and recreating every sidebar row.
  func setSelected(_ selected: Bool) {
    guard selected != isSelected else { return }
    isSelected = selected
    if !hasAppIcon, let symbolName, let raw = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
      let config = NSImage.SymbolConfiguration(pointSize: Self.symbolPointSize, weight: selected ? .semibold : .medium)
      iconView.image = raw.withSymbolConfiguration(config) ?? raw
    }
    applyTextColors()
    applyStyle(animated: false)
  }

  /// Set only by the sidebar, which owns the one hovered row. A row doesn't track the pointer itself:
  /// it missed its exit when scrolling replaced its tracking area, and stayed lit.
  func setHovered(_ hovered: Bool, animated: Bool) {
    guard hovered != isHovered else { return }
    isHovered = hovered
    applyTextColors()
    applyStyle(animated: animated)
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
  private var trackingAreaRef: NSTrackingArea?
  private var lastHoveredRow: Int?

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func keyDown(with event: NSEvent) {
    switch event.keyCode {
    case 126: onArrowStep?(-1) // Up arrow (instant, no animation)
    case 125: onArrowStep?(1)  // Down arrow (instant, no animation)
    case 36, 76: onCopySelected?()
    default: super.keyDown(with: event)
    }
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if window?.firstResponder === self,
       event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
      if event.charactersIgnoringModifiers == "c" {
        onCopySelected?()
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
    if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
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

  /// After a reload the same row index can hold another clip: forget the last row and report
  /// the one under the pointer again, so a resting pointer re-arms the hover preview.
  func refreshHover(atWindowPoint point: NSPoint?) {
    lastHoveredRow = nil
    guard let point = point ?? (LibraryWindow.benchOffscreen ? nil : window?.mouseLocationOutsideOfEventStream) else { return }
    updateHover(atWindowPoint: point)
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
      layer?.backgroundColor = (selected && isEmphasized ? .selectedContentBackgroundColor : Self.fill(for: state)).cgColor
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
  let actionBar: NSRect?
  let actionCount: Int
  let selection: NSRect
  let bounds: NSRect
  let outlineWidth: CGFloat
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

private final class FeedClipCellView: NSTableCellView {
  private let rowHighlight = RowSelectionView()
  private let categoryIcon = NSImageView()
  private let timeLabel = NSTextField(labelWithString: "")
  private let showsDocumentIcons = LibraryTheme.current.showsDocumentIcons
  private let thumbView = LibraryTheme.current.showsDocumentIcons
    ? CGImageLayerView(gravity: .resizeAspect)
    : CGImageLayerView(gravity: .resizeAspectFill, cornerRadius: LibraryTokens.radii.small, border: LibraryPalette.border)
  private let titleLabel = NSTextField(labelWithString: "")
  private let appIconView = CGImageLayerView(gravity: .resizeAspect, cornerRadius: 2)
  private let metaLineLabel = NSTextField(labelWithString: "")
  private let pinIcon = NSImageView()
  private let actionBar = FlippedLayerView()
  private let copyBtn = FeedClipCellView.iconButton("doc.on.doc", tip: "Copy")
  private let moreBtn = FeedClipCellView.iconButton("ellipsis", tip: "More")

  /// A laid-out row for probes; frames are in the cell's coordinates.
  var probeLayout: LibraryRowLayout {
    LibraryRowLayout(
      isImage: isImageItem, leading: (thumbView.isHidden ? categoryIcon : thumbView).frame,
      otherLeadingHidden: (thumbView.isHidden ? thumbView : categoryIcon).isHidden,
      title: titleLabel.frame, meta: metaLineLabel.frame, time: timeLabel.frame, timeHidden: timeLabel.isHidden,
      timeText: timeLabel.stringValue, actionBar: actionBar.isHidden ? nil : actionBar.frame,
      actionCount: actionBar.subviews.count, selection: rowHighlight.frame, bounds: bounds,
      outlineWidth: rowHighlight.layer?.borderWidth ?? 0
    )
  }

  var itemID: ItemID?
  private var isImageItem = false
  private var hasAppIcon = false
  private var isPinnedItem = false
  fileprivate private(set) var isSelectedRow = false
  private var isHoveredRow = false
  private var lastCategorySymbol: String?
  fileprivate private(set) var accessibilitySummary = ""
  fileprivate private(set) var accessibilityContentValue = ""

  /// Copies the clip, then calls back if something was copied.
  var onCopy: ((@escaping @MainActor () -> Void) -> Void)?
  var onMoreMenu: ((NSView) -> Void)?

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }

  private static func iconButton(_ symbol: String, tip: String) -> OrbitPillButton {
    let b = OrbitPillButton(
      title: "", symbol: symbol, textColor: LibraryPalette.subtleText, fill: .clear,
      hoverFill: LibraryPalette.cardHover, border: .clear, cornerRadius: LibraryTokens.radii.control,
      iconSize: 17, horizontalPadding: 0, deferSymbol: true
    )
    b.toolTip = tip
    return b
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .never

    addSubview(rowHighlight)

    categoryIcon.wantsLayer = true
    categoryIcon.layer?.cornerRadius = LibraryTokens.radii.small
    categoryIcon.layer?.cornerCurve = .continuous
    categoryIcon.imageScaling = .scaleProportionallyDown
    addSubview(categoryIcon)

    timeLabel.alignment = .right
    timeLabel.font = .monospacedDigitSystemFont(ofSize: LibraryTokens.type.meta, weight: .regular)
    timeLabel.usesSingleLineMode = true
    timeLabel.lineBreakMode = .byTruncatingTail
    addSubview(timeLabel)

    addSubview(thumbView)

    titleLabel.textColor = LibraryPalette.primaryText
    titleLabel.usesSingleLineMode = true
    titleLabel.maximumNumberOfLines = 1
    titleLabel.lineBreakMode = .byTruncatingTail
    addSubview(titleLabel)

    addSubview(appIconView)

    metaLineLabel.font = .systemFont(ofSize: LibraryTokens.type.meta)
    metaLineLabel.textColor = LibraryPalette.mutedText
    metaLineLabel.usesSingleLineMode = true
    metaLineLabel.lineBreakMode = .byTruncatingTail
    addSubview(metaLineLabel)

    pinIcon.contentTintColor = LibraryPalette.accent
    pinIcon.imageScaling = .scaleProportionallyDown
    addSubview(pinIcon)

    copyBtn.onPress = { [weak self] in
      self?.onCopy? { self?.copyBtn.flashSuccess() }
    }
    moreBtn.onPress = { [weak self] in
      guard let self else { return }
      self.onMoreMenu?(self.moreBtn)
    }
    for b in [copyBtn, moreBtn] {
      actionBar.addSubview(b)
    }
    addSubview(actionBar)
  }

  required init?(coder: NSCoder) { nil }

  // The clip's VoiceOver stop is `clipElement` (see `FeedClipElement`); the cell view itself is
  // not an element, so AppKit's row element exposes the clip element as its child.
  override func isAccessibilityElement() -> Bool { false }
  override func accessibilityChildren() -> [Any]? {
    guard let clipElement else { return super.accessibilityChildren() }
    return (super.accessibilityChildren() ?? []) + [clipElement]
  }

  private(set) var clipElement: FeedClipElement?

  override func prepareForReuse() {
    super.prepareForReuse()
    clipElement = nil
  }

  /// Whether `target` is this cell's current clip element and the cell is still on screen with that clip.
  fileprivate func isCurrent(target: ObjectIdentifier, itemID id: ItemID) -> Bool {
    clipElement.map(ObjectIdentifier.init) == target && itemID == id && window != nil && superview != nil
  }

  fileprivate func performCopy() -> Bool {
    guard let onCopy else { return false }
    onCopy { [weak self] in self?.copyBtn.flashSuccess() }
    return true
  }

  fileprivate func performMore() -> Bool {
    guard let onMoreMenu else { return false }
    onMoreMenu(moreBtn)
    return true
  }

  func configure(
    item: ItemSummary,
    appName: String?,
    appIcon: CGImage?,
    thumbnail: CGImage?,
    selected: Bool,
    hovered: Bool
  ) {
    if itemID != item.id {
      copyBtn.cancelFeedback()
    }
    itemID = item.id
    isImageItem = item.panel == .images
    // Named by what they act on, never by the clip's content (a clip may hold anything).
    let kind = isImageItem ? "image clip" : "text clip"
    copyBtn.accessibilityName = "Copy \(kind)"
    moreBtn.accessibilityName = "More actions for \(kind)"
    clipElement = FeedClipElement(itemID: item.id, kind: kind, cell: self)
    isPinnedItem = item.isPinned
    if isPinnedItem, pinIcon.image == nil {
      pinIcon.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "Pinned")
    }
    isSelectedRow = selected
    isHoveredRow = hovered

    let time = LibraryViewModel.timeColumnText(for: item.lastCopiedAt)
    timeLabel.stringValue = time

    // One line: a multi-line clip shows its words joined, never a tall label that pushes the row.
    let titleText = isImageItem ? item.title : Self.singleLineTitle(item.title)
    titleLabel.stringValue = titleText

    let hasThumbnail = thumbnail != nil
    showThumbnail(thumbnail)
    thumbView.setHoveredZoom(isImageItem && hovered && !showsDocumentIcons)

    hasAppIcon = appIcon != nil
    appIconView.isHidden = !hasAppIcon
    appIconView.setImage(appIcon)

    let category = LibraryCategory.classify(item)
    // The leading column conveys type without repeating a category heading under every title.
    if !hasThumbnail, !showsDocumentIcons {
      let ink = LibraryTheme.current.categoryInk(category)
      categoryIcon.contentTintColor = ink
      categoryIcon.layer?.backgroundColor = ink.withAlphaComponent(LibraryTheme.categoryTileAlpha).cgColor
      categoryIcon.layer?.borderColor = ink.withAlphaComponent(0.22).cgColor
      categoryIcon.layer?.borderWidth = 1
      if lastCategorySymbol != category.symbolName || categoryIcon.image == nil {
        categoryIcon.image = NSImage(systemSymbolName: category.symbolName, accessibilityDescription: nil)?
          .withSymbolConfiguration(.init(pointSize: 16, weight: .medium))
        lastCategorySymbol = category.symbolName
      }
      categoryIcon.toolTip = category.displayName
    }
    metaLineLabel.stringValue = appName.flatMap { $0.isEmpty ? nil : $0 } ?? category.displayName
    let clipKind = isImageItem ? "Image clip" : "Text clip"
    accessibilitySummary = [clipKind, category.displayName, appName ?? "", "copied \(time)", item.isPinned ? "pinned" : ""]
      .filter { !$0.isEmpty }.joined(separator: ", ")
    accessibilityContentValue = titleText

    let showBar = selected || hovered
    if showBar {
      copyBtn.ensureSymbolLoaded()
      moreBtn.ensureSymbolLoaded()
    }
    actionBar.isHidden = !showBar
    actionBar.layer?.opacity = showBar ? 1 : 0
    applySelectionStyle(animated: false)
    needsLayout = true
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
    categoryIcon.isHidden = image != nil || showsDocumentIcons
    if showsDocumentIcons {
      thumbView.setFittedImage(image, rounded: isImageItem)
    } else {
      thumbView.setImage(image, background: image == nil ? nil : LibraryPalette.cardElevated)
    }
  }

  func updateInteraction(selected: Bool, hovered: Bool) {
    let wasShowingBar = !actionBar.isHidden
    let shouldShowBar = selected || hovered
    let layoutChanged = selected != isSelectedRow || hovered != isHoveredRow
    isSelectedRow = selected
    isHoveredRow = hovered
    if isImageItem, !showsDocumentIcons {
      thumbView.setHoveredZoom(hovered)
    }

    if shouldShowBar && !wasShowingBar {
      copyBtn.ensureSymbolLoaded()
      moreBtn.ensureSymbolLoaded()
      actionBar.isHidden = false
      actionBar.layer?.opacity = 1
      // Fade only: hover happens tens of times a minute, so no movement (emil-design-eng).
      OrbitMotion.animateEntrance(actionBar.layer, fromOpacity: 0, duration: 0.12, timing: OrbitMotion.easeOut)
    } else if !shouldShowBar && wasShowingBar {
      actionBar.isHidden = true
      actionBar.layer?.opacity = 0
    }
    applySelectionStyle(animated: true)
    if layoutChanged { needsLayout = true }
  }

  func clearResources() {
    copyBtn.cancelFeedback()
    thumbView.setImage(nil)
    appIconView.setImage(nil)
    categoryIcon.image = nil
    lastCategorySymbol = nil
    pinIcon.image = nil
    onCopy = nil
    onMoreMenu = nil
  }

  private func applySelectionStyle(animated: Bool) {
    let selected = isSelectedRow
    let emphasized = selected && LibraryTheme.current.emphasizesSelection && window?.isKeyWindow == true
    let onAccent = NSColor.alternateSelectedControlTextColor
    timeLabel.textColor = emphasized ? onAccent : selected ? LibraryPalette.subtleText : LibraryPalette.mutedText
    titleLabel.font = .systemFont(ofSize: LibraryTokens.type.body, weight: selected ? .medium : .regular)
    titleLabel.textColor = emphasized ? onAccent : LibraryPalette.primaryText
    metaLineLabel.textColor = emphasized ? onAccent : LibraryPalette.mutedText
    pinIcon.contentTintColor = emphasized ? onAccent : LibraryPalette.accent
    for button in [copyBtn, moreBtn] { button.setIdleTint(emphasized ? onAccent : LibraryPalette.subtleText) }
    rowHighlight.setState(selected ? .selected : (isHoveredRow ? .hovered : .none), emphasized: emphasized, animated: animated)
  }

  override func layout() {
    super.layout()
    let w = bounds.width
    let h = bounds.height
    let m = LibraryTokens.metrics
    // The right gutter belongs to the overlay scroller; row content never reaches it.
    let right = w - m.scrollerGutter
    rowHighlight.frame = NSRect(x: 4, y: 2, width: max(0, right - 4), height: max(0, h - 4))

    let titleFont = titleLabel.font ?? .systemFont(ofSize: LibraryTokens.type.body)
    let titleH = ceil(titleFont.ascender - titleFont.descender + titleFont.leading) + 1
    let metaH: CGFloat = 15
    let gap: CGFloat = 5
    let blockH = titleH + gap + metaH
    let titleY = floor((h - blockH) / 2)
    let metaY = titleY + titleH + gap

    // On narrow rows move the time down so the title can use the full line.
    let narrow = right < 390
    timeLabel.frame = NSRect(x: right - 96, y: narrow ? metaY : floor((h - metaH) / 2), width: 82, height: metaH)
    timeLabel.isHidden = !actionBar.isHidden

    // Thumbnails and category tiles share one leading column.
    let leading = NSRect(x: 16, y: floor((h - m.thumbSize.height) / 2), width: m.thumbSize.width, height: m.thumbSize.height)
    thumbView.frame = leading
    categoryIcon.frame = leading
    let contentX = leading.maxX + 12

    // Round 5: 16 pt medium symbols in 28 × 28 pt targets, evenly spaced, centred on the row.
    let showBar = isSelectedRow || isHoveredRow
    // Copy and More only; Save and Pin stay in the More menu, so the title keeps room to read.
    let btn: CGFloat = 28
    let btnGap: CGFloat = 4
    let shown = [copyBtn, moreBtn]
    let barW = btn * CGFloat(shown.count) + btnGap * CGFloat(shown.count - 1)
    let barX = right - 8 - barW
    actionBar.frame = NSRect(x: barX, y: floor((h - btn) / 2), width: barW, height: btn)
    for (i, b) in shown.enumerated() {
      b.frame = NSRect(x: CGFloat(i) * (btn + btnGap), y: 0, width: btn, height: btn)
    }

    let textRight = showBar ? barX - 10 : right - 12
    let metadataRight = showBar ? textRight : timeLabel.frame.minX - 8
    let titleRight = narrow ? textRight : timeLabel.frame.minX - 8
    let pinW: CGFloat = isPinnedItem ? 16 : 0
    titleLabel.frame = NSRect(x: contentX, y: titleY, width: max(40, titleRight - contentX - pinW), height: titleH)
    pinIcon.isHidden = !isPinnedItem
    if isPinnedItem {
      pinIcon.frame = NSRect(x: titleLabel.frame.maxX + 4, y: titleY + floor((titleH - 10) / 2), width: 10, height: 10)
    }

    var mx = contentX
    if hasAppIcon {
      appIconView.frame = NSRect(x: mx, y: metaY + 1, width: 13, height: 13)
      mx += 18
    }
    metaLineLabel.frame = NSRect(x: mx, y: metaY, width: max(32, metadataRight - mx), height: metaH)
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
    let usable = bounds.width - LibraryTokens.metrics.scrollerGutter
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
      if key == "z", onCommandUndo?() == true {
        return true
      }
    }
    return super.performKeyEquivalent(with: event)
  }
}

@MainActor
final class OrbitLibraryViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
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
  private let brandMark = OrbitBrandMarkView()
  private let brandTitle = NSTextField(labelWithString: "Orbit")
  private let sidebarScroll = NSScrollView()
  private let sidebarDoc = FlippedLayerView()
  private let sidebarActivePill = SidebarActivePillView()
  private let categoryDisclosure = SidebarSectionButton(section: "Categories")
  private let appsDisclosure = SidebarSectionButton(section: "Apps")
  private var lastSidebarPillFrame: NSRect?
  private var lastSidebarWidth: CGFloat = 232
  private var lastLaidOutSize: NSSize = .zero
  private let sidebarFooterDivider = FlippedLayerView(fill: LibraryPalette.border)
  private let sidebarFooter = FlippedLayerView()
  private let sidebarPointer = PointerTracker()
  private weak var hoveredSidebarRow: SidebarNavButton?

  // Header + floating toast (zero layout shift)
  private let libraryContainer = FlippedLayerView()
  /// Over Frosted glass the heading, stats and Export button sit on their own plate (the surface
  /// layer) so their text doesn't ride on the light window tint. Other designs have no plate.
  private let headerPlate = FlippedLayerView(fill: LibraryPalette.feedGlass, border: LibraryPalette.border, borderWidth: 1, cornerRadius: LibraryTokens.radii.panel)
  private let headingLabel = NSTextField(labelWithString: "All Clips")
  private let statsLabel = NSTextField(labelWithString: "")
  // Buttons (the owner's picks, `OrbitButtons.swift`): Copy is the noise button (primary) and the
  // rest the simple style; Reveal and Change are its stateful variant.
  private static var buttonPalette: OrbitButton.Palette {
    LibraryTheme.current.isLight ? .light : .dark
  }
  private let exportViewBtn = OrbitButton(title: "Export .txt", symbol: "square.and.arrow.up", kind: .simple, palette: OrbitLibraryViewController.buttonPalette)
  private let bannerView = ToastView(fill: LibraryPalette.floatingPill, border: LibraryPalette.borderStrong, borderWidth: 1, cornerRadius: LibraryTokens.radii.control + 2)
  private let bannerIcon = NSImageView()
  private let bannerText = NSTextField(labelWithString: "")
  private let bannerRevealBtn = OrbitPillButton(title: "Reveal", fontSize: 11.5, weight: .semibold, textColor: LibraryPalette.accent, fill: .clear, hoverFill: LibraryPalette.accentFill, cornerRadius: LibraryTokens.radii.small, horizontalPadding: 8)
  private var isBannerVisible = false

  // Left: search + feed
  private let searchBox = FlippedLayerView(fill: LibraryPalette.inputFill, border: LibraryPalette.border, borderWidth: 1, cornerRadius: LibraryTokens.radii.control)
  private let searchIcon = NSImageView()
  private let searchField = NSTextField()
  private let searchHintLabel = NSTextField(labelWithString: "⌘F")
  private let searchClearBtn = OrbitPillButton(title: "", symbol: "xmark.circle.fill", textColor: LibraryPalette.mutedText, fill: .clear, hoverFill: .clear, cornerRadius: LibraryTokens.radii.small, iconSize: 13, horizontalPadding: 0, deferSymbol: true)
  private var isSearchEditing = false
  private let feedBackdrop = FlippedLayerView(fill: LibraryPalette.feedGlass, border: LibraryPalette.border, borderWidth: 1, cornerRadius: LibraryTokens.radii.panel)
  private let feedScroll = NSScrollView()
  private let feedTable = LibraryFeedTableView()
  private let feedEmptyView = FlippedLayerView()
  private let feedEmptyMark = OrbitBrandMarkView()
  private let feedEmptyTitle = NSTextField(labelWithString: "")
  private let feedEmptySubtitle = NSTextField(wrappingLabelWithString: "")
  private let feedEmptyClearBtn = OrbitPillButton(title: "Clear Search", fontSize: 12, textColor: LibraryPalette.primaryText, fill: LibraryPalette.cardElevated)

  // Right: preview card
  private let previewCard = FlippedLayerView(fill: LibraryTheme.current.previewSurface, border: LibraryPalette.border, borderWidth: 1, cornerRadius: LibraryTokens.radii.panel)
  /// The quiet sheet a text preview sits on; sized to the text like Finder sizes a preview.
  private let previewTextSheet = FlippedLayerView(fill: LibraryPalette.previewFooter, border: LibraryPalette.border, borderWidth: 1, cornerRadius: LibraryTokens.radii.small)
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
  private let detailsBadge = CategoryBadgeView()
  private let detailsKindLabel = NSTextField(labelWithString: "")
  private let detailsHeading = NSTextField(labelWithString: "Information")
  private let detailsMoreBtn = OrbitPillButton(title: "Show More", fontSize: 11.5, weight: .medium, textColor: LibraryPalette.accent, fill: .clear, cornerRadius: LibraryTokens.radii.small, horizontalPadding: 5)
  private let detailsRowsScroll = NSScrollView()
  private let detailsRowsDoc = FlippedLayerView()
  private var detailRowViews: [PreviewDetailRowView] = []
  private var detailsExpanded = false
  private var detailsRowCount = 0
  private static let detailRowHeight: CGFloat = 23
  private static let collapsedDetailRows = 4
  /// Collapsed rows for the shown clip: four, plus Where / Source URL when it has one.
  private var collapsedRowLimit = 4
  private let copyPreviewBtn = OrbitButton(
    title: "Copy", symbol: "doc.on.doc", kind: .noise,
    palette: OrbitLibraryViewController.buttonPalette
  )
  private let plainTextBtn = OrbitButton(title: "Plain Text", kind: .simple, palette: OrbitLibraryViewController.buttonPalette)
  private let primarySaveBtn = OrbitButton(
    title: "Save .txt", symbol: "square.and.arrow.down", kind: .simple,
    palette: OrbitLibraryViewController.buttonPalette
  )
  private let saveAsBtn = OrbitButton(title: "Save As…", kind: .simple, palette: OrbitLibraryViewController.buttonPalette)
  /// Target/action boxes for the `OrbitButton`s, and their short "Copied" / "Saved" title swaps.
  private var buttonActions: [MenuActionBox] = []
  private var titleFlashTasks: [ObjectIdentifier: (original: String, task: Task<Void, Never>)] = [:]
  /// Round 5: the save folder for the selected clip's kind, one line at the top-left of the pane.
  private let pathBar = FlippedLayerView()
  private let folderIcon = NSImageView()
  private let folderPathLabel = NSTextField(labelWithString: "")
  private let folderChangeBtn = OrbitButton(title: "Change", kind: .stateful, palette: OrbitLibraryViewController.buttonPalette)
  private let folderRevealBtn = OrbitButton(title: "Reveal", kind: .stateful, palette: OrbitLibraryViewController.buttonPalette)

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
    HeaderLayout(plate: headerPlate.isHidden ? nil : headerPlate.frame, heading: headingLabel.frame,
                 stats: statsLabel.frame, button: exportViewBtn.frame, search: searchBox.frame, preview: previewCard.frame)
  }
  var previewGeometry: (content: NSRect, details: NSRect, textWidth: CGFloat, textScrollWidth: CGFloat) {
    let content = previewImageView.isHidden ? previewTextSheet.frame : previewImageView.frame
    return (content, previewDetails.frame, previewTextView.frame.width, previewTextScroll.contentSize.width)
  }
  var previewPathBarGeometry: (bar: NSRect, parts: [NSRect], actionsMaxY: CGFloat) {
    let parts = [folderIcon, folderPathLabel, folderRevealBtn, folderChangeBtn].map { pathBar.convert($0.frame, to: previewCard) }
    let actions = [copyPreviewBtn, plainTextBtn, primarySaveBtn, saveAsBtn].filter { !$0.isHidden }
    let actionsMaxY = actions.map { previewDetails.convert($0.frame, to: previewCard).maxY }.max() ?? 0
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
    (sidebarDoc.subviews + sidebarFooter.subviews).compactMap { $0 as? SidebarNavButton }.map {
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

  private var feedRows: [FeedRow] = []
  private var hoveredRowIndex: Int?
  private var lastPreviewItemID: ItemID?
  private var lastPreviewFromHover = false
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
      guard let self, self.model.activeSection == .library else { return }
      self.view.window?.makeFirstResponder(self.searchField)
    }
    root.onCommandSettings = { [weak self] in
      self?.model.openSettingsSection()
    }
    root.onCommandUndo = { [weak self] in
      guard let self, self.model.canUndoDelete else { return false }
      if let editor = self.view.window?.firstResponder as? NSTextView,
         editor.isFieldEditor,
         editor.undoManager?.canUndo == true {
        return false
      }
      return self.model.undoPendingDelete()
    }
    root.onWindowChange = { [weak self] in self?.observeWindowActivity() }
    view = root

    root.addSubview(backdrop)
    root.addSubview(workspace)
    root.addSubview(sidebarView)
    root.addSubview(sidebarDivider)

    setupSidebar()
    setupLibraryWorkspace()

    model.onChange = { [weak self] kind in
      self?.handleModelChange(kind)
    }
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
      }
    })
    // Sidebar hover: rows move under a resting pointer on scroll, and only a key window tracks it.
    windowObservers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: sidebarScroll.contentView, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.refreshSidebarHover() }
    })
    windowObservers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: feedScroll.contentView, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.staggerNewlyVisibleRows() }
    })
    windowObservers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.refreshSidebarHover()
        self?.refreshFeedSelectionHighlights()
      }
    })
    windowObservers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.updateSidebarHover(atWindowPoint: nil)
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
    brandTitle.attributedStringValue = OrbitMotion.headingAttributed("Orbit", size: 21, weight: .bold)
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
      (sidebarDoc.subviews + sidebarFooter.subviews).lazy.compactMap { $0 as? SidebarNavButton }.first {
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

  private func setupLibraryWorkspace() {
    workspace.addSubview(libraryContainer)

    headerPlate.isHidden = !theme.isGlass
    libraryContainer.addSubview(headerPlate)

    // Single-line mode places the baseline by this font, not the attributed string's: without it
    // the title is drawn about 10 pt above its frame.
    headingLabel.font = .systemFont(ofSize: LibraryTokens.type.title, weight: .semibold)
    headingLabel.usesSingleLineMode = true
    headingLabel.lineBreakMode = .byTruncatingTail
    libraryContainer.addSubview(headingLabel)

    statsLabel.font = .monospacedDigitSystemFont(ofSize: LibraryTokens.type.meta + 1, weight: .regular)
    statsLabel.textColor = LibraryPalette.subtleText
    statsLabel.usesSingleLineMode = true
    libraryContainer.addSubview(statsLabel)

    exportViewBtn.toolTip = "Export the text clips in this view to one private .txt file"
    reserveWidth(exportViewBtn, for: ["Exported"])
    onPress(exportViewBtn) { [weak self] in
      guard let self else { return }
      Task {
        if await self.model.exportCurrentViewToSecureText() != nil {
          self.flashTitle(self.exportViewBtn, "Exported")
        }
      }
    }
    libraryContainer.addSubview(exportViewBtn)

    // Search: one quiet field, focus shown by an accent border and soft glow.
    searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
    searchIcon.contentTintColor = LibraryPalette.mutedText
    searchIcon.imageScaling = .scaleProportionallyDown
    searchField.placeholderAttributedString = NSAttributedString(string: "Search clips", attributes: [
      .foregroundColor: LibraryPalette.mutedText,
      .font: NSFont.systemFont(ofSize: LibraryTokens.type.body),
    ])
    searchField.setAccessibilityLabel("Search clips")
    searchField.isBordered = false
    searchField.drawsBackground = false
    searchField.focusRingType = .none
    searchField.font = .systemFont(ofSize: LibraryTokens.type.body)
    searchField.textColor = LibraryPalette.primaryText
    searchField.delegate = self
    searchHintLabel.font = .systemFont(ofSize: LibraryTokens.type.meta, weight: .regular)
    searchHintLabel.textColor = LibraryPalette.mutedText
    searchHintLabel.alignment = .right
    searchClearBtn.toolTip = "Clear search"
    searchClearBtn.isHidden = true
    searchClearBtn.onPress = { [weak self] in self?.clearSearch() }
    searchBox.layer?.shadowColor = LibraryPalette.accent.cgColor
    searchBox.layer?.shadowOffset = .zero
    searchBox.layer?.shadowRadius = 4
    searchBox.layer?.shadowOpacity = 0
    searchBox.addSubview(searchIcon)
    searchBox.addSubview(searchField)
    searchBox.addSubview(searchHintLabel)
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
    feedTable.focusRingType = .none
    feedTable.setAccessibilityLabel("Clips")
    feedTable.dataSource = self
    feedTable.delegate = self
    feedTable.target = self
    feedTable.action = #selector(clickedFeedRow)
    feedTable.onHoverRow = { [weak self] row in self?.handleFeedHover(row) }
    feedTable.onContextMenuForRow = { [weak self] row in self?.contextMenu(forRow: row) }
    feedTable.onArrowStep = { [weak self] delta in self?.stepSelectionByKeyboard(delta) }
    feedTable.onCopySelected = { [weak self] in
      guard let self, let item = self.model.selectedItem else { return }
      self.model.copy(item)
    }
    feedTable.onDeleteSelected = { [weak self] in
      guard let self, let item = self.model.selectedItem else { return }
      self.model.delete(item)
    }

    libraryContainer.addSubview(feedBackdrop)
    feedScroll.drawsBackground = false
    feedScroll.hasVerticalScroller = true
    feedScroll.hasHorizontalScroller = false
    feedScroll.autohidesScrollers = true
    feedScroll.borderType = .noBorder
    feedScroll.documentView = feedTable
    LibraryTokens.styleOverlayScroller(feedScroll)
    feedBackdrop.addSubview(feedScroll)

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
    previewCard.addSubview(pathBar)
    previewCard.addSubview(previewTextSheet)
    previewCard.addSubview(previewTextScroll)

    previewImageView.cornerRadius = LibraryTokens.radii.small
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
    detailsNameLabel.font = .systemFont(ofSize: LibraryTokens.type.body + 1, weight: .semibold)
    detailsNameLabel.textColor = LibraryPalette.primaryText
    detailsKindLabel.font = .systemFont(ofSize: LibraryTokens.type.meta + 0.5)
    detailsKindLabel.textColor = LibraryPalette.subtleText
    detailsHeading.font = .systemFont(ofSize: LibraryTokens.type.meta + 0.5, weight: .semibold)
    detailsHeading.textColor = LibraryPalette.primaryText
    for label in [detailsNameLabel, detailsKindLabel, detailsHeading] {
      label.usesSingleLineMode = true
      label.lineBreakMode = .byTruncatingTail
      previewDetails.addSubview(label)
    }
    detailsHeading.setAccessibilityRole(.staticText)
    previewDetails.addSubview(detailsBadge)
    detailsMoreBtn.onPress = { [weak self] in
      guard let self else { return }
      self.detailsExpanded.toggle()
      self.syncPreviewPane()
    }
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

    copyPreviewBtn.toolTip = "Copy to the clipboard (Return)"
    onPress(copyPreviewBtn) { [weak self] in
      guard let self, let item = self.model.selectedItem else { return }
      self.model.copy(item) { [weak self] in self.map { $0.flashTitle($0.copyPreviewBtn, "Copied") } }
    }
    plainTextBtn.toolTip = "Copy without formatting"
    onPress(plainTextBtn) { [weak self] in
      guard let self, let item = self.model.selectedItem else { return }
      self.model.copy(item, plainText: true) { [weak self] in self.map { $0.flashTitle($0.plainTextBtn, "Copied") } }
    }
    onPress(primarySaveBtn) { [weak self] in
      guard let self, let item = self.model.selectedItem else { return }
      Task {
        let saved: URL? = item.panel == .images
          ? await self.model.saveImageToFolder(item)
          : await self.model.saveTextToSecureFolder(item)
        if saved != nil {
          self.flashTitle(self.primarySaveBtn, "Saved")
        }
      }
    }
    saveAsBtn.toolTip = "Choose where to save it"
    onPress(saveAsBtn) { [weak self] in
      guard let self, let item = self.model.selectedItem else { return }
      if item.panel == .images { self.model.saveImageAs(item) } else { self.model.saveTextAs(item) }
    }
    // Widths fixed for every title a button shows, so a title swap never moves the row.
    reserveWidth(copyPreviewBtn, for: ["Copied"])
    reserveWidth(plainTextBtn, for: ["Copied"])
    reserveWidth(primarySaveBtn, for: ["Save Image", "Saved"])
    for b in [copyPreviewBtn, primarySaveBtn, plainTextBtn, saveAsBtn] {
      previewDetails.addSubview(b)
    }

    folderIcon.imageScaling = .scaleProportionallyDown
    folderIcon.contentTintColor = LibraryPalette.mutedText
    folderPathLabel.font = .monospacedSystemFont(ofSize: LibraryTokens.type.meta - 0.5, weight: .regular)
    folderPathLabel.textColor = LibraryPalette.mutedText
    folderPathLabel.usesSingleLineMode = true
    folderPathLabel.lineBreakMode = .byTruncatingMiddle
    folderChangeBtn.toolTip = "Choose the folder this kind of clip saves to"
    // Stateful: the spinner runs while the folder chooser is open; the check shows only when a
    // folder was picked (cancel shows nothing).
    onPress(folderChangeBtn) { [weak self] in
      guard let self else { return }
      let isImages = self.model.selectedItem?.panel == .images
      self.folderChangeBtn.run { [weak self] in
        // Let the spinner's first frame commit before the modal chooser takes the run loop.
        try? await Task.sleep(for: .milliseconds(60))
        guard let self else { return false }
        return self.model.chooseFolder(isImages: isImages)
      }
    }
    folderRevealBtn.toolTip = "Show the folder in Finder"
    onPress(folderRevealBtn) { [weak self] in
      guard let self else { return }
      let isImages = self.model.selectedItem?.panel == .images
      let url = isImages
        ? self.model.settings.resolvedImageExportDirectory
        : ClipboardExporter.ownedSecureDirectory(for: self.model.settings.resolvedSecureTextExportDirectory)
      self.folderRevealBtn.run { [weak self] in
        self?.model.revealInFinder(url)
        return self != nil
      }
    }
    // The path bar is compact: no 120 pt stateful minimum.
    for b in [folderRevealBtn, folderChangeBtn] { b.minWidth = 0 }
    for v in [folderIcon, folderPathLabel, folderRevealBtn, folderChangeBtn] as [NSView] { pathBar.addSubview(v) }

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
    libraryContainer.addSubview(bannerView)
  }

  override func viewDidLayout() {
    super.viewDidLayout()
    guard view.bounds.size != lastLaidOutSize else { return }
    layoutAll()
  }

  private func onPress(_ button: OrbitButton, _ block: @escaping () -> Void) {
    let box = MenuActionBox(block)
    buttonActions.append(box)
    button.target = box
    button.action = #selector(MenuActionBox.invoke)
  }

  /// Sizes a button for the widest of its titles, so swapping titles never changes the layout.
  private func reserveWidth(_ button: OrbitButton, for titles: [String]) {
    let original = button.title
    var width = button.intrinsicContentSize.width
    for title in titles {
      button.title = title
      width = max(width, button.intrinsicContentSize.width)
    }
    button.title = original
    button.minWidth = width
  }

  /// Shows a short confirmation title ("Copied", "Saved") for 1.15 s, then the button's own.
  private func flashTitle(_ button: OrbitButton, _ title: String) {
    let key = ObjectIdentifier(button)
    // A flash during a flash keeps the button's own title to restore, never the flash title.
    let restore = titleFlashTasks[key]?.original ?? button.title
    titleFlashTasks[key]?.task.cancel()
    button.title = title
    NSAccessibility.post(element: button, notification: .announcementRequested, userInfo: [
      .announcement: title,
      .priority: NSAccessibilityPriorityLevel.medium.rawValue,
    ])
    let task = Task { [weak self, weak button] in
      try? await Task.sleep(for: .milliseconds(1_150))
      guard !Task.isCancelled, let self, let button else { return }
      self.titleFlashTasks[key] = nil
      button.title = restore
      if button === self.primarySaveBtn { self.syncPreviewPane() }
    }
    titleFlashTasks[key] = (restore, task)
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
    case .sidebarSelection:
      updateSidebarSelection(animatedPill: true)
      syncHeaderStats()
    case .feed:
      rebuildFeedRows()
      syncHeaderStats()
    case .feedAppMetadata:
      rebuildFeedRows(forceReload: true)
      syncHeaderStats()
    case .feedLoadingStarted:
      if model.items.isEmpty && model.isLoadingPage {
        scheduleColdLoadingNotice()
      }
    case .feedAppended(let addedCount):
      appendFeedRows(addedCount: addedCount)
    case .loadMoreState:
      updateLoadMoreCellState()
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
    lastSidebarWidth = currentSidebarWidth(for: view.bounds.width)
    syncSectionVisibility()
    rebuildSidebar(animatedPill: false)
    syncHeaderStats()
    syncBanner()
    rebuildFeedRows()
    syncPreviewPane()
    layoutAll()
  }

  /// What was being typed on the Settings page, while that page is shown.
  func takeSettingsEntry() -> OrbitSettingsViewController.EntryState? {
    model.activeSection == .settings ? settingsVC?.takeEntryState(textFocusOnly: true) : nil
  }

  func restoreSettingsEntry(_ entry: OrbitSettingsViewController.EntryState) {
    guard let settingsVC, let window = view.window else { return }
    settingsVC.restore(entry, in: window)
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
        vc.onOpenInWindow = { [weak self] tab in self?.model.onOpenSettingsWindow(tab) }
        addChild(vc)
        workspace.addSubview(vc.view)
        settingsVC = vc
      }
      settingsVC?.view.isHidden = false
      settingsVC?.refresh()
      if !wasShowingSettings {
        OrbitMotion.animateEntrance(settingsVC?.view.layer, fromOffsetY: 6, fromOpacity: 0, duration: 0.20)
      }
    } else {
      settingsVC?.view.isHidden = true
      if wasShowingSettings {
        OrbitMotion.animateEntrance(libraryContainer.layer, fromOffsetY: 6, fromOpacity: 0, duration: 0.20)
      }
    }
  }

  private func currentSidebarWidth(for totalWidth: CGFloat) -> CGFloat {
    totalWidth < 1040 ? 208 : 232
  }

  private func rebuildSidebar(animatedPill: Bool, animatedSections: Bool = false) {
    let previousFrames = Dictionary(uniqueKeysWithValues: sidebarRows.compactMap { row in
      row.scopeTarget.map { ($0, row.frame) }
    })
    let previousAppsFrame = appsDisclosure.frame
    let focusedHeader = view.window?.firstResponder as? SidebarSectionButton
    // Rows are rebuilt on every change; keyboard focus on a row moves to its replacement.
    let focusedRow = view.window?.firstResponder as? SidebarNavButton
    let refocusTarget = focusedRow?.scopeTarget
    let refocusSettings = focusedRow != nil && focusedRow?.scopeTarget == nil
    sidebarDoc.subviews.forEach { if $0 !== sidebarActivePill { $0.removeFromSuperview() } }
    if sidebarActivePill.superview !== sidebarDoc {
      sidebarDoc.addSubview(sidebarActivePill)
    }
    sidebarFooter.subviews.forEach { $0.removeFromSuperview() }

    let sidebarW = lastSidebarWidth
    let insetX: CGFloat = 12
    let w: CGFloat = max(160, sidebarW - insetX * 2)
    let rowH = LibraryTokens.metrics.sidebarRowHeight
    var y: CGFloat = 0
    var activeRect: NSRect?

    func addRow(_ row: SidebarNavButton, target: LibraryScope) {
      let frame = NSRect(x: 0, y: y, width: w, height: rowH)
      row.frame = frame
      if model.activeSection == .library && model.scope == target { activeRect = frame }
      row.onPress = { [weak self] in self?.model.selectScope(target) }
      row.scopeTarget = target
      row.isListTabStop = model.activeSection == .library && model.scope == target
      row.onMove = { [weak self, weak row] step in
        guard let self, let row else { return }
        self.moveSidebarSelection(from: row, by: step)
      }
      sidebarDoc.addSubview(row)
      if animatedSections && !OrbitMotion.reduceMotion {
        if let previous = previousFrames[target] {
          row.frame = previous
        } else {
          row.alphaValue = 0
        }
        NSAnimationContext.runAnimationGroup { context in
          context.duration = SidebarSectionButton.animationDuration
          context.timingFunction = CAMediaTimingFunction(name: .easeOut)
          row.animator().frame = frame
          row.animator().alphaValue = 1
        }
      }
      y += rowH + 2
    }

    func addNav(_ title: String, symbol: String, count: Int?, target: LibraryScope) {
      let selected = model.activeSection == .library && model.scope == target
      addRow(SidebarNavButton(title: title, symbol: symbol, count: count, selected: selected, usesSharedPill: true), target: target)
    }

    func addSectionHeading(_ header: SidebarSectionButton) -> Bool {
      y += 12
      let expanded = !model.settings.librarySectionCollapsed(header.section)
      header.setExpanded(expanded, animated: animatedSections)
      let frame = NSRect(x: 0, y: y, width: w, height: 28)
      header.frame = frame
      sidebarDoc.addSubview(header)
      if header === appsDisclosure && animatedSections && !OrbitMotion.reduceMotion {
        header.frame = previousAppsFrame
        NSAnimationContext.runAnimationGroup { context in
          context.duration = SidebarSectionButton.animationDuration
          context.timingFunction = CAMediaTimingFunction(name: .easeOut)
          header.animator().frame = frame
        }
      }
      header.onSetExpanded = { [weak self, weak header] expanded in
        guard let self, let header else { return }
        self.model.settings.setLibrarySectionCollapsed(!expanded, section: header.section)
        if !expanded { self.view.window?.makeFirstResponder(header) }
        self.rebuildSidebar(animatedPill: false, animatedSections: true)
      }
      y += 28
      return expanded
    }

    addNav("All Clips", symbol: "square.stack", count: model.stats?.totalItems, target: .all)
    addNav("Texts", symbol: "text.alignleft", count: model.stats?.textItems, target: .texts)
    addNav("Images", symbol: "photo", count: model.stats?.imageItems, target: .images)
    addNav("Pinned", symbol: "pin", count: model.stats?.pinnedItems, target: .pinned)

    if addSectionHeading(categoryDisclosure) {
      for category in LibraryCategory.allCases where category != .images {
        addNav(category.displayName, symbol: category.symbolName, count: nil, target: .category(category))
      }
    }

    if let apps = model.stats?.topApps, !apps.isEmpty, addSectionHeading(appsDisclosure) {
      for bucket in apps {
        let target = LibraryScope.app(bucket.bundleID)
        let selected = model.activeSection == .library && model.scope == target
        addRow(SidebarNavButton(
          title: model.appDisplayName(for: bucket.bundleID),
          symbol: "app",
          appIcon: model.appInfos[bucket.bundleID]?.icon,
          count: bucket.count,
          selected: selected,
          usesSharedPill: true
        ), target: target)
      }
    }

    if let targetFrame = activeRect {
      sidebarActivePill.isHidden = false
      let shouldGlide = animatedPill && !OrbitMotion.reduceMotion && lastSidebarPillFrame != nil && lastSidebarPillFrame != targetFrame
      if shouldGlide {
        // No write to the previous target first: a glide already in flight carries on from where
        // the pill is on screen instead of jumping back.
        NSAnimationContext.runAnimationGroup { ctx in
          ctx.duration = 0.22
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

    sidebarDoc.frame = NSRect(x: 0, y: 0, width: w, height: max(y + 12, sidebarScroll.bounds.height))

    // Footer: Settings only. Export folders live in Settings → Exports and in the preview footer.
    let settingsRow = SidebarNavButton(
      title: "Settings",
      symbol: "gearshape",
      shortcutHint: "⌘,",
      selected: model.activeSection == .settings,
      usesSharedPill: false
    )
    settingsRow.frame = NSRect(x: insetX, y: 10, width: w, height: rowH)
    settingsRow.onPress = { [weak self] in self?.model.openSettingsSection() }
    settingsRow.isButtonTabStop = true
    sidebarFooter.addSubview(settingsRow)

    let rows = sidebarRows
    if !rows.contains(where: \.isListTabStop) { rows.first?.isListTabStop = true }
    if let focusedHeader {
      view.window?.makeFirstResponder(focusedHeader)
    } else if let refocusTarget, let row = rows.first(where: { $0.scopeTarget == refocusTarget }) {
      view.window?.makeFirstResponder(row)
      row.scrollToVisible(row.bounds)
    } else if refocusSettings {
      view.window?.makeFirstResponder(settingsRow)
    }
    refreshSidebarHover()
  }

  private func updateSidebarSelection(animatedPill: Bool) {
    let rows = sidebarRows
    guard !rows.isEmpty else {
      rebuildSidebar(animatedPill: animatedPill)
      return
    }
    var activeRect: NSRect?
    for row in rows {
      let selected = model.activeSection == .library && row.scopeTarget == model.scope
      row.setSelected(selected)
      row.isListTabStop = selected
      if selected { activeRect = row.frame }
    }
    if !rows.contains(where: \.isListTabStop) { rows.first?.isListTabStop = true }
    if let settingsRow = sidebarFooter.subviews.first(where: { $0 is SidebarNavButton }) as? SidebarNavButton {
      settingsRow.setSelected(model.activeSection == .settings)
    }
    if let targetFrame = activeRect {
      sidebarActivePill.isHidden = false
      let shouldGlide = animatedPill && !OrbitMotion.reduceMotion && lastSidebarPillFrame != nil && lastSidebarPillFrame != targetFrame
      if shouldGlide {
        NSAnimationContext.runAnimationGroup { ctx in
          ctx.duration = 0.22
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
    refreshSidebarHover()
  }

  private var sidebarRows: [SidebarNavButton] {
    sidebarDoc.subviews.compactMap { $0 as? SidebarNavButton }.sorted { $0.frame.minY < $1.frame.minY }
  }

  private func moveSidebarSelection(from row: SidebarNavButton, by step: Int) {
    let rows = sidebarRows
    guard let index = rows.firstIndex(where: { $0 === row }) else { return }
    let next = rows[min(max(index + step, 0), rows.count - 1)]
    guard next !== row else { return }
    view.window?.makeFirstResponder(next)
    next.onPress?() // rebuilds the sidebar; focus follows to the new row for this scope
  }

  private func syncHeaderStats() {
    headingLabel.attributedStringValue = OrbitMotion.headingAttributed(model.scopeHeading, size: LibraryTokens.type.title, weight: .semibold)
    guard let stats = model.stats else {
      statsLabel.stringValue = ""
      return
    }
    var parts = ["\(stats.totalItems.formatted(.number)) clips", "\(stats.todayItems.formatted(.number)) today"]
    if stats.storageBytes > 0 {
      parts.append(ByteCountFormatter.string(fromByteCount: Int64(stats.storageBytes), countStyle: .file))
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
    let needsLoadMore = model.nextCursor != nil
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
    let m = LibraryTokens.metrics
    switch feedRow {
    case .item(let item): return item.panel == .images ? m.imageRowHeight : m.textRowHeight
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
      hovered: hoveredRowIndex == row
    )
    for key in ["orbit.enter.opacity", "orbit.enter.transform"] { cell.layer?.removeAnimation(forKey: key) }
    cell.onCopy = { [weak self, weak cell] copied in
      guard let self, let cell, cell.isDescendant(of: self.feedTable), cell.itemID == item.id else { return }
      self.model.copy(item, onCopied: copied)
    }
    cell.onMoreMenu = { [weak self] anchor in
      guard let self, anchor.isDescendant(of: self.feedTable),
            self.model.items.contains(where: { $0.id == item.id }) else { return }
      if let probe = LibraryWindow.probeMoreMenu { probe(item.id); return }
      let menu = self.buildMenu(for: item)
      menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height + 2), in: anchor)
    }
  }

  private func rebuildFeedRows(forceReload: Bool = false) {
    // One continuous list (owner, round 4): the time column says when, without day headings.
    let oldRows = feedRows
    var rows: [FeedRow] = model.items.map { .item($0) }
    if model.nextCursor != nil {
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
    feedScroll.isHidden = showEmpty
    if showEmpty, let window = view.window,
       let responder = window.firstResponder as? NSView, responder.isDescendant(of: feedScroll) {
      window.makeFirstResponder(searchField)
    }
    if isEmpty { syncFeedEmptyState() }
    let restingBeforeReload = restingHoverItemID()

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
    } else {
      feedRows = rows
      feedTable.reloadData()
      markFeedRowsSeen()
      hoveredRowIndex = nil
    }
    isRefreshingHoverAfterReload = true
    hoverRestingItemAtReload = restingBeforeReload
    feedTable.refreshHover(atWindowPoint: pointerInWindow())
    hoverRestingItemAtReload = nil
    isRefreshingHoverAfterReload = false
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
      feedEmptySubtitle.stringValue = "Try fewer words, or search every clip from All Clips."
      feedEmptyClearBtn.isHidden = false
    } else {
      feedEmptyClearBtn.isHidden = true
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
      folderIcon.image = nil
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
      let font: NSFont = category == .code
        ? .monospacedSystemFont(ofSize: t.code, weight: .regular)
        : .systemFont(ofSize: t.preview, weight: .regular)
      let paragraph = NSMutableParagraphStyle()
      paragraph.lineSpacing = category == .code ? 3 : 4
      if itemChanged || previewTextView.string != text {
        previewTextView.textStorage?.setAttributedString(NSAttributedString(
          string: text,
          attributes: [
            .font: font,
            .foregroundColor: LibraryPalette.primaryText,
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

    let saveTitle = isImage ? "Save Image" : "Save .txt"
    if titleFlashTasks[ObjectIdentifier(primarySaveBtn)] == nil, primarySaveBtn.title != saveTitle {
      primarySaveBtn.title = saveTitle
    }
    primarySaveBtn.toolTip = isImage ? "Save to your images folder" : "Save to a private .txt in your secure folder"
    plainTextBtn.isHidden = isImage

    let folderURL = isImage
      ? model.settings.resolvedImageExportDirectory
      : ClipboardExporter.ownedSecureDirectory(for: model.settings.resolvedSecureTextExportDirectory)
    folderIcon.image = NSImage(systemSymbolName: isImage ? "folder" : "lock", accessibilityDescription: isImage ? "Images folder" : "Secure texts folder")?
      .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
    folderPathLabel.stringValue = (folderURL.path as NSString).abbreviatingWithTildeInPath
    folderPathLabel.toolTip = folderURL.path
    folderPathLabel.setAccessibilityLabel((isImage ? "Images save to " : "Secure texts save to ") + folderPathLabel.stringValue)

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
    let noun = isImage ? "Image" : "Text"
    detailsNameLabel.stringValue = item.sourceApp.map { "\(noun) from \(model.appDisplayName(for: $0))" } ?? noun
    detailsBadge.configure(category: category, appName: item.sourceApp.map { model.appDisplayName(for: $0) },
                           appIcon: item.sourceApp.flatMap { model.appInfos[$0]?.icon })
    detailsBadge.onPress = { [weak self] in
      self?.model.selectScope(category == .images ? .images : .category(category))
    }
    let kind = isImage ? (facts?.formatName ?? "Image") : category.displayName
    detailsKindLabel.stringValue = ([kind] + [size].compactMap { $0 }).joined(separator: " · ")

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
    // Finder's order: dates, then properties, then provenance.
    var rows: [Row] = [
      Row(label: "First copied", value: date(item.firstCopiedAt)),
      Row(label: "Last copied", value: date(item.lastCopiedAt)),
      Row(label: "Times copied", value: item.numberOfCopies.formatted(.number)),
    ]
    var stats: TextStats?
    if isImage {
      let px = model.selectedImagePixelSize
      if px.width > 0, px.height > 0 { rows.append(Row(label: "Dimensions", value: "\(Int(px.width)) × \(Int(px.height))")) }
    } else if let text = model.selectedTextPreview {
      let computed = textStats(for: item.id, text: text)
      stats = computed
      rows.append(Row(label: "Characters", value: computed.characters))
    }
    // Where / Source URL (round 4): important, so it stays in the collapsed rows. Display only.
    var collapsed = Self.collapsedDetailRows
    if let location = model.location(for: item) {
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
    if isImage, let profile = facts?.colorProfile { rows.append(Row(label: "Colour profile", value: profile)) }
    if let size { rows.append(Row(label: "Size", value: size)) }
    if let bundleID = item.sourceApp {
      rows.append(Row(label: "Source", value: model.appDisplayName(for: bundleID), icon: model.appInfos[bundleID]?.icon))
    } else {
      rows.append(Row(label: "Source", value: "Unknown app"))
    }
    rows.append(Row(label: "Category", value: category.displayName))

    collapsedRowLimit = collapsed
    detailsMoreBtn.isHidden = rows.count <= collapsed
    detailsMoreBtn.setTitleText(detailsExpanded ? "Show Less" : "Show More")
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
          tooltip: row.tooltip, dimmed: row.dimmed, action: row.action, actionName: row.actionName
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
    model.updateQuery("")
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
    searchBox.borderColor = isSearchEditing ? LibraryPalette.borderFocus : LibraryPalette.border
    searchBox.applyLayerStyle()
    // The glow is the keyboard-focus cue; masksToBounds is off so the shadow can show.
    searchBox.layer?.masksToBounds = false
    CATransaction.begin()
    CATransaction.setDisableActions(OrbitMotion.reduceMotion)
    CATransaction.setAnimationDuration(0.15)
    searchBox.layer?.shadowOpacity = isSearchEditing ? (theme.isLight ? 0.25 : 0.35) : 0
    CATransaction.commit()
    searchIcon.contentTintColor = isSearchEditing ? LibraryPalette.accent : LibraryPalette.mutedText
  }

  // MARK: Layout (4/8 pt grid)

  private func layoutAll() {
    let bounds = view.bounds
    guard bounds.width > 0, bounds.height > 0 else { return }
    lastLaidOutSize = bounds.size
    let sidebarW = currentSidebarWidth(for: bounds.width)
    if sidebarW != lastSidebarWidth {
      lastSidebarWidth = sidebarW
      rebuildSidebar(animatedPill: false)
    }
    backdrop.frame = bounds
    sidebarView.frame = NSRect(x: 0, y: 0, width: sidebarW, height: bounds.height)
    sidebarDivider.frame = NSRect(x: sidebarW, y: 0, width: 1, height: bounds.height)

    // Sidebar: a clear brand row under the traffic lights; the mark matches the 21 pt name.
    let brandRowY: CGFloat = 42
    let brandRowH: CGFloat = 28
    brandMark.frame = NSRect(x: 18, y: brandRowY + 2, width: 38, height: 24)
    let titleH = ceil(brandTitle.attributedStringValue.size().height)
    brandTitle.frame = NSRect(x: 62, y: brandRowY + floor((brandRowH - titleH) / 2), width: max(60, sidebarW - 78), height: titleH)

    let footerH: CGFloat = LibraryTokens.metrics.sidebarRowHeight + 20
    sidebarFooter.frame = NSRect(x: 0, y: bounds.height - footerH, width: sidebarW, height: footerH)
    sidebarFooterDivider.frame = NSRect(x: 12, y: bounds.height - footerH - 1, width: sidebarW - 24, height: 1)
    let scrollTop: CGFloat = 88
    let scrollInsetX: CGFloat = 12
    sidebarScroll.frame = NSRect(
      x: scrollInsetX,
      y: scrollTop,
      width: max(120, sidebarW - scrollInsetX * 2),
      height: max(0, bounds.height - scrollTop - footerH - 4)
    )
    let docW = max(120, sidebarW - scrollInsetX * 2)
    if sidebarDoc.frame.width != docW || sidebarDoc.frame.height < sidebarScroll.bounds.height {
      sidebarDoc.frame = NSRect(x: 0, y: 0, width: docW, height: max(sidebarDoc.frame.height, sidebarScroll.bounds.height))
    }
    refreshSidebarHover()

    let compact = bounds.width < 1040
    let padX: CGFloat = compact ? 16 : 24
    let padTop: CGFloat = 24
    let padBottom: CGFloat = compact ? 16 : 20
    let workX = sidebarW + 1
    let workW = max(0, bounds.width - workX)
    workspace.frame = NSRect(x: workX, y: 0, width: workW, height: bounds.height)
    let contentFrame = NSRect(
      x: padX,
      y: padTop,
      width: max(0, workW - padX * 2),
      height: max(0, bounds.height - padTop - padBottom)
    )
    settingsVC?.view.frame = contentFrame
    libraryContainer.frame = contentFrame
    let lw = libraryContainer.bounds.width
    let lh = libraryContainer.bounds.height

    let exportSize = exportViewBtn.intrinsicContentSize
    let exportW = ceil(exportSize.width)
    // The header is a card like the ones below it: same left and right edges, the same 16 pt
    // inset for its content, and the feed's 12 pt gap beneath it. Without a plate (the opaque
    // designs) the text itself sits on the cards' edges.
    let splitTop: CGFloat = 64
    let header = NSRect(x: 0, y: -8, width: lw, height: splitTop - 12 + 8)
    let inset: CGFloat = headerPlate.isHidden ? 0 : 16
    headerPlate.frame = header
    exportViewBtn.frame = NSRect(x: max(0, lw - exportW - inset), y: floor(header.midY - exportSize.height / 2),
                                 width: exportW, height: exportSize.height)
    let headingH: CGFloat = 28, statsH: CGFloat = 16, headingGap: CGFloat = 2
    let headingY = floor(header.midY - (headingH + headingGap + statsH) / 2)
    let headingW = max(120, exportViewBtn.frame.minX - inset - 16)
    headingLabel.frame = NSRect(x: inset, y: headingY, width: headingW, height: headingH)
    statsLabel.frame = NSRect(x: inset, y: headingY + headingH + headingGap, width: headingW, height: statsH)

    // Exact 50/50 split between feed and preview, invariant to the toast.
    let gutter: CGFloat = compact ? 12 : 16
    let splitH = max(120, lh - splitTop)
    let leftW = max(240, floor((lw - gutter) / 2))
    let rightX = leftW + gutter
    let rightW = max(240, lw - rightX)

    let searchH: CGFloat = 32
    searchBox.frame = NSRect(x: 0, y: splitTop, width: leftW, height: searchH)
    searchIcon.frame = NSRect(x: 11, y: 9, width: 14, height: 14)
    searchHintLabel.frame = NSRect(x: leftW - 44, y: 8, width: 32, height: 16)
    searchClearBtn.frame = NSRect(x: leftW - 30, y: 6, width: 20, height: 20)
    let fieldH = ceil(searchField.fittingSize.height)
    searchField.frame = NSRect(x: 32, y: floor((searchH - fieldH) / 2), width: max(80, leftW - 80), height: fieldH)

    let feedTop = splitTop + searchH + 12
    let feedRect = NSRect(x: 0, y: feedTop, width: leftW, height: max(80, lh - feedTop))
    feedBackdrop.frame = feedRect
    feedScroll.frame = NSRect(x: 2, y: 4, width: max(80, feedRect.width - 4), height: max(60, feedRect.height - 8))
    feedTable.tableColumns.first?.width = max(120, feedScroll.contentSize.width)
    feedEmptyView.frame = feedRect
    layoutFeedEmptyState()

    previewCard.frame = NSRect(x: rightX, y: splitTop, width: rightW, height: splitH)
    layoutPreviewCard()
    layoutToastOverlay()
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
    let lw = libraryContainer.bounds.width
    let revealW: CGFloat = bannerRevealBtn.isHidden ? 0 : max(44, ceil(bannerRevealBtn.fittingWidth))
    let textW = min(340, ceil(bannerText.fittingSize.width) + 2)
    let toastW = min(lw - 24, 34 + textW + (revealW > 0 ? revealW + 8 : 10))
    let toastH: CGFloat = 32
    let anchorRight = max(toastW, exportViewBtn.frame.minX - 12)
    bannerView.frame = NSRect(x: max(12, anchorRight - toastW), y: floor(exportViewBtn.frame.midY - toastH / 2),
                              width: toastW, height: toastH)
    bannerIcon.frame = NSRect(x: 10, y: 8, width: 16, height: 16)
    if revealW > 0 {
      bannerRevealBtn.frame = NSRect(x: toastW - revealW - 4, y: 4, width: revealW, height: 24)
    }
    bannerText.frame = NSRect(x: 32, y: 7, width: max(56, toastW - 38 - (revealW > 0 ? revealW + 4 : 0)), height: 18)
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

    // Finder column-view preview. Standard: the content centred in the top two thirds, the
    // details in the bottom third under a hairline. Tall images and long text take up to ~74%;
    // the details then keep their fixed parts and the Information rows scroll.
    let pad: CGFloat = 16
    let gap: CGFloat = 12
    let rowH = Self.detailRowHeight
    // Round 5: the save-folder path bar sits at the top-left; the content starts under it.
    let pathBarH: CGFloat = 32
    let top: CGFloat = 10 + pathBarH + 8
    let detailsHeadH: CGFloat = 12 + 18 + 2 + 16 + 12 + 18 + 4
    let contentW = max(40, pw - pad * 2)
    let actionRows = actionButtonRows(width: contentW)
    let actionsH = actionRows.map { row in row.map { $0.intrinsicContentSize.height }.max() ?? 0 }.reduce(0, +)
      + Self.actionRowGap * CGFloat(max(0, actionRows.count - 1))
    let detailsFootH: CGFloat = 8 + actionsH + 12
    let detailsMinH = detailsHeadH + detailsFootH + rowH * 2
    // The standard third always shows the collapsed Information rows whole.
    let collapsedRowsH = rowH * CGFloat(min(max(detailsRowCount, 2), collapsedRowLimit))
    let standardDetailsH = max(floor(ph / 3), detailsHeadH + detailsFootH + collapsedRowsH + 4)
    let standardAreaH = max(80, ph - top - gap - standardDetailsH)
    let naturalH = previewContentHeight(width: contentW, maxHeight: .greatestFiniteMagnitude)
    let isLarge = naturalH > standardAreaH
    let detailsH = isLarge ? max(detailsMinH, floor(ph * 0.26)) : standardDetailsH
    let areaH = max(80, ph - top - gap - detailsH)
    let contentH = min(naturalH, areaH)
    // Short content sits in the middle of its area, not glued to the top.
    let contentRect = NSRect(x: pad, y: top + floor((areaH - contentH) / 2), width: contentW, height: contentH)
    layoutPathBar(NSRect(x: pad, y: 10, width: contentW, height: pathBarH))
    let rowsH = max(0, detailsH - detailsHeadH - detailsFootH)

    // Text: a sheet sized to the text (short text stays compact; long text takes the space).
    previewTextSheet.frame = contentRect
    let scrollRect = contentRect.insetBy(dx: 1, dy: 1)
    if previewTextScroll.frame != scrollRect { previewTextScroll.frame = scrollRect }
    let textWidth = previewTextScroll.contentSize.width
    if previewTextView.frame.width != textWidth {
      // widthTracksTextView keeps the container inside the text insets.
      previewTextView.setFrameSize(NSSize(width: textWidth, height: previewTextView.frame.height))
    }

    // Image: a frame with the image's own proportions, never larger than its actual size.
    previewImageView.frame = imageFrame(in: contentRect)
    previewSpinner.frame = NSRect(x: floor((pw - 16) / 2), y: contentRect.midY - 8, width: 16, height: 16)

    // The details own the bottom of the pane; their top edge is a hairline.
    let detailsY = ph - detailsH
    detailsDivider.frame = NSRect(x: pad, y: detailsY, width: contentW, height: 1)
    previewDetails.frame = NSRect(x: 0, y: detailsY, width: pw, height: detailsH)

    // Round 6: the badge sits at the title line's right, above Show More; the title truncates first.
    let badgeW = min(detailsBadge.fittingWidth, floor(contentW * 0.6))
    let badgeH = CategoryBadgeView.fittingHeight
    detailsBadge.frame = NSRect(x: pw - pad - badgeW, y: 12 + floor((18 - badgeH) / 2), width: badgeW, height: badgeH)
    detailsNameLabel.frame = NSRect(x: pad, y: 12, width: max(40, contentW - badgeW - 10), height: 18)
    detailsKindLabel.frame = NSRect(x: pad, y: 32, width: contentW, height: 16)
    let headingY: CGFloat = 60
    let moreW = ceil(detailsMoreBtn.fittingWidth)
    detailsMoreBtn.frame = NSRect(x: pw - pad - moreW + 5, y: headingY - 2, width: moreW, height: 20)
    detailsHeading.frame = NSRect(x: pad, y: headingY, width: max(60, contentW - moreW - 8), height: 18)

    let rowsRect = NSRect(x: pad, y: headingY + 22, width: contentW, height: rowsH)
    if detailsRowsScroll.frame != rowsRect { detailsRowsScroll.frame = rowsRect }
    let docW = detailsRowsScroll.contentSize.width
    let docH = max(rowsH, CGFloat(detailsRowCount) * rowH)
    if detailsRowsDoc.frame.size != NSSize(width: docW, height: docH) {
      detailsRowsDoc.setFrameSize(NSSize(width: docW, height: docH))
    }
    for (index, row) in detailRowViews.enumerated() where !row.isHidden {
      row.frame = NSRect(x: 0, y: CGFloat(index) * rowH, width: docW, height: rowH)
    }

    // The actions (the save folder moved to the path bar at the top, round 5): Copy, the noise
    // button, leads as the primary action; each row is centred on the pane.
    var y = detailsH - detailsFootH + 8
    for row in actionRows {
      let rowH = row.map { $0.intrinsicContentSize.height }.max() ?? 0
      let widths = row.map { ceil($0.intrinsicContentSize.width) }
      let total = widths.reduce(0, +) + Self.actionButtonGap * CGFloat(max(0, row.count - 1))
      var x = floor((pw - total) / 2)
      for (button, width) in zip(row, widths) {
        let h = button.intrinsicContentSize.height
        button.frame = NSRect(x: x, y: y + floor((rowH - h) / 2), width: width, height: h)
        x += width + Self.actionButtonGap
      }
      y += rowH + Self.actionRowGap
    }
  }

  private static let actionButtonGap: CGFloat = 8
  private static let actionRowGap: CGFloat = 6

  /// One row when everything fits; otherwise Copy and Save first, then the simple buttons.
  private func actionButtonRows(width: CGFloat) -> [[OrbitButton]] {
    let all = [copyPreviewBtn, primarySaveBtn, plainTextBtn, saveAsBtn].filter { !$0.isHidden }
    func rowWidth(_ row: [OrbitButton]) -> CGFloat {
      row.map { ceil($0.intrinsicContentSize.width) }.reduce(0, +) + actionButtonGapTotal(row.count)
    }
    if rowWidth(all) <= width { return [all] }
    let first = all.filter { $0 === copyPreviewBtn || $0 === primarySaveBtn }
    let rest = all.filter { $0 !== copyPreviewBtn && $0 !== primarySaveBtn }
    return [first, rest].filter { !$0.isEmpty }
  }

  private func actionButtonGapTotal(_ count: Int) -> CGFloat { Self.actionButtonGap * CGFloat(max(0, count - 1)) }

  /// Round 6: Reveal and Change sit at a fixed spot in the pane's top-right corner, anchored to its
  /// edge, so no clip moves them. The icon and abbreviated folder (full path in the tooltip) take
  /// the left and truncate in the middle before they reach the buttons.
  private func layoutPathBar(_ frame: NSRect) {
    pathBar.frame = frame
    let h = frame.height
    let changeSize = folderChangeBtn.intrinsicContentSize
    let revealSize = folderRevealBtn.intrinsicContentSize
    let changeW = ceil(changeSize.width)
    let revealW = ceil(revealSize.width)
    folderChangeBtn.frame = NSRect(x: frame.width - changeW, y: floor((h - changeSize.height) / 2),
                                   width: changeW, height: changeSize.height)
    folderRevealBtn.frame = NSRect(x: folderChangeBtn.frame.minX - Self.actionButtonGap - revealW,
                                   y: floor((h - revealSize.height) / 2), width: revealW, height: revealSize.height)
    let iconW: CGFloat = 14
    let pathX = iconW + 6
    let pathW = max(0, min(ceil(folderPathLabel.attributedStringValue.size().width) + 4,
                           folderRevealBtn.frame.minX - 10 - pathX))
    // Round 7: the icon and the path text share the buttons' centre line. Each is placed by its
    // visible box, not its view frame: the symbol by its alignment rect (SF Symbols carry baseline
    // padding below the glyph), the text by its cap height above the baseline the label reports.
    let centerY = folderChangeBtn.frame.midY
    if let image = folderIcon.image {
      let size = image.size
      let glyph = image.alignmentRect
      // The image view is exactly the image's size, so the image draws at its origin. The view is
      // unflipped inside the flipped bar: the glyph's centre is `size.height - glyph.midY` from its top.
      folderIcon.frame = pathBar.backingAlignedRect(
        NSRect(x: iconW / 2 - glyph.midX, y: centerY - (size.height - glyph.midY), width: size.width, height: size.height),
        options: .alignAllEdgesNearest)
    } else {
      folderIcon.frame = NSRect(x: 0, y: floor(centerY - iconW / 2), width: iconW, height: iconW)
    }
    let labelH = ceil(folderPathLabel.intrinsicContentSize.height)
    folderPathLabel.frame = NSRect(x: pathX, y: 0, width: pathW, height: labelH)
    let capHeight = folderPathLabel.font?.capHeight ?? 0
    let capMidFromTop = folderPathLabel.firstBaselineOffsetFromTop - capHeight / 2
    folderPathLabel.frame = pathBar.backingAlignedRect(
      NSRect(x: pathX, y: centerY - capMidFromTop, width: pathW, height: labelH), options: .alignAllEdgesNearest)
  }

  /// The height the shown content wants (Finder sizes its preview to the file).
  private func previewContentHeight(width: CGFloat, maxHeight: CGFloat) -> CGFloat {
    if !previewImageView.isHidden {
      let natural = naturalImageSize()
      guard natural.width > 0, natural.height > 0 else { return min(maxHeight, 220) }
      let fit = min(1, width / natural.width)
      return min(maxHeight, max(120, floor(natural.height * fit)))
    }
    if !previewTextScroll.isHidden {
      // Long text fills the space without measuring all of it.
      if previewTextView.string.utf16.count > 6_000 { return maxHeight }
      guard let manager = previewTextView.layoutManager, let container = previewTextView.textContainer else { return maxHeight }
      // Measure at the width the text will have (overlay scrollers take none of it).
      let textWidth = width - 2
      if previewTextView.frame.width != textWidth {
        previewTextView.setFrameSize(NSSize(width: textWidth, height: previewTextView.frame.height))
      }
      manager.ensureLayout(for: container)
      let used = manager.usedRect(for: container).height + previewTextView.textContainerInset.height * 2 + 2
      return min(maxHeight, max(64, ceil(used)))
    }
    return min(maxHeight, 180)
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
    let fit = min(1, rect.width / natural.width, rect.height / natural.height)
    let w = max(min(rect.width, 160), floor(natural.width * fit))
    return NSRect(x: rect.minX + floor((rect.width - w) / 2), y: rect.minY, width: w, height: rect.height)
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

  func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
    // Down arrow / Return move from the search field into the results.
    if commandSelector == #selector(NSResponder.moveDown(_:)) || commandSelector == #selector(NSResponder.insertNewline(_:)) {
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

  @objc private func clickedFeedRow() {
    let row = feedTable.clickedRow
    guard row >= 0, row < feedRows.count else { return }
    if case .item(let item) = feedRows[row] {
      lastPreviewFromHover = false
      lockSelection()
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
    if delta > 0, let currentPos, currentPos == itemIndices.count - 1, model.nextCursor != nil {
      model.loadMore()
      return
    }
    let nextPos: Int
    if let currentPos {
      nextPos = max(0, min(itemIndices.count - 1, currentPos + delta))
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
    guard mode != .off else { return }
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
    titleFlashTasks.values.forEach { $0.task.cancel() }
    titleFlashTasks.removeAll()
    for button in [exportViewBtn, primarySaveBtn, saveAsBtn, copyPreviewBtn, plainTextBtn, folderChangeBtn, folderRevealBtn] {
      button.target = nil
      button.action = nil
    }
    buttonActions.removeAll()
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
