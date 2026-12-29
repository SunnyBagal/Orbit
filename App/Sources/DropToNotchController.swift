import AppKit
import ClipCore
import Dispatch
import Foundation
import os

private struct SendableSnapshotBox: @unchecked Sendable {
  let snapshot: any PasteboardSnapshot
}

/// Coordinates drag-only global monitoring, lazy notch highlight / drop card panels,
/// `DropStateMachine`, and off-main `DropIngestor` ingestion (D001–D004, SPEC:284–301).
///
/// Zero idle cost: allocates no panels, views, or timers until a drag begins, and tears down
/// every panel and timer immediately when the drag cancels or its completion banner dismisses.
/// Never reads drag pasteboard contents before drop and never touches `NSPasteboard.general`.
@MainActor
final class DropToNotchController {
  struct ScreenTarget: Equatable {
    let geometry: NotchGeometry
    let hasPhysicalNotch: Bool

    static func == (lhs: ScreenTarget, rhs: ScreenTarget) -> Bool {
      lhs.geometry.screenFrame == rhs.geometry.screenFrame &&
        lhs.geometry.notchRect == rhs.geometry.notchRect &&
        lhs.hasPhysicalNotch == rhs.hasPhysicalNotch
    }
  }

  private let store: ClipStore
  private let dragChangeCount: () -> Int
  private let dragAdvertisedTypes: () -> [String]
  private let screenForPoint: (NSPoint) -> ScreenTarget?
  private let isMouseButtonDown: () -> Bool
  private let frontmostAppBundleID: () -> String?
  private let now: () -> Date
  private let savedDismissDuration: TimeInterval
  private let rejectedDismissDuration: TimeInterval
  private let mouseUpGraceDuration: TimeInterval
  private let watchdogInterval: TimeInterval
  /// Where accepted drops are stored. `HistoryWriters` replaces it before `start()`.
  var workQueue: DispatchQueue
  private let ingest: @Sendable (DropIngestor, any PasteboardSnapshot, CaptureContext) throws -> DropIngestOutcome
  private let log = Logger(subsystem: "com.sunnybagal.orbit", category: "drop")

  private var eventMonitor: Any?
  var openShelfFrame: (() -> NSRect?)?
  var shelfDestination: (() -> (Shelf, ShakeLevel)?)?
  var onShelfDrop: ((ItemID, UUID) -> Void)?
  private var shake = ShelfShake()
  private var shelf: Shelf?
  private var lastDragChangeCount: Int
  /// The app in front when the newest drag began. At the drop another one can be.
  private var dragOrigin: (changeCount: Int, app: String?)?
  /// The change count of the newest drag, when that was a clip from Orbit. It is stored already.
  private var ownDrag: Int?
  private var stateMachine = DropStateMachine()
  private var activeScreen: ScreenTarget?
  private var dragConfirmedByChangeCount = false
  private var isIngestingDrop = false
  private var generation: UInt64 = 0
  private var acceptingDrops = true
  private var quitGeneration: UInt64 = 0
  private let pendingWrites = DispatchGroup()
  private var writesInFlight = 0
  /// An accepted drop isn't saved yet.
  var isSaving: Bool { writesInFlight > 0 }

  private(set) var highlightPanel: NotchHighlightPanel?
  private(set) var cardPanel: DropCardPanel?
  private var dismissTimer: Timer?
  private var mouseUpGraceTimer: Timer?
  private var watchdogTimer: Timer?

  /// True while a drag session or drop-result banner is active (suppresses `openOnHover`).
  private(set) var isDragActive = false

  /// Current drop-to-notch feedback state.
  var state: DropCardState { stateMachine.state }

  /// Called on the main thread after a drop successfully saves an item to `store`.
  var onSaved: ((ItemID, DropKind) -> Void)?
  /// Called on the main thread when a drop couldn't be written to `store`.
  var onSaveFailed: ((StorageFailure) -> Void)?
  /// Called on the main thread when a privacy rule, Ignore Next Copy included, rejected a drop.
  var onPrivacyFiltered: (() -> Void)?
  /// Called on the main thread when `isDragActive` toggles.
  var onDragActiveChange: ((Bool) -> Void)?
  /// Called on the main thread when the left button is released over another app.
  var onMouseUp: (() -> Void)?
  /// Called on the main thread whenever `state` changes.
  var onStateChange: ((DropCardState) -> Void)?

  private var isTerminalState: Bool {
    switch stateMachine.state {
    case .dropped, .rejected: true
    default: false
    }
  }

  init(
    store: ClipStore,
    dragChangeCount: @escaping () -> Int = { NSPasteboard(name: .drag).changeCount },
    dragAdvertisedTypes: @escaping () -> [String] = {
      DropCardView.advertisedTypes(from: NSPasteboard(name: .drag))
    },
    screenForPoint: @escaping (NSPoint) -> ScreenTarget? = { point in
      guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main else {
        return nil
      }
      return ScreenTarget(geometry: NotchGeometry(screen: screen), hasPhysicalNotch: screen.safeAreaInsets.top > 0)
    },
    isMouseButtonDown: @escaping () -> Bool = { (NSEvent.pressedMouseButtons & 1) != 0 },
    frontmostAppBundleID: @escaping () -> String? = {
      NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    },
    now: @escaping () -> Date = { Date() },
    savedDismissDuration: TimeInterval = 0.6,
    rejectedDismissDuration: TimeInterval = 1.4,
    mouseUpGraceDuration: TimeInterval = 0.14,
    watchdogInterval: TimeInterval = 0.25,
    workQueue: DispatchQueue = DispatchQueue(label: "com.sunnybagal.orbit.drop", qos: .userInitiated),
    ingest: @escaping @Sendable (DropIngestor, any PasteboardSnapshot, CaptureContext) throws -> DropIngestOutcome = {
      try $0.ingest($1, context: $2)
    }
  ) {
    self.store = store
    self.dragChangeCount = dragChangeCount
    self.dragAdvertisedTypes = dragAdvertisedTypes
    self.screenForPoint = screenForPoint
    self.isMouseButtonDown = isMouseButtonDown
    self.frontmostAppBundleID = frontmostAppBundleID
    self.now = now
    self.savedDismissDuration = savedDismissDuration
    self.rejectedDismissDuration = rejectedDismissDuration
    self.mouseUpGraceDuration = mouseUpGraceDuration
    self.watchdogInterval = watchdogInterval
    self.workQueue = workQueue
    self.ingest = ingest
    self.lastDragChangeCount = dragChangeCount()
  }

  func start() {
    acceptingDrops = true
    guard eventMonitor == nil else { return }
    lastDragChangeCount = dragChangeCount()
    eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
      let type = event.type
      MainActor.assumeIsolated {
        guard let self else { return }
        switch type {
        case .leftMouseDragged:
          self.handleDragMoved(at: NSEvent.mouseLocation)
        case .leftMouseUp:
          self.handleDragEnded()
          self.onMouseUp?()
        default:
          break
        }
      }
    }
  }

  func stop() {
    if let monitor = eventMonitor {
      NSEvent.removeMonitor(monitor)
      eventMonitor = nil
    }
    cancel()
  }

  /// Stop admission synchronously; ordinary cancel/stop still permit a later drop.
  func stopForQuit() {
    guard acceptingDrops else { return }
    acceptingDrops = false
    quitGeneration &+= 1
    stop()
  }

  /// Includes every admitted write, even one whose UI session was already cancelled.
  func drainForQuit() async {
    await withCheckedContinuation { continuation in
      pendingWrites.notify(queue: .main) { continuation.resume() }
    }
  }

  /// Processes a drag pointer sample in screen coordinates (called by the global drag monitor or probes).
  func handleDragMoved(at point: NSPoint) {
    let currentCount = dragChangeCount()
    // A drag can begin while the card of the last one still shows.
    if currentCount != dragOrigin?.changeCount ?? lastDragChangeCount {
      dragOrigin = (currentCount, frontmostAppBundleID())
      ownDrag = dragAdvertisedTypes().contains(ClipDrag.type.rawValue) ? currentCount : nil
    }
    guard ownDrag != currentCount, acceptingDrops, !isIngestingDrop, !isTerminalState else { return }
    guard let screen = screenForPoint(point) else { return }

    let hasPasteboardDrag = currentCount != lastDragChangeCount

    if !isDragActive {
      guard hasPasteboardDrag || DropToNotchGeometry.nearFallbackZone(in: screen.geometry).contains(point) else {
        return
      }
      beginDragSession(on: screen, confirmedByChangeCount: hasPasteboardDrag)
    } else {
      if hasPasteboardDrag { dragConfirmedByChangeCount = true }
      if activeScreen != screen {
        updateActiveScreen(screen)
      }
    }

    guard let activeScreen else { return }
    let geometry = activeScreen.geometry

    // While the pointer is hovering inside the drop card, AppKit's NSDraggingDestination owns transitions.
    if case .hovering = stateMachine.state {
      return
    }

    if shelf != nil { return }
    if cardPanel == nil, dragConfirmedByChangeCount, let (target, level) = shelfDestination?(),
       shake.moved(point, at: ProcessInfo.processInfo.systemUptime, level: level) {
      shelf = target
      showCardPanel(in: geometry, kind: DropKind.classify(types: dragAdvertisedTypes()))
      if let cardPanel {
        let size = cardPanel.frame.size, bounds = geometry.screenFrame.insetBy(dx: 8, dy: 8)
        let x = min(max(bounds.minX, point.x - size.width / 2), bounds.maxX - size.width)
        let y = min(max(bounds.minY, point.y - size.height / 2), bounds.maxY - size.height)
        cardPanel.setFrameOrigin(NSPoint(x: x, y: y))
      }
      return
    }

    if cardPanel != nil {
      if !DropToNotchGeometry.activeCardZone(in: geometry).contains(point) {
        if dragConfirmedByChangeCount {
          tearDownCardPanel()
          transition(.near)
        } else {
          cancel()
        }
      }
      return
    }

    let shouldOpenCard: Bool
    if dragConfirmedByChangeCount {
      shouldOpenCard = DropToNotchGeometry.reachZone(in: geometry).contains(point)
    } else {
      shouldOpenCard = geometry.notchRect.insetBy(dx: -16, dy: -16).contains(point)
    }

    // The history card would overlap the open shelf's drop target.
    if shouldOpenCard, openShelfFrame?()?.contains(point) != true {
      let kind = DropKind.classify(types: dragAdvertisedTypes())
      showCardPanel(in: geometry, kind: kind)
    } else if !dragConfirmedByChangeCount && !DropToNotchGeometry.nearFallbackZone(in: geometry).contains(point) {
      cancel()
    }
  }

  /// Processes mouse-up (or watchdog button release) at the end of a drag.
  func handleDragEnded() {
    guard acceptingDrops, isDragActive, !isIngestingDrop, !isTerminalState else { return }
    if case .hovering = stateMachine.state {
      // macOS can deliver global leftMouseUp a tick before performDragOperation; give the drop priority.
      scheduleMouseUpGrace()
    } else {
      cancel()
    }
  }

  /// A clip dragged from Orbit is stored already and never comes in a second time.
  private static func isOwn(_ snapshot: any PasteboardSnapshot) -> Bool { snapshot.allTypes.contains(ClipDrag.type.rawValue) }

  func handleShelfDrop(snapshot: any PasteboardSnapshot, target: Shelf) -> Bool {
    guard acceptingDrops, !isIngestingDrop, !isTerminalState, !Self.isOwn(snapshot) else { return false }
    shelf = target
    return handleDrop(snapshot: snapshot)
  }

  /// Accepts a drop snapshot (only called after an actual drop) and ingests off the main thread.
  @discardableResult
  func handleDrop(snapshot: any PasteboardSnapshot) -> Bool {
    guard acceptingDrops, !isIngestingDrop, !isTerminalState, !Self.isOwn(snapshot) else { return false }
    cancelMouseUpGrace()
    stopWatchdog()
    isIngestingDrop = true

    if case .idle = stateMachine.state {
      let kind = DropKind.classify(types: Array(snapshot.allTypes))
      transition(.reach(kind))
    } else if case .nearing = stateMachine.state {
      let kind = DropKind.classify(types: Array(snapshot.allTypes))
      transition(.reach(kind))
    }

    let targetGeneration = generation
    let targetQuitGeneration = quitGeneration
    let targetShelf = shelf?.id
    let origin = dragOrigin?.changeCount == dragChangeCount() ? dragOrigin : nil
    let context = CaptureContext(frontmostAppBundleID: origin.map(\.app) ?? frontmostAppBundleID(), now: now())
    let ingestor = DropIngestor(store: store)
    let box = SendableSnapshotBox(snapshot: snapshot)

    pendingWrites.enter()
    writesInFlight += 1
    // The shared queue is `.utility`; the card is waiting, so keep the drop's own priority.
    workQueue.async(qos: .userInitiated, flags: .enforceQoS) { [weak self, ingest, log, pendingWrites] in
      defer { pendingWrites.leave() }
      let outcome: DropIngestOutcome
      do {
        let result = try ingest(ingestor, box.snapshot, context)
        // Its content was fine as far as anyone knows, so don't say that Orbit can't take such a thing.
        if result == .rejected(.unsupported), (box.snapshot as? any TimedPasteboardSnapshot)?.hasFailed == true { throw UnreadCopy() }
        outcome = result
      } catch {
        let failure = StorageFailure(error)
        log.error("drop not saved: \(failure.rawValue, privacy: .public)")
        outcome = .rejected(.saveFailed(failure))
      }
      DispatchQueue.main.async { [weak self] in
        self?.writesInFlight -= 1
        self?.finishDrop(outcome, shelf: targetShelf, generation: targetGeneration, quitGeneration: targetQuitGeneration)
      }
    }
    return true
  }

  /// Immediately cancels any active drag or completion banner and tears down every overlay and timer.
  func cancel() {
    tearDownSession(event: .cancel)
  }

  /// Dismisses a completed/rejected card and tears down every overlay and timer.
  func dismiss() {
    tearDownSession(event: .dismiss)
  }

  // MARK: - Private session helpers

  private func beginDragSession(on screen: ScreenTarget, confirmedByChangeCount: Bool) {
    generation &+= 1
    isDragActive = true
    dragConfirmedByChangeCount = confirmedByChangeCount
    activeScreen = screen
    transition(.near)
    ensureHighlightPanel(on: screen)
    startWatchdog()
    onDragActiveChange?(true)
  }

  private func updateActiveScreen(_ screen: ScreenTarget) {
    if shelf != nil {
      tearDownCardPanel()
      transition(.near)
      shelf = nil
    }
    shake = ShelfShake()
    let notchChanged = activeScreen?.hasPhysicalNotch != screen.hasPhysicalNotch
    activeScreen = screen
    if notchChanged {
      tearDownHighlightPanel()
    }
    ensureHighlightPanel(on: screen)
    cardPanel?.updateGeometry(screen.geometry)
  }

  private func ensureHighlightPanel(on screen: ScreenTarget) {
    if let highlightPanel {
      highlightPanel.updateGeometry(screen.geometry)
      highlightPanel.orderFrontRegardless()
      return
    }
    let panel = NotchHighlightPanel(geometry: screen.geometry, hasPhysicalNotch: screen.hasPhysicalNotch)
    highlightPanel = panel
    panel.orderFrontRegardless()
  }

  private func showCardPanel(in geometry: NotchGeometry, kind: DropKind) {
    transition(.reach(kind))
    let panel: DropCardPanel
    if let existing = cardPanel {
      existing.updateGeometry(geometry)
      panel = existing
    } else {
      panel = DropCardPanel(geometry: geometry)
      wireCardCallbacks(panel.cardView)
      cardPanel = panel
    }
    // A new drag during the previous card's fade-out brings it back at full opacity.
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0
      panel.animator().alphaValue = 1
    }
    panel.cardView.shelfName = shelf?.name
    panel.cardView.newShelfGroup = shelf.flatMap { known in OrbitWorkspace.shared.data.shelves.contains { $0.id == known.id } ? nil : known.group }
    panel.cardView.apply(state: stateMachine.state, animated: false)
    panel.orderFrontRegardless()
  }

  private func wireCardCallbacks(_ cardView: DropCardView) {
    cardView.onDragEntered = { [weak self] kind in
      guard let self, !self.isIngestingDrop, !self.isTerminalState else { return }
      self.cancelMouseUpGrace()
      self.transition(.hover(kind))
      self.cardPanel?.cardView.apply(state: self.stateMachine.state)
    }
    cardView.onDragUpdated = { [weak self] kind in
      guard let self, !self.isIngestingDrop, !self.isTerminalState else { return }
      if self.stateMachine.state != .hovering(kind) {
        self.transition(.hover(kind))
        self.cardPanel?.cardView.apply(state: self.stateMachine.state)
      }
    }
    cardView.onDragExited = { [weak self] in
      guard let self, !self.isIngestingDrop, !self.isTerminalState else { return }
      self.transition(.leaveCard)
      self.cardPanel?.cardView.apply(state: self.stateMachine.state)
    }
    cardView.onPerformDrop = { [weak self] snapshot in
      self?.handleDrop(snapshot: snapshot) ?? false
    }
    cardView.onDragEnded = { [weak self] in
      guard let self, !self.isIngestingDrop, !self.isTerminalState else { return }
      self.cancel()
    }
  }

  private func finishDrop(
    _ outcome: DropIngestOutcome, shelf targetShelf: UUID?, generation targetGeneration: UInt64, quitGeneration acceptedQuitGeneration: UInt64
  ) {
    guard quitGeneration == acceptedQuitGeneration else { return }
    // The card may be gone by now, as when the screens change, but the clip still goes on its shelf and
    // into the open lists, and the failure still has to show.
    if case .saved(let id, let kind) = outcome {
      if let targetShelf { onShelfDrop?(id, targetShelf) }
      onSaved?(id, kind)
    }
    if case .rejected(.saveFailed(let failure)) = outcome { onSaveFailed?(failure) }
    if case .rejected(.privacyFiltered) = outcome { onPrivacyFiltered?() }
    guard generation == targetGeneration else { return }
    isIngestingDrop = false
    lastDragChangeCount = dragChangeCount()
    transition(.complete(outcome))
    tearDownHighlightPanel()

    if let cardPanel {
      // The check is the peak: it snaps to full size instead of shrinking from the hover scale.
      cardPanel.cardView.apply(state: stateMachine.state, animated: false)
      cardPanel.orderFrontRegardless()
    }

    switch outcome {
    case .saved:
      scheduleDismiss(after: savedDismissDuration, generation: targetGeneration)
    case .rejected:
      scheduleDismiss(after: rejectedDismissDuration, generation: targetGeneration)
    }
  }

  private func tearDownSession(event: DropStateMachine.Event) {
    let wasActive = isDragActive
    let previousState = stateMachine.state
    generation &+= 1
    isDragActive = false
    shelf = nil
    shake = ShelfShake()
    isIngestingDrop = false
    dragConfirmedByChangeCount = false
    activeScreen = nil
    lastDragChangeCount = dragChangeCount()

    invalidateTimers()
    tearDownHighlightPanel()
    tearDownCardPanel()

    stateMachine.send(event)
    if stateMachine.state != previousState {
      onStateChange?(stateMachine.state)
    }
    if wasActive {
      onDragActiveChange?(false)
    }
  }

  private func transition(_ event: DropStateMachine.Event) {
    let previous = stateMachine.state
    stateMachine.send(event)
    if stateMachine.state != previous {
      onStateChange?(stateMachine.state)
    }
  }

  private func tearDownHighlightPanel() {
    highlightPanel?.tearDown()
    highlightPanel = nil
  }

  private func tearDownCardPanel() {
    cardPanel?.tearDown()
    cardPanel = nil
  }

  private func startWatchdog() {
    stopWatchdog()
    guard watchdogInterval > 0 else { return }
    let timer = Timer(timeInterval: watchdogInterval, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.isDragActive, !self.isIngestingDrop, !self.isTerminalState else { return }
        if !self.isMouseButtonDown() {
          self.handleDragEnded()
        }
      }
    }
    timer.tolerance = watchdogInterval * 0.2
    RunLoop.main.add(timer, forMode: .common)
    watchdogTimer = timer
  }

  private func stopWatchdog() {
    watchdogTimer?.invalidate()
    watchdogTimer = nil
  }

  private func scheduleMouseUpGrace() {
    cancelMouseUpGrace()
    let targetGeneration = generation
    let timer = Timer(timeInterval: mouseUpGraceDuration, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.generation == targetGeneration, !self.isIngestingDrop, !self.isTerminalState else {
          return
        }
        self.cancel()
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    mouseUpGraceTimer = timer
  }

  private func cancelMouseUpGrace() {
    mouseUpGraceTimer?.invalidate()
    mouseUpGraceTimer = nil
  }

  private func scheduleDismiss(after delay: TimeInterval, generation targetGeneration: UInt64) {
    dismissTimer?.invalidate()
    let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.generation == targetGeneration else { return }
        self.fadeOutAndDismiss(generation: targetGeneration)
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    dismissTimer = timer
  }

  /// The ending after the hold: the card fades out over `OrbitMotion.durationQuick`, then the
  /// session is dismissed. Reduce Motion keeps the instant dismiss. A cancel, a teardown or a new
  /// drag during the fade changes the generation or drops the panel, so the stale completion does nothing.
  private func fadeOutAndDismiss(generation targetGeneration: UInt64) {
    guard let panel = cardPanel, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
      dismiss()
      return
    }
    NSAnimationContext.runAnimationGroup { context in
      context.duration = OrbitMotion.durationQuick
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      panel.animator().alphaValue = 0
    } completionHandler: { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.generation == targetGeneration, self.cardPanel === panel else { return }
        self.dismiss()
      }
    }
  }

  private func invalidateTimers() {
    dismissTimer?.invalidate()
    dismissTimer = nil
    cancelMouseUpGrace()
    stopWatchdog()
  }
}
