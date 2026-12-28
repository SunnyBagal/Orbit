import AppKit
import Carbon.HIToolbox
import ClipCore
import Darwin
import os
import QuartzCore

/// What launch touches outside Orbit's own windows. Probes replace these to fail the store on
/// purpose, keep off the real clipboard, and count what starts.
@MainActor
struct LaunchEnvironment {
  var makeStatusItem: () -> NSStatusItem? = { OrbitStatusItem.make() }
  var makeSettings: () -> AppSettings = { AppSettings() }
  var ordinaryStore = BenchStoreLease.ordinaryStore
  var openBenchStore: () throws -> BenchStore? = { try BenchStore.configuration() }
  var openStore: (URL, Settings) throws -> ClipStore = { try ClipStore(directory: $0, settings: $1) }
  var isBenchLaunch: () -> Bool = { UserDefaults.standard.bool(forKey: "OrbitBenchHooks") }
  var makeCapture: (ClipStore, Bool) -> CaptureService = { CaptureService(store: $0, captureCurrentOnStart: $1) }
  var startCapture: (CaptureService) -> Void = { $0.start() }
  var makeDrops: (ClipStore) -> DropToNotchController = { DropToNotchController(store: $0) }
  var startDrops: (DropToNotchController) -> Void = { $0.start() }
  var registerHotkey: (@escaping () -> Void) -> Void = { Hotkey.register(action: $0) }
  var registerCollectHotkey: (@escaping () -> Void) -> Void = { Hotkey.registerCollect(action: $0) }
  var requestAccessibility: () -> Void = { AccessibilityWelcome.live.showIfNeeded() }
  var dismissAccessibilityWelcome: () -> Void = { AccessibilityWelcome.live.dismiss() }
  /// Returns true for Try Again.
  var explainUnavailable: (HistoryUnavailableAlert) -> Bool = { $0.run() }
  /// Shows a clear command's prompt or error.
  var runClearAlert: (NSAlert) -> NSApplication.ModalResponse = { NSApp.activate(); return $0.runModal() }
  /// Read once per confirmed Delete Last Hour: the end of that hour.
  var now: @Sendable () -> Date = { Date() }
  var frontmostApp: @MainActor () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication }
  var makePasteMode: (ClipStore) -> PasteQueueMode = { PasteQueueMode(hub: .shared, store: $0) }
  /// Only `main` turns this on. Probes launch Orbit too, and may not put an icon in the Dock.
  var mayStayInDock = false
  /// Returns whether AppKit accepted the policy.
  var applyPolicy: @MainActor (NSApplication.ActivationPolicy, NSMenu) -> Bool = { AppPresence.applyToApp($0, menu: $1) }
}

/// Single deletes the user asked for (panel Delete, the keyboard chord, the Library) that have
/// not yet committed or failed. Each is registered on the main thread when it is requested,
/// before it is queued, so a quit right after it still waits for it.
@MainActor
final class PendingUserDeletes {
  private var tokens = Set<Int>()
  private var nextToken = 0
  private var waiters: [CheckedContinuation<Void, Never>] = []
  /// Callbacks registered by staged undo deletes so quit, clear, or a second delete can cancel
  /// their undo window and commit immediately.
  private var flushers: [Int: () -> Void] = [:]
  /// Set by the app: during a quit, records a failed delete's category for the next launch and
  /// returns true; otherwise returns false and the caller reports the failure as usual.
  var deferFailure: (StorageFailure) -> Bool = { _ in false }
  /// The same for an Undo that failed again: the next launch deletes its clips. Without it, `deferFailure`.
  var deferUndoFailure: ((StorageFailure) -> Bool)?

  var isEmpty: Bool { tokens.isEmpty }

  /// Call when the user asks, before the delete is queued.
  func begin() -> Int {
    nextToken += 1
    tokens.insert(nextToken)
    return nextToken
  }

  func registerFlusher(_ token: Int, _ flush: @escaping () -> Void) {
    guard tokens.contains(token) else { return }
    flushers[token] = flush
  }

  func clearFlusher(_ token: Int) {
    flushers.removeValue(forKey: token)
  }

  /// Cancels any active undo windows so their deletes commit immediately.
  func flushStaged() {
    guard !flushers.isEmpty else { return }
    let pending = Array(flushers.values)
    flushers.removeAll()
    pending.forEach { $0() }
  }

  /// Call once, on the main thread, after the delete committed (`failure` nil) or failed.
  /// Returns true when the quit took over reporting the failure, so no error UI is shown now.
  func end(_ token: Int, failure: StorageFailure?) -> Bool {
    flushers.removeValue(forKey: token)
    let deferred = failure.map(deferFailure) ?? false
    guard tokens.remove(token) != nil, tokens.isEmpty else { return deferred }
    let resumed = waiters
    waiters = []
    resumed.forEach { $0.resume() }
    return deferred
  }

  /// Returns once every delete requested so far, and any requested meanwhile, has ended.
  func drain() async {
    while !tokens.isEmpty {
      await withCheckedContinuation { waiters.append($0) }
    }
  }
}

/// The normal quit boundary for opted-in clearing or an already confirmed deletion.
@MainActor
final class NormalQuitCoordinator {
  /// How long a quit or a log-out waits for copies and drops that are being saved.
  static let saveLimit: TimeInterval = 2.0
  private var requested = false
  private var completed = false
  private(set) var didAttemptClear = false
  /// What this quit decided about clearing; nil if it was never asked. Later setting changes wait for the next quit.
  private var clearsHistory: Bool?

  /// Returns true when AppKit must await the single eventual reply.
  func request(
    isBench: Bool, clearOnQuit: @autoclosure () -> Bool,
    confirmedDeletion: ClearHistoryDispatcher? = nil,
    searchRebuild: SearchIndexRebuilder? = nil,
    userDeletes: PendingUserDeletes? = nil,
    isSaving: @escaping @MainActor () -> Bool = { false },
    stop: () -> Void,
    drain: @escaping @MainActor () async -> Void,
    clear: @escaping @Sendable () throws -> Void,
    onClearFailure: @escaping @MainActor (any Error) -> Void,
    reply: @escaping @MainActor () -> Void
  ) -> Bool {
    if requested { return !completed }
    guard !isBench else { return false }
    let shouldClear = clearOnQuit()
    clearsHistory = shouldClear
    // A batched index rewrite still pending from single deletes runs in the drain too, and so
    // does one that a single delete requested but not yet committed will leave pending.
    let hasDeletes = userDeletes?.isEmpty == false
    guard shouldClear || confirmedDeletion?.isClearing == true || searchRebuild?.isPending == true || hasDeletes
      || isSaving() else { return false }
    requested = true
    if shouldClear { stop() }
    userDeletes?.flushStaged()
    Task {
      // Clearing drains them anyway. A copy that isn't saved in time is left to the next launch.
      let end = ContinuousClock.now + .seconds(Self.saveLimit)
      while !shouldClear, isSaving(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(4)) }
      // Await the queue and its delivery callbacks without occupying either queue. Only for a clear:
      // behind a copy that is stuck, the queue may never get there.
      if confirmedDeletion?.isClearing == true { await confirmedDeletion?.drain() }
      await userDeletes?.drain()
      if shouldClear {
        await drain()
        do {
          try await Task.detached(priority: .userInitiated, operation: clear).value
        } catch {
          onClearFailure(error)
        }
        didAttemptClear = true
      }
      // Admission stays open while quit waits. A delete accepted during any await must
      // finish, including its failure notice and rewrite, before the single reply.
      repeat {
        userDeletes?.flushStaged()
        await userDeletes?.drain()
        await searchRebuild?.drainForQuit()
      } while userDeletes?.isEmpty == false || searchRebuild?.isPending == true
      completed = true
      reply()
    }
    return true
  }

  /// Whether `applicationWillTerminate` still has to clear. Never after an attempt, even a failed one.
  func needsFallbackClear(isBench: Bool, clearOnQuit: @autoclosure () -> Bool) -> Bool {
    !didAttemptClear && !isBench && (clearsHistory ?? clearOnQuit())
  }
}

/// The background work that adds to or clears one app instance's history, all on one serial queue.
///
/// Captures, drops and confirmed clears are all submitted from the main thread, so they run in
/// the order the main thread saw them: whatever was submitted before the user's yes is stored
/// before the clear starts, and whatever comes after it is stored after. A copy that hasn't been
/// polled yet counts as after. Nothing waits on the main thread.
@MainActor
struct HistoryWriters {
  let capture: CaptureService
  /// Nil in a bench launch.
  let drops: DropToNotchController?
  let clears: ClearHistoryDispatcher

  init(environment: LaunchEnvironment, store: ClipStore, isBench: Bool,
       confirm: @escaping (ClearCommand.Confirmation) -> Bool,
       onRefresh: @escaping @Sendable (ClearCommand) -> Void,
       onError: @escaping @Sendable (ClearCommand, String) -> Void,
       onFailureCategory: @escaping @Sendable (StorageFailure) -> Void = { _ in }) {
    let capture = environment.makeCapture(store, !isBench)
    self.capture = capture
    drops = isBench ? nil : environment.makeDrops(store)
    drops?.workQueue = capture.workQueue
    clears = ClearHistoryDispatcher(
      store: store, workQueue: capture.workQueue,
      confirm: { confirmation in
        guard confirm(confirmation) else { return false }
        capture.giveUp()
        return true
      },
      onRefresh: { command in
        MainActor.assumeIsolated { capture.passOver() }
        onRefresh(command)
      },
      onError: onError,
      onFailureCategory: onFailureCategory,
      now: environment.now)
  }
}

@main
@MainActor
final class OrbitApp: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
  static func main() {
    let app = NSApplication.shared
    let delegate = OrbitApp(environment: LaunchEnvironment(mayStayInDock: true))
    app.delegate = delegate
    // Keep in Dock raises it once the settings are read (`updateDockPresence`).
    app.setActivationPolicy(.accessory)
    app.run()
  }

  typealias PerformPaste = (ItemID, WriteMode, ClipStore, @escaping @MainActor (Paster.Outcome) -> Void) -> Void
  private let performPaste: PerformPaste?

  private let environment: LaunchEnvironment

  init(environment: LaunchEnvironment = LaunchEnvironment(),
       performPaste: PerformPaste? = nil) {
    self.environment = environment
    self.performPaste = performPaste
  }

  private let log = Logger(subsystem: "com.sunnybagal.orbit", category: "app")
  private let signposter = OSSignposter(
    subsystem: PerformanceSignposts.subsystem,
    category: PerformanceSignposts.category
  )
  private typealias SignpostCoordinator = PerformanceSignpostCoordinator<OSSignpostPerformanceSink>
  private typealias PasteActivation = SignpostCoordinator.PasteActivation
  private lazy var perfSignposts = SignpostCoordinator(
    sink: OSSignpostPerformanceSink(signposter: signposter)
  )
  enum PanelMode { case hover, keyboard }
  private var panelMode: PanelMode?
  private var statusItem: NSStatusItem?
  private let panelBackgrounds = PanelBackgroundController()
  private(set) lazy var indicator = StatusIndicator(statusItem: statusItem) { [weak self] in
    self?.retryFromMenu()
  }
  private(set) var statusMenu = NSMenu()
  private var isExplainingUnavailable = false
  private var hoverMenuItem: NSMenuItem?
  private var clearMenuItems: [NSMenuItem] = []
  private var isConfirmingClear = false
  private var isTerminating = false
  /// Provisional until the existing quit drain finishes; no underlying error or item details.
  private var quitClearRewriteFailure: StorageFailure?
  private let clearSeparator = NSMenuItem.separator()
  private var historyMenuItems: [NSMenuItem] = []
  private weak var collectMenuItem: NSMenuItem?
  private var clearDispatcher: ClearHistoryDispatcher?
  private var searchRebuild: SearchIndexRebuilder?
  private var captureControls: CaptureControls?
  private lazy var settings = environment.makeSettings()
  private lazy var settingsWindow = SettingsWindow()
  private lazy var libraryWindow = LibraryWindow()
  private lazy var mainMenu = OrbitMainMenu(openSettings: { [weak self] in self?.showSettings() },
                                            openLibrary: { [weak self] in self?.bringLibraryForward() })
  /// Regular app (Dock icon, menu bar) with Keep in Dock on. With it off: while the Library is open,
  /// and after it closes until the user is in another app; menu-bar only otherwise.
  /// A bench off-screen run never changes the policy: a Dock icon would be on the owner's screen.
  private lazy var presence = AppPresence(
    apply: { [weak self] policy in
      guard let self, !LibraryWindow.benchOffscreen else { return }
      let accepted = environment.applyPolicy(policy, mainMenu.menu)
      // The Dock makes its icon when Orbit becomes a regular app.
      if policy == .regular, LogoColour.current != .dusk { LogoColour.applyToApp() }
      log.notice("""
        activation policy \(policy.rawValue, privacy: .public): accepted \(accepted, privacy: .public), \
        now \(NSRunningApplication.current.activationPolicy.rawValue, privacy: .public)
        """)
    },
    returnFocus: { previous in
      guard !LibraryWindow.benchOffscreen else { return }
      AppPresence.returnFocusToApp(previous)
    },
    isActive: { NSApp.isActive },
    activations: NSWorkspace.shared.notificationCenter
  )
  /// Fronts the Library and checks Orbit really became active (one forced retry if not).
  private lazy var activation = AppActivation.live { [log] message in
    log.notice("\(message, privacy: .public)")
  }
  let workspaceNotch = WorkspaceNotch()
  private var delivering = false {
    didSet { if oldValue, !delivering { recheckBadges() } }
  }
  private var isRecheckingBadges = false
  /// The app the person came from, while Open in notch hands focus back to it.
  private var handoff: NSRunningApplication?
  /// A Return waiting for that app. Any later paste replaces it.
  private var earlyReturn: Task<Void, Never>?
  var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }
  private lazy var hover = HoverInteraction(pointerLocation: pointerLocation) { [weak self] in self?.dismissWorkspace() }
  private var hoverWindows: [OrbitPanel] = []
  private var leftPanel: OrbitPanel?
  private var rightPanel: OrbitPanel?
  private var panelGeometry: NotchGeometry?
  private var searchBar: SearchBar?
  private let accessibilityHint = AccessibilityHintController()
  private let floatingShelf = FloatingShelf()
  /// The shelf a shake would start, until its first item is saved.
  private var draftShelf: Shelf?
  private var dropToNotch: DropToNotchController?
  private let normalQuit = NormalQuitCoordinator()
  private let userDeletes = PendingUserDeletes()
  private var search: SearchInteraction?
  private var searchSelectionAfterPinAction: ItemID?
  private var preview: PreviewPopover?
  private var previewDwell: PreviewHoverDwell?
  private var hoveredPanel: Panel?
  private var pointerTravel = PreviewPointerTravel()
  private var previewOrigin: PreviewOrigin = .selection
  private var store: ClipStore?
  private var benchStore: BenchStore?
  private var retentionCheck: CaptureRetentionCoordinator?
  private var capture: CaptureService?
  private var textList: TextListController?
  private var imageGrid: ImageGridController?
  private var pinsSnapshot: PinsPanelSnapshot?
  private var pinsTask: Task<Void, Never>?
  private var pinsCacheValid = false
  private var historyApplied = false
  private let historyMenu = HistoryContextMenu()
  private var activePanel: Panel = .text
  private var chosePanel = false
  /// Limit for a Return that waits on a capture (user story 28).
  private var returnWaitTimer: Timer?
  /// ⌘1–9 pressed before the row of the last copy was there.
  private var waitingSlot: (activation: PasteActivation, number: Int, mode: WriteMode,
                            destination: Paster.Destination?)?
  private static let returnWaitLimit: TimeInterval = 2.0

  private var isOpen: Bool { !isClosing && rightPanel?.isVisible ?? false }
  /// The black shape behind the panels.
  /// Shared with the other destinations, so Clipboard grows out of whichever one was open.
  private var shell: NotchShell { workspaceNotch.shell }
  /// Hover panels fade for a moment after closing; everything else already counts as closed.
  private var isClosing = false
  private var closingTimer: Timer?

  func applicationDidFinishLaunching(_ notification: Notification) {
    if PanelBackgroundPreview.requested {
      Task {
        do {
          let fixture = try PanelBackgroundPreview.makeStore()
          let store = try ClipStore(directory: fixture.directory, settings: fixture.settings)
          try await Task.detached { try PanelBackgroundPreview.seed(store) }.value
          try await store.drainBackgroundWork()
          guard let path = UserDefaults.standard.string(forKey: "OrbitPanelBackgroundSnapshot") else {
            NSApp.terminate(nil); return
          }
          try await PanelBackgroundPreview.render(store: store, style: panelBackgrounds.style,
                                                   to: URL(fileURLWithPath: path))
        } catch { log.error("synthetic off-screen panel render failed") }
        NSApp.terminate(nil)
      }
      return
    }

    let arguments = Array(CommandLine.arguments.dropFirst())
    if arguments.first == "--retention-check" {
      startRetentionCheck(arguments)
      return
    }
    // Bench-only (`-OrbitBenchHooks YES -OrbitBenchOffscreen YES`): measurement runs must not put
    // anything on the owner's screen. They create no status item at all: hiding one persisted the
    // hidden state into the defaults the owner's Orbit shares.
    if OrbitStatusItem.isBenchOffscreen(.standard) { LibraryWindow.benchOffscreen = true }
    if !LibraryWindow.benchOffscreen, LogoColour.current != .dusk { LogoColour.applyToApp() }
    let item = environment.makeStatusItem()
    statusItem = item
    if let item {
      let image = BrandIcons.menuBar(accessibilityDescription: "Soltro")
      if image == nil { log.error("status item: brand glyph missing, using the fallback symbol") }
      item.button?.image = image ?? NSImage(systemSymbolName: "circle.dotted", accessibilityDescription: "Soltro")
      let size = item.button?.image?.size ?? .zero
      log.notice("""
        status item: created, autosave \(item.autosaveName ?? "", privacy: .public), \
        visible \(item.isVisible, privacy: .public), button \(item.button != nil, privacy: .public), \
        image \(Int(size.width), privacy: .public)x\(Int(size.height), privacy: .public)
        """)
    } else {
      log.notice("status item: not created (bench off-screen run)")
    }
    let menu = statusMenu
    indicator.insertMenuItems(into: menu)
    indicator.showLimits = { [weak self] in
      OrbitSettingsViewController.lastSelectedTab = .history // where a page made now starts
      self?.showSettings()
    }
    indicator.showAllowedApps = { [weak self] in self?.openSettings(at: .filters) }
    let libraryItem = menu.addItem(withTitle: "Open Soltro Library…", action: #selector(showLibrary), keyEquivalent: "o")
    libraryItem.target = self
    var workspaceItems = WorkspaceTool.allCases.map { menu.addItem(withTitle: $0.rawValue, action: #selector(openTool(_:)), keyEquivalent: "") }
    workspaceItems.append(menu.addItem(withTitle: "Paste Next in Queue", action: #selector(pasteQueuedItem), keyEquivalent: ""))
    let collectItem = menu.addItem(withTitle: "Collect Copies into Queue", action: #selector(toggleCollect), keyEquivalent: "")
    workspaceItems.append(collectItem)
    collectMenuItem = collectItem
    for item in workspaceItems { item.target = self }
    let settingsItem = menu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
    settingsItem.target = self
    let hoverItem = menu.addItem(withTitle: "Open on Hover", action: #selector(toggleHover), keyEquivalent: "")
    hoverItem.target = self
    hoverMenuItem = hoverItem
    let backgroundItem = menu.addItem(withTitle: "Panel Background", action: nil, keyEquivalent: "")
    backgroundItem.submenu = panelBackgrounds.menu
    panelBackgrounds.onChange = { [weak self] style in
      self?.applyPanelBackground(style)
    }
    menu.addItem(clearSeparator)
    let deleteLastHourItem = menu.addItem(
      withTitle: ClearCommand.deleteLastHour.menuTitle,
      action: #selector(deleteLastHourMenuAction),
      keyEquivalent: ""
    )
    deleteLastHourItem.target = self
    let clearHistoryItem = menu.addItem(
      withTitle: ClearCommand.clearHistory.menuTitle,
      action: #selector(clearHistoryMenuAction),
      keyEquivalent: ""
    )
    clearHistoryItem.target = self
    let clearAllItem = menu.addItem(
      withTitle: ClearCommand.clearAll.menuTitle,
      action: #selector(clearAllMenuAction),
      keyEquivalent: ""
    )
    clearAllItem.target = self
    clearMenuItems = [deleteLastHourItem, clearHistoryItem, clearAllItem]
    historyMenuItems = workspaceItems + [hoverItem, backgroundItem, clearSeparator] + clearMenuItems
    menu.addItem(.separator())
    menu.delegate = self
    let aboutItem = menu.addItem(withTitle: "About Soltro", action: #selector(showAbout), keyEquivalent: "")
    aboutItem.target = self
    menu.addItem(withTitle: "Quit Soltro", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    item?.menu = menu

    settings.onKeepInDockChange = { [weak self] in self?.updateDockPresence() }
    updateDockPresence()
    openHistory()
    if benchStore == nil, !environment.isBenchLaunch() { showQuitDeletionFailureIfNeeded() }
  }

  private func updateDockPresence() {
    guard environment.mayStayInDock else { return }
    presence.setKeepsInDock(settings.values.keepInDock, frontmost: environment.frontmostApp())
  }

  /// History is closed only because there was no screen, not because of the store.
  private var waitsForScreen = false

  /// Opens history and starts everything that needs it, at launch, from Try Again and when the first screen comes. Nothing
  /// starts before the store is open, and an open store ends the retries, so nothing starts twice.
  /// A failure never deletes, moves or replaces the store, and never opens another one.
  @discardableResult
  private func openHistory() -> Bool {
    guard store == nil else { return true }
    do {
      // Without a display there is nowhere to put the panels. History opens when one comes.
      waitsForScreen = screenUnderPointer == nil
      guard let screen = screenUnderPointer else { throw StorageFailure.other }
      // A bad benchmark destination must never fall back to the ordinary store. A lease that
      // opened is kept: taking it again would find it in use.
      if benchStore == nil { benchStore = try environment.openBenchStore() }
      if benchStore == nil, !environment.isBenchLaunch() {
        settings.noteIfNew(hasHistory: ClipStore.exists(in: environment.ordinaryStore))
      }
      let opened = try environment.openStore(benchStore?.directory ?? environment.ordinaryStore,
                                             benchStore?.settings ?? settings.initialStoreSettings)
      if benchStore == nil, !environment.isBenchLaunch() { settings.holdUnchosenLimits(for: opened) }
      if let pause = try CapturePauseController.forLaunch(store: opened, benchmark: benchStore != nil) {
        let controls = CaptureControls(controller: pause, indicator: indicator)
        controls.insertMenuItems(into: statusMenu, before: clearSeparator)
        captureControls = controls
        controls.onCaptureStatusChange = { [weak settings] in settings?.notifyCaptureStatus() }
        settings.capturePause = pause
      }
      store = opened
      if benchStore == nil {
        UnfinishedExport.keepNotes(in: environment.ordinaryStore)
        Task.detached(priority: .utility) { UnfinishedExport.removeLeftovers() }
      }
      indicator.problem = nil
      startServices(store: opened, geometry: NotchGeometry(screen: screen))
    } catch {
      let failure = StorageFailure(error)
      log.fault("cannot open store: \(failure.rawValue, privacy: .public)")
      indicator.problem = .historyUnavailable(failure)
    }
    updateMenuAvailability()
    if benchStore == nil, !environment.isBenchLaunch() {
      showQuitUndoFailureIfNeeded()
      offerToFinishClear()
    }
    return store != nil
  }

  private func saveSucceeded() {
    if case .notSaved? = indicator.problem { indicator.problem = nil }
  }

  /// Items that act on history or the panels are hidden while there is no history.
  private func updateMenuAvailability() {
    for item in historyMenuItems { item.isHidden = store == nil }
  }

  private func retryFromMenu() {
    if !openHistory() { explainUnavailableHistory() }
  }

  /// Says why history isn't open and offers Try Again until it opens or the user closes it.
  /// Returns true once history is open.
  @discardableResult
  private func explainUnavailableHistory() -> Bool {
    guard !isExplainingUnavailable, !environment.isBenchLaunch() else { return false }
    isExplainingUnavailable = true
    defer { isExplainingUnavailable = false }
    while case .historyUnavailable(let failure)? = indicator.problem {
      guard environment.explainUnavailable(HistoryUnavailableAlert(failure)) else { return false }
      openHistory()
    }
    return store != nil
  }

  private func startServices(store: ClipStore, geometry: NotchGeometry) {
    if benchStore == nil { settings.connect(store: store, hover: hover) }
    settings.onHoverPreferenceChange = { [weak self] in self?.updateHoverPreference() }
    settings.refreshLoginPreference()
    let writers = HistoryWriters(
      environment: environment, store: store, isBench: benchStore != nil,
      confirm: { [weak self] confirmation in
        self?.confirmClear(confirmation) ?? false
      },
      onRefresh: { [weak self] command in
        MainActor.assumeIsolated { self?.didFinishClearAttempt(command) }
      },
      onError: { [weak self] command, errorType in
        MainActor.assumeIsolated { self?.reportClearError(command, errorType: errorType) }
      },
      onFailureCategory: { [weak self] failure in
        MainActor.assumeIsolated {
          guard let self, self.isTerminating else { return }
          self.rememberQuitDeletionFailure(failure)
        }
      }
    )
    clearDispatcher = writers.clears
    userDeletes.deferFailure = { [weak self] failure in
      guard let self, self.isTerminating else { return false }
      self.rememberQuitDeletionFailure(failure)
      return true
    }
    userDeletes.deferUndoFailure = { [weak self] failure in
      guard let self, self.isTerminating else { return false }
      self.log.error("undo failed at quit: \(failure.rawValue, privacy: .public)")
      self.settings.quitUndoFailure = failure
      return true
    }
    // Single deletes (panel and Library) batch their index rewrite on the writers' queue.
    let rebuild = SearchIndexRebuilder(
      store: store, queue: writers.capture.workQueue,
      onError: { [log] errorType in log.error("search index rebuild failed: \(errorType, privacy: .public)") })
    store.setSingleDeleteHandler { [rebuild] in rebuild.singleDeleteCommitted() }
    rebuild.launch()
    searchRebuild = rebuild

    if benchStore == nil && !environment.isBenchLaunch() { OrbitWorkspace.shared.connect(defaults: .standard) }
    OrbitWorkspace.shared.reconcile(store)
    configureHistoryPanels(store: store, geometry: geometry)
    if benchStore == nil && !environment.isBenchLaunch() {
      T3CodeSetup.shared.onChange = { OrbitWorkspace.shared.sourcesChanged() }
      T3CodeSetup.shared.isSwept = { OrbitWorkspace.shared.sweepsAgents }
      T3CodeSetup.shared.onWake = { OrbitWorkspace.shared.ask(only: .t3code) }
      AgentConnect.connection = ClaudeConnect.shared
      AgentConnectSheet.home = .init(claude: ClaudeConnect.shared, codex: CodexConnect.shared)
      ClaudeConnect.shared.onChange = { OrbitWorkspace.shared.sourcesChanged() }
      ClaudeConnect.shared.onWake = { OrbitWorkspace.shared.ask(only: .claude) }
      CodexConnect.shared.onChange = { OrbitWorkspace.shared.sourcesChanged() }
      CodexConnect.shared.onWake = { OrbitWorkspace.shared.ask(only: .codex) }
      OrbitWorkspace.shared.startDiscovery(pageOpen: { [weak self] in
        guard let self else { return false }
        return workspaceNotch.isShowingTool || libraryWindow.isOpen
      }, paused: { [weak self] in self?.capture?.isPaused == true })
    }
    rebuildHoverWindows()

    let capture = writers.capture
    capture.onChange = { [weak self] in
      guard let self else { return }
      libraryWindow.refreshIfOpen()
      if workspaceNotch.destination == .home { workspaceNotch.refresh() }
      if isOpen { refreshPins() }
      else {
        pinsCacheValid = false
        pinsTask?.cancel()
      }
    }
    capture.onEviction = { [weak self] in
      guard let self else { return }
      if let store = self.store { OrbitWorkspace.shared.reconcile(store) }
      libraryWindow.refreshIfOpen()
      if isOpen {
        refreshPins()
        if self.search?.query.isEmpty == false { self.search?.refresh() }
      } else {
        pinsCacheValid = false
        pinsTask?.cancel()
      }
    }
    // The capture a Return was waiting for failed: paste nothing, beep, keep the panel open.
    capture.onWaitingReturnDropped = { [weak self] in
      self?.returnWaitTimer?.invalidate()
      self?.perfSignposts.failWaitingReturn()
      self?.endWaitingSlot(.captureWaitFailed)
      NSSound.beep()
    }
    capture.onSaved = { [weak self] in self?.saveSucceeded() }
    capture.onCopy = { OrbitWorkspace.shared.collector.copied($0, $1) }
    capture.onSaveFailed = { [weak self] failure in self?.indicator.problem = .notSaved(.copy, failure) }
    capture.onTick = { [weak self] in
      OrbitWorkspace.shared.pollDiscovery(idle: $0)
      self?.workspaceNotch.rest.poll()
    }
    capture.onResume = { [weak self] in
      OrbitWorkspace.shared.resumeDiscovery()
      self?.recheckBadges() // A timer's clock stopped with the screen.
    }
    capture.onRegexTimeout = { [weak settings] in settings?.refreshRuleStatuses() }
    capture.onIgnoreNextSkipped = { [weak settings] in
      settings?.capturePause?.ignoreNextMayBeUsed()
      settings?.notifyCaptureStatus()
    }
    capture.skipsUnseenAtStart = settings.capturePause?.wasHoldingBack == true
    capture.onLateChange = { [weak settings] in settings?.notifyCaptureStatus() }
    // A bench screenshot run (`-OrbitBenchNoCapture YES`) must never pick up a live copy.
    if !(benchStore != nil && UserDefaults.standard.bool(forKey: "OrbitBenchNoCapture")) {
      environment.startCapture(capture)
    }
    self.capture = capture
    if let drop = writers.drops {
      configureShelfDrops(drop)
      drop.onSaveFailed = { [weak self] failure in self?.indicator.problem = .notSaved(.drop, failure) }
      drop.onPrivacyFiltered = { [weak settings] in
        settings?.capturePause?.ignoreNextMayBeUsed()
        settings?.notifyCaptureStatus()
      }
      drop.onSaved = { [weak self] _, _ in
        guard let self else { return }
        saveSucceeded()
        self.capture?.scheduleRetention()
        self.libraryWindow.refreshIfOpen()
        if self.isOpen { self.refreshPins() }
        else {
          self.pinsCacheValid = false
          self.pinsTask?.cancel()
        }
      }
      environment.startDrops(drop)
      dropToNotch = drop
    }
    refreshPins()

    environment.registerHotkey { [weak self] in self?.hotkeyPressed() }
    environment.registerCollectHotkey { OrbitWorkspace.shared.collector.toggle() }
    if benchStore == nil, !environment.isBenchLaunch() { environment.requestAccessibility() }

    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(activeSpaceDidChange), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)

    // Bench hook for scripts/mem-gate.sh, only with `-OrbitBenchHooks YES`.
    if UserDefaults.standard.bool(forKey: "OrbitBenchHooks") {
      DistributedNotificationCenter.default().addObserver(
        self, selector: #selector(benchToggle), name: Notification.Name("com.sunnybagal.orbit.bench.toggle"), object: nil)
      // Library screenshots of the synthetic store: `object` is a `LibraryWindow.benchDrive` command.
      DistributedNotificationCenter.default().addObserver(
        self, selector: #selector(benchLibrary(_:)), name: Notification.Name("com.sunnybagal.orbit.bench.library"), object: nil)
    }
  }

  func configureHistoryPanels(store: ClipStore, geometry: NotchGeometry) {
    self.store = store
    configureWorkspace()
    let left = OrbitPanel.make(
      frame: geometry.leftPanelRect,
      background: panelBackgrounds.style,
      edge: .left
    )
    left.setAccessibilityLabel("Soltro Image History")
    let right = OrbitPanel.make(
      frame: geometry.rightPanelRect,
      background: panelBackgrounds.style,
      edge: .right
    )
    right.setAccessibilityLabel("Soltro Text History")
    left.acceptsMouseMovedEvents = true
    right.acceptsMouseMovedEvents = true
    leftPanel = left
    rightPanel = right

    let grid = ImageGridController(store: store)
    let gridBounds = left.contentView!.bounds
    let top = TextPanelLayout.contentTop
    grid.scrollView.frame = NSRect(x: 0, y: TextPanelLayout.bottomInset, width: gridBounds.width, height: max(0, gridBounds.height - top - TextPanelLayout.bottomInset))
    grid.scrollView.autoresizingMask = [.width, .height]
    left.contentView?.addSubview(grid.scrollView)
    let images = Study.label("Images", 14, 600, NSColor(PanelBackgroundPalette.primary))
    images.frame = NSRect(x: TextPanelLayout.outerInset - 2, y: gridBounds.height - 32, width: 120, height: 18)
    images.autoresizingMask = [.minYMargin]
    left.contentView?.addSubview(images)
    grid.collectionView.onActivate = { [weak self] id, flags in
      guard let self, !isClosing else { return }
      let activation = perfSignposts.beginPaste()
      activate(id, flags: flags, activation: activation)
    }
    grid.collectionView.onContextMenu = { [weak self] id in self?.menu(for: id) }
    grid.onIdleEviction = { [weak self] in self?.releaseIdleMemory() }
    imageGrid = grid

    let layout = TextPanelLayout(bounds: right.contentView!.bounds)
    let bar = SearchBar(frame: layout.searchBar)
    bar.autoresizingMask = [.width, .minYMargin]
    right.contentView?.addSubview(bar)
    let list = TextListController(store: store)
    list.scrollView.frame = layout.list
    list.scrollView.autoresizingMask = [.width, .height]
    right.contentView?.addSubview(list.scrollView)
    // `reveal` animates these layers, the first time before AppKit would have made them.
    for view in [grid.scrollView, images, bar, list.scrollView] as [NSView] { view.wantsLayer = true }
    list.onActivate = { [weak self] id, flags in
      guard let self, !isClosing else { return }
      let activation = perfSignposts.beginPaste()
      activate(id, flags: flags, activation: activation)
    }
    list.table.onContextMenu = { [weak self] id in self?.menu(for: id) }
    textList = list

    bar.onAction = { [weak self] action in self?.handleSearchAction(action) }
    bar.onQuery = { [weak self] query in self?.editSearch(query) }
    bar.onPreviewKey = { [weak self] event in self?.movePreview(event) ?? false }
    bar.onPromote = { [weak self] in
      if self?.panelMode == .hover { self?.enterKeyboardMode() }
    }
    right.keyInterceptor = { [weak bar] event in bar?.handleKeyDown(event) ?? false }
    right.onResignKey = { [weak self] in
      if self?.panelMode == .keyboard, self?.historyMenu.isTracking != true { self?.close() }
    }
    searchBar = bar
    bar.setPaused(captureControls?.controller.isPaused == true)
    captureControls?.onPausedChange = { [weak bar] paused in bar?.setPaused(paused) }

    let search = SearchInteraction(store: store)
    search.onUpdate = { [weak self] update in self?.showSearch(update) }
    self.search = search
    let preview = PreviewPopover(store: store)
    preview.onRegionChange = { [weak self] region in self?.previewRegionChanged(region) }
    preview.onHoverBoundary = { [weak self] point in
      if self?.panelMode == .hover { self?.hover.pointerCrossedBoundary(at: point) }
    }
    self.preview = preview
    previewDwell = PreviewHoverDwell(
      isOpen: { [weak preview] in preview?.isOpen == true },
      show: { [weak self] id in
        guard let self, let hoveredPanel else { return }
        showPreview(id, in: hoveredPanel, origin: .hover(hoveredPanel))
      }
    )
    list.onHoverItem = { [weak self] id, selects in self?.hoverHistoryItem(id, in: .text, selects: selects) }
    grid.onHoverItem = { [weak self] id, selects in self?.hoverHistoryItem(id, in: .images, selects: selects) }
    for panel in [left, right] {
      guard let content = panel.contentView else { continue }
      let tracker = HoverTrackingView(frame: content.bounds)
      tracker.autoresizingMask = [.width, .height]
      tracker.onBoundary = { [weak self] point, _ in
        if self?.panelMode == .hover { self?.hover.pointerCrossedBoundary(at: point) }
      }
      content.addSubview(tracker)
    }
    shell.onBoundary = { [weak self] point in
      if self?.panelMode == .hover { self?.hover.pointerCrossedBoundary(at: point) }
    }
    historyMenu.onAction = { [weak self] id, action in self?.handleMenuAction(action, id: id) }
    historyMenu.onTracking = { [weak self] tracking in
      self?.trackHistoryMenu(tracking)
      if !tracking { self?.recheckBadges() }
    }
  }

  private func startRetentionCheck(_ arguments: [String]) {
    // This mode never enters normal startup. It opens only a sealed scratch store and
    // schedules the same startup retention pass without starting live clipboard capture.
    guard arguments.count == 3, arguments[1] == "-OrbitStoreDirectory", !arguments[2].isEmpty else {
      exit(EXIT_FAILURE)
    }
    do {
      let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
      let bench = BenchStore(lease: try BenchStoreLease.open(at: directory))
      let scratch = try ClipStore(directory: bench.directory, settings: bench.settings)
      benchStore = bench
      let coordinator = CaptureRetentionCoordinator(store: scratch)
      coordinator.onRetentionCompleted = { outcome in
        guard !outcome.failed else { exit(EXIT_FAILURE) }
        MainActor.assumeIsolated { NSApplication.shared.terminate(nil) }
      }
      retentionCheck = coordinator
      coordinator.scheduleLaunchRetention()
    } catch {
      exit(EXIT_FAILURE)
    }
  }

  @objc private func showLibrary() {
    openLibrary(section: .library)
  }

  /// The Dock icon and File, Open Library: a Library that is open keeps the page it is on.
  private func bringLibraryForward() {
    openLibrary(section: libraryWindow.activeModel?.activeSection ?? .library)
  }

  @objc private func showSettings() { openSettings(at: nil) }

  /// A page made now starts at the last tab; one that is already there is moved.
  private func openSettings(at tab: OrbitSettingsViewController.Tab?) {
    if let tab { OrbitSettingsViewController.lastSelectedTab = tab }
    if store != nil {
      openLibrary(section: .settings)
      if let tab { libraryWindow.selectSettings(tab) }
    } else {
      if isOpen { close() }
      // No store: Settings is the only app window. It gets the same Dock icon, menu bar and ⌘W.
      presence.openWindow(frontmost: environment.frontmostApp(), activation: windowActivation) {
        settingsWindow.show(settings: settings, tab: tab)
      }
    }
  }

  /// Nil in a bench off-screen run, which never activates or fronts anything.
  private var windowActivation: AppActivation? { LibraryWindow.benchOffscreen ? nil : activation }

  private func openLibrary(section: LibrarySection) {
    guard store != nil || explainUnavailableHistory(), let store else { return }
    dismissWorkspace()
    presence.openWindow(frontmost: environment.frontmostApp(), activation: windowActivation) {
      showLibraryWindow(store: store, section: section)
      return libraryWindow.activeWindow
    }
  }

  private func showLibraryWindow(store: ClipStore, section: LibrarySection) {
    libraryWindow.show(
      store: store,
      settings: settings,
      section: section,
      onCopy: { [weak self] id, plainText, completion in
        guard let store = self?.store else { return }
        Paster.copy(id, plainText: plainText, store: store, completion: completion)
      },
      onStoreMutated: { [weak self] in
        guard let self else { return }
        self.historyApplied = false
        self.pinsCacheValid = false
        self.refreshPins()
        if self.search?.query.isEmpty == false { self.search?.refresh() }
        // A delete can take an equal clip along whose Undo had failed.
        if let store = self.store { OrbitWorkspace.shared.reconcile(store) }
      },
      onOpenSettings: { [weak self] in self?.showSettings() },
      onOpenSettingsWindow: { [weak self] tab in
        guard let self else { return }
        // An app window like the Library: closing either one leaves the other its icon and the focus.
        self.presence.openWindow(frontmost: self.environment.frontmostApp(), activation: self.windowActivation) {
          self.settingsWindow.show(settings: self.settings, tab: tab)
        }
      },
      userDeletes: userDeletes,
      onDeleted: { [weak self] id in self?.didDeleteItem(id) },
      onCopyText: { Paster.textCopy() }
    )
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    guard !environment.isBenchLaunch(), benchStore == nil else { return false }
    bringLibraryForward()
    return true
  }

  /// After the Library's last window has closed, and with Keep in Dock off, this is when Orbit goes
  /// back to menu-bar only: the user is in another app, so leaving ⌘-Tab and the Dock takes nothing from them.
  func applicationDidResignActive(_ notification: Notification) {
    presence.appDidResignActive()
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    OrbitSettingsViewController.takeTypedNumber()
    isTerminating = true
    let capture = self.capture
    let drops = dropToNotch
    let store = self.store
    if benchStore == nil { _ = capture?.look() }
    let pending = normalQuit.request(
      isBench: benchStore != nil, clearOnQuit: settings.values.clearOnQuit,
      confirmedDeletion: clearDispatcher,
      searchRebuild: searchRebuild,
      userDeletes: userDeletes,
      isSaving: { capture?.isSaving == true || drops?.isSaving == true },
      stop: { [self] in
        close()
        capture?.stop()
        drops?.stopForQuit()
      },
      drain: {
        await drops?.drainForQuit()
        await capture?.drain()
        capture?.passOver()
      },
      clear: { [shut = shutHistoryFailure] in
        if let shut { throw shut }
        try store?.clearAllForQuit()
      },
      onClearFailure: { [weak self] error in
        if let rewrite = error as? ClearSearchRewriteFailure {
          self?.quitClearRewriteFailure = rewrite.failure
        } else {
          self?.rememberQuitDeletionFailure(StorageFailure(error))
        }
      },
      reply: { [weak self] in
        if let failure = self?.quitClearRewriteFailure,
           (try? store?.isSearchRebuildPending()) != false {
          self?.rememberQuitDeletionFailure(failure)
        }
        self?.quitClearRewriteFailure = nil
        sender.reply(toApplicationShouldTerminate: true)
      }
    )
    return pending ? .terminateLater : .terminateNow
  }

  func applicationWillTerminate(_ notification: Notification) {
    isTerminating = true
    OrbitWorkspace.shared.stopDiscovery()
    OrbitWorkspace.shared.stopAll()
    dropToNotch?.stop()
    accessibilityHint.dismiss()
    perfSignposts.endSearch(.cancelled)
    store?.noteTime()
    guard normalQuit.needsFallbackClear(
      isBench: benchStore != nil, clearOnQuit: settings.values.clearOnQuit) else { return }
    capture?.passOver()
    do {
      if let shutHistoryFailure { throw shutHistoryFailure }
      try store?.clearAll()
    } catch {
      rememberQuitDeletionFailure(StorageFailure(error))
    }
  }

  /// Why there is a history that isn't open. A quit can't clear that one, and the next launch says so.
  private var shutHistoryFailure: StorageFailure? {
    guard store == nil, !environment.isBenchLaunch(), ClipStore.exists(in: environment.ordinaryStore) else { return nil }
    if case .historyUnavailable(let failure)? = indicator.problem { return failure }
    return .other
  }

  func configureShelfDrops(_ drop: DropToNotchController) {
    workspaceNotch.drops = drop
    drop.openShelfFrame = { [weak self] in
      guard let self, workspaceNotch.active == .shelves, OrbitWorkspace.shared.data.current?.ids.isEmpty == true else { return nil }
      return workspaceNotch.surface?.frame
    }
    drop.onMouseUp = { [weak self] in self?.recheckBadges() }
    drop.onDragActiveChange = { [weak self, weak drop] active in
      guard let self else { return }
      defer { refreshActivityIndicators() }
      if active {
        if drop?.openShelfFrame?() != nil {
          hover.stop() // Keep the tray reachable even if a leave timer was pending.
        } else { dismissWorkspace() }
      } else {
        // A draft belongs to one drag, including a drag cancelled before the shake. One whose drop is
        // still being saved, as when the screens change, waits for its clip.
        if drop?.isSaving != true { draftShelf = nil }
        guard workspaceNotch.active == .shelves, let geometry = workspaceNotch.geometry else { return }
        hover.beginHover(in: geometry)
        hover.railRegion = workspaceNotch.railTarget
        hover.pointerCrossedBoundary(at: pointerLocation())
      }
    }
    // A shake starts a new shelf. It is kept only once the dropped item has been saved, so a
    // cancelled or refused drop leaves no empty shelf behind.
    drop.shelfDestination = { [weak self] in
      guard let self else { return nil }
      let hub = OrbitWorkspace.shared, group = hub.data.current?.group ?? "Personal"
      if let draft = draftShelf, !hub.data.shelves.contains(where: { $0.id == draft.id }) { return (draft, hub.data.shake) }
      let draft = Shelf(id: UUID(), tint: ShelfTint.allCases[hub.data.shelves.count % ShelfTint.allCases.count], group: group,
                        name: hub.freshShelfName(in: group))
      draftShelf = draft
      return (draft, hub.data.shake)
    }
    drop.onShelfDrop = { [weak self] id, shelf in
      let hub = OrbitWorkspace.shared, draft = self?.draftShelf
      hub.update { record in
        if let draft, draft.id == shelf, !record.shelves.contains(where: { $0.id == shelf }) {
          record.shelves.append(draft)
          record.selected = shelf
        }
        record.add(id.rawValue, to: shelf)
      }
      if draft?.id == shelf { self?.draftShelf = nil } // another drag may have started a new shelf meanwhile
      if draft?.id != shelf, self?.workspaceNotch.active == .shelves, hub.data.current?.id == shelf { return }
      if let target = hub.data.shelves.first(where: { $0.id == shelf }) {
        hub.floatShelf?(target, NSEvent.mouseLocation)
      }
    }
    floatingShelf.drop = { [weak drop] shelf, snapshot in
      drop?.handleShelfDrop(snapshot: snapshot, target: shelf) ?? false
    }
  }

  private func configureWorkspace() {
    let hub = OrbitWorkspace.shared
    hub.open = { [weak self] in self?.openLibrary(section: .tool($0)) }
    hub.openClipboard = { [weak self] in
      guard let self, let screen = libraryWindow.activeWindow?.screen ?? screenUnderPointer else { return }
      let geometry = historyGeometry(NotchGeometry(screen: screen))
      let previous = presence.previousApp
      presence.goBack { libraryWindow.close() }
      Task { @MainActor [weak self] in
        guard let self, !isOpen, !workspaceNotch.isShowingTool else { return }
        open(.keyboard, in: geometry)
        handoff = previous
      }
    }
    hub.floatShelf = { [weak self] shelf, point in
      guard let self, let store else { return }
      dismissWorkspace()
      floatingShelf.show(shelf, store: store, near: point)
    }
    floatingShelf.open = { [weak self] id in
      self?.openLibrary(section: .tool(.shelves))
      self?.libraryWindow.openShelf(id)
    }
    floatingShelf.tell = { [weak self] in self?.finishCopy($0) }
    floatingShelf.copy = { [weak self] id in
      guard let self, let store else { return }
      Paster.copy(id, plainText: false, store: store) { [weak self] outcome in
        if let notice = outcome.notice { self?.finishCopy(notice) }
      }
    }
    workspaceNotch.rest.regionChanged = { [weak self] in self?.fitActivityTriggers() }
    workspaceNotch.rest.asleep = { [weak self] in self?.capture?.isPaused == true }
    workspaceNotch.rest.polled = { [weak self] in self?.capture?.isPolling == true }
    shell.onClosed = { [weak self] in self?.recheckBadges() }
    // Something that covers the notch or holds back the finished card opened, closed or was covered.
    for name in [NSWindow.willCloseNotification, NSWindow.didChangeOcclusionStateNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(recheckBadges), name: name, object: nil)
    }
    workspaceNotch.rest.blocked = { [weak self] in
      guard let self else { return true }
      return isTerminating || isOpen || isClosing || shell.isVisible || workspaceNotch.rail != nil ||
        dropToNotch?.isDragActive == true
    }
    workspaceNotch.rest.holdsCard = { [weak self] in
      guard let self else { return true }
      return search?.query.isEmpty == false || historyMenu.isTracking ||
        delivering || returnWaitTimer?.isValid == true || NSEvent.pressedMouseButtons != 0 ||
        NSApp.modalWindow != nil || presence.openWindowCount > 0 ||
        NSApp.windows.contains { $0.isVisible && $0 is NSPanel && !($0 is OrbitPanel) && $0.styleMask.contains(.nonactivatingPanel) }
    }
    workspaceNotch.settings = { [weak self] in self?.dismissWorkspace(); self?.showSettings() }
    hub.agentCompleted = { [weak self] in self?.workspaceNotch.rest.enqueue($0) }
    hub.onOpenFailed = { [weak self] notice in
      guard let self, let screen = screenUnderPointer else { return }
      accessibilityHint.show(notice, in: NotchGeometry(screen: screen))
    }
    hub.onTelemetry = { [weak self] in
      guard let self else { return }
      (workspaceNotch.page as? AgentDashboard)?.tick()
      workspaceNotch.rest.refresh()
    }
    let requests: () -> Void = { [weak self] in
      self?.workspaceNotch.refreshSessions()
      self?.workspaceNotch.rest.refresh()
    }
    hub.onLive = requests
    hub.desk.changed = requests
    workspaceNotch.rest.banner.view = { [weak self] in self?.route(.tool(.agents), from: $0) }
    workspaceNotch.rest.banner.open = { OrbitWorkspace.shared.returnToSource($0) }
    workspaceNotch.rest.banner.connect = { [weak self] provider, geometry in
      self?.route(.tool(.agents), from: geometry)
      (self?.workspaceNotch.page as? AgentDashboard)?.connect(provider)
    }
    hub.onChange = { [weak self] activity in
      guard let self else { return }
      if activity {
        workspaceNotch.refreshSessions()
        // The terminal callback follows this change synchronously. Let it take
        // over the existing badges before retiring the last running watch.
        if OrbitWorkspace.shared.data.featured == nil, workspaceNotch.rest.current != nil {
          Task { @MainActor [weak self] in self?.refreshActivityIndicators() }
        } else { refreshActivityIndicators() }
      } else {
        floatingShelf.refresh()
        showPasteMode()
        if workspaceNotch.destination == .home || workspaceNotch.active == .shelves || workspaceNotch.active == .queue {
          workspaceNotch.refresh()
        }
        workspaceNotch.systemSettingChanged()
      }
    }
    configurePasteMode(hub)
    hub.copyNext = { [weak self] in self?.deliverNext(paste: false) }
    hub.pasteNext = { [weak self] in self?.deliverNext(paste: true) }
    hub.pasteQueued = { [weak self] id in self?.deliverNext(paste: true, chosen: id) }
    workspaceNotch.onBoundary = { [weak self] in self?.hover.pointerCrossedBoundary(at: $0) }
    workspaceNotch.close = { [weak self] in self?.dismissWorkspace() }
    workspaceNotch.railChanged = { [weak self] rail in
      guard let self, let geometry = workspaceNotch.geometry else { return }
      hover.resize(to: geometry, rail: rail)
    }
    workspaceNotch.resized = { [weak self] geometry in
      guard let self else { return }
      hover.resize(to: geometry, rail: workspaceNotch.railTarget)
    }
    for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                 NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.didActivateApplicationNotification] {
      NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(recheckPointer), name: name, object: nil)
    }
    hub.openLibrary = { [weak self] in self?.openLibrary(section: .library) }
    hub.openCalendar = { [weak self] day in
      self?.openLibrary(section: .tool(.calendar))
      self?.libraryWindow.openDay(day)
    }
    hub.copyClips = { [weak self] in self?.copyClips($0) }
    hub.saveClips = { [weak self] in self?.saveClips($0) }
    workspaceNotch.navigate = { [weak self] in self?.route($0, from: $1) }
    workspaceNotch.paste = { [weak self] in self?.workspaceNotch.deliver?($0, []) }
    workspaceNotch.deliver = { [weak self] id, flags in
      guard let self else { return }
      let mode = Paster.writeMode(flags: flags, plainTextByDefault: settings.values.plainTextDefault), destination = snapshotDestination(for: mode)
      dismissWorkspace()
      paste(id, mode: mode, activation: perfSignposts.beginPaste(), destination: destination)
    }
  }

  private func configurePasteMode(_ hub: OrbitWorkspace) {
    guard let store else { return }
    hub.pasteMode?.turnOff()
    let mode = environment.makePasteMode(store)
    hub.pasteMode = mode
    func show(_ present: @escaping (AccessibilityHintController, NotchGeometry) -> Void) {
      guard let geometry = screenUnderPointer.map({ NotchGeometry(screen: $0) }) else { return }
      present(accessibilityHint, geometry)
    }
    mode.tell = { notice in show { $0.show(notice, in: $1) } }
    mode.explainAccess = { show { $0.show(message: "Soltro needs Accessibility access for this", in: $1) } }
    mode.captureNow = { [weak self] in self?.capture?.captureNow() }
    mode.isCapturing = { [weak self] in self?.capture?.isSaving == true }
    mode.isDelivering = { [weak self] in self?.delivering == true }
    mode.defaultMode = { [weak self] in self?.defaultPasteMode ?? .normal }
    indicator.stopQueue = { [weak mode] in mode?.turnOff() }
    hub.collector.clipboard = { [weak self] in self?.capture?.clipboard ?? .max }
    hub.collector.tell = mode.tell
  }

  /// Everything outside the queue's own pages that shows the queue or its ⌘V mode.
  private func showPasteMode() {
    let hub = OrbitWorkspace.shared, left = hub.pasteMode?.remaining ?? 0, collected = hub.collector.isOn ? hub.data.queue.count : nil
    if indicator.queueLeft != left || indicator.collected != collected {
      indicator.queueLeft = left
      indicator.collected = collected
      workspaceNotch.rest.refresh()
    }
    guard isOpen else { return }
    textList?.showQueue()
    imageGrid?.showQueue()
  }

  private var defaultPasteMode: WriteMode {
    Paster.writeMode(flags: [], plainTextByDefault: settings.values.plainTextDefault)
  }

  /// The first clip of the queue, or the one that was chosen in it.
  private func deliverNext(paste: Bool, chosen: String? = nil) {
    let hub = OrbitWorkspace.shared
    guard !isTerminating, !delivering, let first = hub.data.queue.first(where: { chosen == nil || $0 == chosen }), let store else { NSSound.beep(); return }
    // That clip is still first in the queue, and would be given out twice.
    guard hub.pasteMode?.isHandingOver != true else {
      NSSound.beep()
      hub.pasteMode?.tell?(PasteNotice(title: "Not yet. Try again.", detail: "The app is still taking the last clip."))
      return
    }
    delivering = true
    let mode: WriteMode = paste ? defaultPasteMode : .copyOnly
    if paste, NSApp.isActive, libraryWindow.activeWindow?.isKeyWindow == true {
      guard let target = presence.previousApp, !target.isTerminated, presence.openWindowCount > 0 else {
        queueReturnFailed()
        return
      }
      // Settings can stay open in its own window.
      presence.goBack { libraryWindow.close() }
      Task { [weak self] in
        await self?.awaitQueueTarget(target, first: first, mode: mode, store: store, anyPlace: chosen != nil)
      }
      return
    }
    deliver(first, mode: mode, store: store, destination: snapshotDestination(for: mode), anyPlace: chosen != nil)
  }

  func awaitQueueTarget(_ target: NSRunningApplication, first: String, mode: WriteMode, store: ClipStore, anyPlace: Bool = false,
                        frontmost: () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication }) async {
    let before = OrbitWorkspace.shared.data.queue
    if await returned(to: target, frontmost: frontmost, while: {
      let queue = OrbitWorkspace.shared.data.queue, id = placeInQueue(first, store, before: before)
      return anyPlace ? queue.contains(id) : queue.first == id
    }) {
      deliver(first, mode: mode, store: store, destination: Paster.Destination(pid: target.processIdentifier), anyPlace: anyPlace, before: before)
    } else {
      queueReturnFailed()
    }
  }

  /// Whose place in the queue the clip `first` has now: its own, or that of the older clip it joined meanwhile.
  /// Collect puts the whole copy in the place of a clip that only equalled its first half. A whole copy that was
  /// queued `before` has a place of its own: `first` was taken out then.
  private func placeInQueue(_ first: String, _ store: ClipStore, before: [String]) -> String {
    if OrbitWorkspace.shared.data.queue.contains(first) { return first }
    let own = store.ownClip(ItemID(first)).rawValue, whole = store.current(ItemID(first)).rawValue
    return own == first && !before.contains(whole) ? whole : own
  }

  /// Waits up to half a second for `target` to be in front again. A different app in front ends the wait.
  private func returned(to target: NSRunningApplication, frontmost: () -> NSRunningApplication?,
                        while wanted: () -> Bool = { true }) async -> Bool {
    for _ in 0..<25 {
      guard !isTerminating, !Task.isCancelled, !target.isTerminated, wanted() else { return false }
      let front = frontmost()
      if front == target { return true }
      guard Self.isSwitching(front) else { return false }
      try? await Task.sleep(for: .milliseconds(20))
    }
    return false
  }

  /// Orbit, or nothing, is in front: the previous app isn't back yet.
  private static func isSwitching(_ front: NSRunningApplication?) -> Bool { front == nil || front == .current }

  private func queueReturnFailed() {
    delivering = false
    guard !isTerminating else { return }
    NSSound.beep()
    if let screen = screenUnderPointer {
      accessibilityHint.show(PasteNotice(title: "Couldn’t return to the app.", detail: "Queue unchanged."),
                             in: NotchGeometry(screen: screen))
    }
  }

  /// `before`: the queue when the person asked, if that is a moment ago.
  private func deliver(_ first: String, mode: WriteMode, store: ClipStore, destination: Paster.Destination?, anyPlace: Bool = false,
                       before: [String]? = nil) {
    let hub = OrbitWorkspace.shared, paste = mode != .copyOnly, before = before ?? hub.data.queue
    earlyReturn?.cancel()
    if paste { dismissWorkspace() }
    let completion: @MainActor (Paster.Outcome) -> Void = { [weak self] outcome in
      guard let self else { return }
      self.delivering = false
      if outcome.result == .pasted { hub.pasteMode?.otherPaste() }
      if paste ? outcome.result == .pasted : outcome.didWrite {
        let id = placeInQueue(first, store, before: before)
        if anyPlace { hub.pasted(id) } else { hub.update { $0.advance(id, delivered: true) } }
        if let notice = outcome.notice, let geometry = self.screenUnderPointer.map({ NotchGeometry(screen: $0) }) {
          self.accessibilityHint.show(notice, in: geometry) // some of its files were missing
        }
      } else {
        NSSound.beep()
        if let geometry = self.screenUnderPointer.map({ NotchGeometry(screen: $0) }) {
          if let notice = outcome.notice { self.accessibilityHint.show(notice, in: geometry) } // missing files, said as such
          else { self.accessibilityHint.show(message: outcome.didWrite ? "Copied only. Queue unchanged." : "Cannot use this clip. Queue unchanged.", in: geometry) }
        }
      }
    }
    if let performPaste {
      performPaste(ItemID(first), mode, store, completion)
    } else {
      Paster.paste(ItemID(first), mode: mode, store: store, destination: destination, completion: completion)
    }
  }

  /// Where a one-line result from the notch is shown.
  private func tell(_ message: String) {
    guard let geometry = screenUnderPointer.map({ NotchGeometry(screen: $0) }) else { return }
    accessibilityHint.show(message: message, in: geometry)
  }

  private func finishCopy(_ notice: PasteNotice) {
    guard let geometry = screenUnderPointer.map({ NotchGeometry(screen: $0) }) else { return }
    accessibilityHint.show(notice, in: geometry)
  }

  private func copyClips(_ ids: [ItemID]) {
    guard let store else { return }
    let done: @MainActor (Bool) -> Void = { [weak self] ok in
      self?.tell(ok ? (ids.count == 1 ? "Copied" : "Copied \(ids.count) clips") : "Couldn’t copy. Some clips may be gone.")
    }
    if ids.count == 1 {
      Paster.copy(ids[0], plainText: false, store: store) { [weak self] outcome in
        // Some or all of its files are missing: say that, not "Copied".
        if let notice = outcome.notice { self?.finishCopy(notice) } else { done(outcome.didWrite) }
      }
      return
    }
    let write = Paster.textCopy()
    Task {
      let text = await Task.detached(priority: .userInitiated) { () -> String? in
        let found = ClipBundle.present(ids, in: store)
        return found.count == ids.count ? try? ClipBundle.joinedText(found, from: store) : nil
      }.value
      await ClipboardDoor.settle()
      // A joined copy belongs to no stored clip, so capture may keep it like any other copy.
      switch write(text) {
      case .copied: tell("Copied \(ids.count) clips")
      case .failed: tell("Couldn’t copy. Some clips may be gone.")
      case .superseded: break // something newer was copied meanwhile and stays
      }
    }
  }

  private func saveClips(_ ids: [ItemID]) {
    guard let store else { return }
    let images = settings.resolvedImageExportDirectory, texts = settings.resolvedSecureTextExportDirectory
    Task {
      let (saved, files) = await Task.detached(priority: .userInitiated) { () -> (URL?, Bool) in
        let files = ClipBundle.present(ids, in: store).contains { ClipForm($0) == .file }
        return ((try? ClipBundle.save(ids, from: store, images: images, texts: texts)), files)
      }.value
      // A name Orbit made is fine to say. A saved file keeps its own name, which is the clip's content.
      tell(saved == nil ? "Couldn’t save. Some clips or files may be gone." : files ? "Saved a copy" : "Saved " + saved!.lastPathComponent)
    }
  }

  private func refreshActivityIndicators() {
    workspaceNotch.indicators(NSScreen.screens.filter { settings.hoverEnabled(hasNotch: $0.safeAreaInsets.top > 0) })
    fitActivityTriggers()
  }

  /// Something that hides the closed notch's badges may have ended. Looks again once the event
  /// that says so has settled; a burst looks once.
  @objc private func recheckBadges() {
    guard !isRecheckingBadges else { return }
    isRecheckingBadges = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      isRecheckingBadges = false
      if !isTerminating { workspaceNotch.rest.refresh() }
    }
  }

  /// The Mac woke or another app came to the front while a panel was open on hover.
  @objc private func recheckPointer() { hover.recheck() }

  private func fitActivityTriggers() {
    let chips = workspaceNotch.rest.current
    for window in hoverWindows {
      guard let screen = window.screen else { continue }
      let rect = AgentDashboardRest.region(NotchGeometry(screen: screen).notchRect, chips: chips)
      if window.frame != rect { window.setFrame(rect, display: false) }
    }
  }

  private func historyGeometry(_ g: NotchGeometry) -> NotchGeometry {
    // Nine rows, like the study, or fewer where the screen is short.
    let height = min(473, g.screenFrame.height - g.notchRect.height - 163)
    return NotchGeometry(screenFrame: g.screenFrame, menuBarHeight: g.notchRect.height,
                         notchWidth: g.notchRect.width, panelSize: NSSize(width: 440, height: height))
  }

  private func dismissWorkspace() {
    if isOpen { close() }
    else {
      workspaceNotch.hide()
      hover.stop()
      hover.railRegion = nil
      refreshActivityIndicators()
    }
  }

  private func route(_ page: WorkspaceNotch.Destination, from geometry: NotchGeometry, explicit: Bool = true) {
    guard let store else { return }
    if isOpen { close(switching: true) }
    hover.stop()
    if page != .clipboard {
      let visible = workspaceNotch.showDestination(page, in: geometry, store: store)
      hover.beginHover(in: visible)
      hover.railRegion = workspaceNotch.railTarget
    } else {
      workspaceNotch.hide(keepingRail: true)
      openOnHover(in: historyGeometry(geometry))
      guard isOpen else { dismissWorkspace(); shell.close(animated: false); return }
    }
    if explicit {
      OrbitWorkspace.shared.openedSection(page)
      hover.waitForPointerMovement()
    } else { hover.pointerCrossedBoundary(at: pointerLocation()) }
  }

  @objc private func openTool(_ sender: NSMenuItem) {
    guard let page = WorkspaceTool(rawValue: sender.title) else { return }
    openLibrary(section: .tool(page))
  }

  @objc private func pasteQueuedItem() { deliverNext(paste: true) }
  @objc private func toggleCollect() { OrbitWorkspace.shared.collector.toggle() }

  /// The first hotkey in hover mode promotes the visible panels and keeps their selection. A shelf
  /// gets the keyboard the same way; pressed again there, the hotkey opens the history.
  func hotkeyPressed() {
    if workspaceNotch.takeKeyboard() { hover.stop(); return }
    if workspaceNotch.isShowingTool { dismissWorkspace() }
    if panelMode == .hover {
      enterKeyboardMode()
    } else if isOpen {
      let previous = selectedItemID
      navigate(kVK_DownArrow)
      followSelection(from: previous)
    } else if let screen = screenUnderPointer {
      let interval = perfSignposts.beginHotkeyOpenIfNeeded(
        panelIsOpen: isOpen,
        isHoverMode: panelMode == .hover,
        hasScreen: true
      )
      open(.keyboard, in: historyGeometry(NotchGeometry(screen: screen)), hotkeyInterval: interval)
    }
  }

  func open(_ mode: PanelMode, in geometry: NotchGeometry) {
    open(mode, in: geometry, hoverInterval: nil)
  }

  private func open(
    _ mode: PanelMode,
    in geometry: NotchGeometry,
    hoverInterval: SignpostCoordinator.HoverOpen? = nil,
    hotkeyInterval: OSSignpostIntervalState? = nil
  ) {
    finishClosing()
    capture?.captureNow() // Capture a copy made just before the hotkey.
    accessibilityHint.dismiss()
    panelMode = mode
    panelGeometry = geometry
    leftPanel?.setFrame(geometry.leftPanelRect, display: false)
    rightPanel?.setFrame(geometry.rightPanelRect, display: false)
    panelBackgrounds.refresh()
    applyPanelBackground(panelBackgrounds.style)
    if let contentBounds = rightPanel?.contentView?.bounds {
      let layout = TextPanelLayout(bounds: contentBounds)
      searchBar?.frame = layout.searchBar
      textList?.scrollView.frame = layout.list
    }
    chosePanel = false
    historyApplied = false
    if pinsCacheValid, let pinsSnapshot { applyPins(pinsSnapshot) }
    else { refreshPins() }
    captureControls?.setPanelsOpen(true)
    searchBar?.setKeyboard(false)
    showPanels(in: geometry)
    hoverInterval?.end(panelsVisible: leftPanel?.isVisible == true && rightPanel?.isVisible == true)
    if mode == .keyboard { enterKeyboardMode() }
    perfSignposts.endHotkeyOpen(hotkeyInterval)
    imageGrid?.panelDidAppear(waitingForHistory: !historyApplied)
  }

  private func applyPanelBackground(_ style: PanelBackgroundStyle) {
    leftPanel?.applyBackground(style)
    rightPanel?.applyBackground(style)
    shell.fill = .black
    leftPanel?.applyStudyBackground(panelBackgrounds.study, right: false)
    rightPanel?.applyStudyBackground(panelBackgrounds.study, right: true)
  }

  /// The windows are on screen at full size at once; only the shape and the content animate.
  private func showPanels(in geometry: NotchGeometry) {
    let animated = !OrbitMotion.reduceMotion
    let hasNotch = NSScreen.screens.first { $0.frame == geometry.screenFrame }.map { $0.safeAreaInsets.top > 0 } ?? true
    let before = shell.presented
    shell.onBoundary = { [weak self] point in
      if self?.panelMode == .hover { self?.hover.pointerCrossedBoundary(at: point) }
    }
    shell.open(in: geometry, hasNotch: hasNotch, animated: animated)
    leftPanel?.reveal(in: geometry, hasNotch: hasNotch, animated: animated, from: before)
    rightPanel?.reveal(in: geometry, hasNotch: hasNotch, animated: animated, from: before)
    leftPanel?.orderFrontRegardless()
    rightPanel?.orderFrontRegardless()
    workspaceNotch.showRail(geometry)
    hover.railRegion = workspaceNotch.railTarget
  }

  /// Only the shortcut, the Library's Open in Notch or a click on search gets here.
  private func enterKeyboardMode() {
    OrbitWorkspace.shared.openedSection(.clipboard)
    stopHoverTracking()
    panelMode = .keyboard
    selectPanel(activePanel)
    guard let rightPanel, let searchBar else { return }
    rightPanel.acceptsKeyboard = true
    searchBar.setKeyboard(true)
    rightPanel.makeKeyAndOrderFront(nil)
    searchBar.rest()
  }

  private func selectNewestPanelIfNeeded() {
    guard !chosePanel, textList?.userHasMoved != true else { return }
    selectPanel(pinsSnapshot?.initialPanel ?? .text)
  }

  private func refreshPins() {
    guard let store else { return }
    pinsCacheValid = false
    pinsTask?.cancel()
    let previous = pinsSnapshot
    pinsTask = Task.detached(priority: .userInitiated) { [weak self] in
      var snapshot: PinsPanelSnapshot?
      for _ in 0..<2 where !Task.isCancelled {
        if let loaded = try? PinsPanelSnapshot(store: store, previous: previous) {
          snapshot = loaded
          break
        }
      }
      guard !Task.isCancelled else { return }
      await MainActor.run { [snapshot] in
        guard let self, !Task.isCancelled else { return }
        guard let snapshot else {
          if self.isOpen, self.search?.query.isEmpty == true { self.perfSignposts.endSearch(.failed) }
          return
        }
        self.pinsSnapshot = snapshot
        self.pinsCacheValid = true
        if self.isOpen { self.applyPins(snapshot) }
        self.pasteWaitingSlot()
      }
    }
  }

  private func applyPins(_ snapshot: PinsPanelSnapshot) {
    if search?.query.isEmpty == false {
      textList?.updateSlots(snapshot.slots)
      imageGrid?.updateSlots(snapshot.slots)
      return
    }
    let previous = selectedItemID
    if historyApplied {
      textList?.reloadAfterCapture(keepSelection: chosePanel && activePanel == .text,
                                   pins: snapshot.text, slots: snapshot.slots)
      imageGrid?.reloadAfterCapture(keepSelection: chosePanel && activePanel == .images,
                                    pins: snapshot.images, slots: snapshot.slots)
    } else {
      textList?.reload(pins: snapshot.text, slots: snapshot.slots)
      imageGrid?.reload(pins: snapshot.images, slots: snapshot.slots)
      historyApplied = true
    }
    selectNewestPanelIfNeeded()
    followSelection(from: previous)
    finishSearch(.shown)
  }

  private func selectPanel(_ panel: Panel) {
    activePanel = panel
    imageGrid?.setSelectionActive(panel == .images)
    updateSearchPaging()
  }

  private func hoverHistoryItem(_ id: ItemID?, in panel: Panel, selects: Bool) {
    guard isOpen else { return }
    if id != nil {
      hoveredPanel = panel
      // Tracking areas can synthesize an enter when the window opens under a stationary pointer.
      // Only movement overrides the initial selection and the wait for a pending capture.
      if selects {
        chosePanel = true
        if activePanel != panel { selectPanel(panel) }
      }
    } else {
      guard hoveredPanel == panel else { return }
      hoveredPanel = nil
    }
    previewDwell?.hover(id, towardPreview: pointerTravel.update(NSEvent.mouseLocation, toward: preview?.placement))
  }

  private func navigate(_ key: Int) {
    switch key {
    case kVK_LeftArrow, kVK_RightArrow:
      chosePanel = true
      selectPanel(key == kVK_LeftArrow ? .images : .text)
    case kVK_UpArrow, kVK_DownArrow:
      chosePanel = true
      let offset = key == kVK_UpArrow ? -1 : 1
      if activePanel == .images { imageGrid?.moveSelection(by: offset) }
      else { textList?.moveSelection(by: offset) }
    default: break
    }
    // The search field keeps the keyboard, so nothing else says which clip was chosen.
    sayWhenSettled { [weak self] in
      guard let self else { return nil }
      return activePanel == .images ? imageGrid?.spokenSelection : await textList?.spokenSelection()
    }
  }

  private func sayWhenSettled(_ text: @escaping @MainActor () async -> String?) {
    Spoken.settle(from: rightPanel) { [weak self] in
      guard self?.panelMode == .keyboard, let text = await text() else { return nil }
      return self?.panelMode == .keyboard ? text : nil // the panels can close meanwhile
    }
  }

  private var selectedItemID: ItemID? {
    activePanel == .images ? imageGrid?.selectedItemID : textList?.selectedItemID
  }

  // A context menu or hover can preview even the selected row without following selection.
  enum PreviewOrigin: Equatable {
    case selection, hover(Panel), contextMenu

    enum Update: Equatable {
      case keep, close, show(ItemID, Panel)
    }

    func update(target: ItemID?, from previous: ItemID?, to current: ItemID?, in panel: Panel) -> Update {
      guard self == .selection, let previous, target == previous, previous != current else { return .keep }
      guard let current else { return .close }
      return .show(current, panel)
    }
  }

  private func followSelection(from previous: ItemID?) {
    let current = selectedItemID
    // Discard a dwell queued for the old rows.
    if previous != current, previewDwell?.hovered != nil { previewDwell?.cancel(keepingHover: true) }
    switch previewOrigin.update(target: preview?.target, from: previous, to: current, in: activePanel) {
    case .keep: break
    case .close: preview?.close()
    case .show(let id, let panel): showPreview(id, in: panel)
    }
  }

  enum QuickSlotOutcome: Equatable {
    case paste(ItemID)
    case ignore
    case beep
  }

  static func resolveQuickSlot(_ number: Int, snapshot: PinsPanelSnapshot?, store: ClipStore) -> QuickSlotOutcome {
    guard let snapshot else { return .beep }
    guard let id = snapshot.slots.item(at: number) else { return .ignore }
    guard let summary = try? store.summary(id) else { return .beep }
    return summary.isPinned ? .ignore : .paste(id)
  }

  private func handlePins(_ action: PinShortcuts.Action, item: ItemID? = nil) {
    guard let store else { return }
    if case .slot(let number) = action {
      let mode = defaultPasteMode, destination = snapshotDestination(for: mode)
      guard pinsCacheValid, capture?.isSaving != true else {
        return waitForSlot(number, mode: mode, destination: destination)
      }
      cancelWaitingPaste()
      let activation = pinsSnapshot?.slots.item(at: number) != nil ? perfSignposts.beginPaste() : nil
      pasteSlot(number, mode: mode, destination: destination, activation: activation, store: store)
      return
    }
    guard let id = item ?? selectedItemID, search?.returnAction(selected: id) != .ignore else { return }
    do {
      switch action {
      case .toggle:
        if try store.summary(id).isPinned { try store.unpin(id) }
        else { try store.pin(id) }
      case .move(let offset): try store.movePin(id, by: offset)
      case .queue:
        OrbitWorkspace.shared.toggleQueued(id.rawValue)
        let queued = OrbitWorkspace.shared.data.queue.contains(id.rawValue)
        NSAccessibility.post(element: NSApp.keyWindow ?? NSApp as Any, notification: .announcementRequested, userInfo: [
          .announcement: queued ? "Added to queue" : "Removed from queue",
          .priority: NSAccessibilityPriorityLevel.medium.rawValue,
        ])
        return
      case .delete:
        delete(id, from: store)
        return
      case .slot: return
      }
      didChangePins(action, id)
    } catch {
      NSSound.beep()
    }
  }

  /// An explicit numbered chord uses the same global slot as its badge.
  private func pasteSlot(_ number: Int, mode: WriteMode, destination: Paster.Destination?,
                         activation: PasteActivation?, store: ClipStore) {
    switch Self.resolveQuickSlot(number, snapshot: pinsSnapshot, store: store) {
    case .paste(let id):
      paste(id, mode: mode, activation: activation ?? perfSignposts.beginPaste(), destination: destination)
    case .beep:
      activation?.end(with: .cancelled)
      NSSound.beep()
    case .ignore:
      activation?.end(with: .cancelled)
    }
  }

  /// A copy is on its way, or its row isn't shown yet, so the slots still stand for the clips before it.
  /// Waits as Return does: the same gate and limit, and the later press counts.
  private func waitForSlot(_ number: Int, mode: WriteMode, destination: Paster.Destination?) {
    cancelWaitingPaste()
    let activation = perfSignposts.beginPaste()
    activation.markWaitedForCapture()
    waitingSlot = (activation, number, mode, destination)
    startWaitTimer()
    pasteWaitingSlot()
  }

  /// Runs when a capture has finished and when new rows are shown. Both must have happened.
  private func pasteWaitingSlot() {
    guard let slot = waitingSlot, let store else { return }
    if let gate = capture?.gate, gate.capturesInFlight > 0 {
      gate.returnPressed(userHasMoved: false) { [weak self] in self?.pasteWaitingSlot() }
      return
    }
    guard pinsCacheValid else { return }
    waitingSlot = nil
    returnWaitTimer?.invalidate()
    pasteSlot(slot.number, mode: slot.mode, destination: slot.destination, activation: slot.activation, store: store)
  }

  @discardableResult
  private func endWaitingSlot(_ outcome: PerformanceSignposts.PasteActivationOutcome) -> Bool {
    guard let slot = waitingSlot else { return false }
    waitingSlot = nil
    slot.activation.end(with: outcome)
    return true
  }

  /// Drops a Return or ⌘1–9 that still waits, so it never pastes later.
  private func cancelWaitingPaste() {
    returnWaitTimer?.invalidate()
    perfSignposts.cancelWaitingReturn(gate: capture?.gate)
    endWaitingSlot(.captureWaitCancelled)
  }

  /// A delete runs on the history writers' queue at user-initiated priority, never on the main
  /// thread, so it can wait behind a capture. It is registered with `userDeletes` first, so a
  /// quit meanwhile waits for it. The panels refresh on both outcomes, then an error beeps,
  /// unless a quit is under way: then the failure becomes the next launch's notice.
  private func delete(_ id: ItemID, from store: ClipStore) {
    userDeletes.flushStaged()
    let token = userDeletes.begin(), asked = store.stagedSoFar
    let queue = capture?.workQueue ?? DispatchQueue.global(qos: .userInitiated)
    queue.async(qos: .userInitiated, flags: .enforceQoS) { [weak self] in
      var failure: StorageFailure?
      do {
        try store.delete(id, asked: asked, onCommit: { [weak self] in
          DispatchQueue.main.async { [weak self] in self?.didDeleteItem(id) }
        })
      } catch { failure = StorageFailure(error) }
      DispatchQueue.main.async { [self, failure] in
        MainActor.assumeIsolated {
          guard let self else { return }
          let deferred = self.userDeletes.end(token, failure: failure)
          self.didChangePins(.delete, id)
          if failure != nil, !deferred { NSSound.beep() }
        }
      }
    }
  }

  /// Discard the old panel windows before asking storage for a replacement snapshot.
  /// If that read fails, no deleted selection, row or preview remains actionable.
  private func didDeleteItem(_ id: ItemID) {
    // Also called when a delete is only staged: shelves and queue wait until the clip is really gone.
    // One that had joined another clip went as that clip.
    let clips = Set([id, store?.ownClip(id) ?? id])
    if let gone = try? store?.clipsToForget(Set(clips.map(\.rawValue))), !gone.isEmpty { OrbitWorkspace.shared.forget(gone) }
    previewDwell?.cancel()
    preview?.close()
    pinsTask?.cancel()
    pinsSnapshot = nil
    pinsCacheValid = false
    historyApplied = false
    textList?.releaseWindow(keepingScroll: true)
    imageGrid?.clearAfterHistoryReset()
    clips.forEach(libraryWindow.removeDeletedItemIfOpen)
    if search?.query.isEmpty == false { search?.refresh() }
  }

  private func didChangePins(_ action: PinShortcuts.Action, _ id: ItemID) {
    chosePanel = true
    previewDwell?.cancel()
    preview?.close()
    refreshPins()
    libraryWindow.refreshIfOpen()
    if search?.query.isEmpty == false {
      searchSelectionAfterPinAction = action == .delete ? nil : id
      search?.refresh()
    }
  }

  private func handleSearchAction(_ action: SearchBar.Action) {
    switch action {
    case .escape:
      if search?.query.isEmpty == false {
        editSearch("")
        searchBar?.clearField()
      } else if preview?.isOpen == true {
        previewDwell?.cancel()
        preview?.close()
      } else { close() }
    case .preview:
      guard let id = selectedItemID, search?.isLoading != true else { return }
      togglePreview(id, in: activePanel)
    case .navigate(let key):
      previewDwell?.cancel(keepingHover: true)
      navigate(key)
      // An open preview follows the selection in place.
      if preview?.isOpen == true {
        if let id = selectedItemID { showPreview(id, in: activePanel) } else { preview?.close() }
      }
    case .page(let forward):
      previewDwell?.cancel()
      preview?.close()
      search?.turnPage(activePanel, forward: forward)
    case .paste(let flags): returnPressed(flags)
    case .pins(let action): handlePins(action)
    }
  }

  /// With a preview open, ⌥ and an arrow or page key scroll it, and ⌘ with +, - or 0 zooms its picture.
  private func movePreview(_ event: NSEvent) -> Bool {
    guard preview?.isOpen == true, let key = PreviewKey(event) else { return false }
    let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
    guard key.zooms ? flags.subtracting(.shift) == .command : flags == .option else { return false }
    // In a query ⌥← and ⌥→ go from word to word.
    if key == .left || key == .right, search?.query.isEmpty == false { return false }
    return preview?.move(key) ?? false
  }

  private func editSearch(_ query: String) {
    guard let search, query != search.query, isOpen else { return }
    perfSignposts.beginSearch()
    cancelWaitingPaste()
    previewDwell?.cancel()
    preview?.close()
    searchSelectionAfterPinAction = nil
    search.setQuery(query)
  }

  private var staleDimTask: Task<Void, Never>?

  /// After 150 ms of a search that is still running, dims the kept rows. A newer keystroke does
  /// not restart a dim already shown; a load that ends first never dims.
  private func scheduleStaleDim() {
    guard textList?.isStale != true, imageGrid?.isStale != true else { return }
    staleDimTask?.cancel()
    staleDimTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(150))
      guard !Task.isCancelled, let self, self.search?.isLoading == true else { return }
      self.textList?.setStale(true)
      self.imageGrid?.setStale(true)
    }
  }

  private func clearStaleDim() {
    staleDimTask?.cancel()
    staleDimTask = nil
    textList?.setStale(false)
    imageGrid?.setStale(false)
  }

  private func showSearch(_ update: SearchInteraction.Update) {
    guard isOpen, let search else { return }
    if search.isLoading { if !search.query.isEmpty { scheduleStaleDim() } } else { clearStaleDim() }
    switch update {
    case .query where search.query.isEmpty:
      searchSelectionAfterPinAction = nil
      chosePanel = false
      historyApplied = false
      if pinsCacheValid, let pinsSnapshot { applyPins(pinsSnapshot) }
      else {
        textList?.showSearch(SearchResultPage(), loading: true)
        imageGrid?.showSearch(SearchResultPage(), loading: true)
        refreshPins()
      }
    case .query where search.isLoading:
      // Keep the rows on screen until the answer arrives; the lists are replaced in one reload.
      break
    case .query(let failed):
      let preferred = search.isLoading ? nil : searchSelectionAfterPinAction
      textList?.showSearch(search.page(in: .text), loading: search.isLoading,
                           slots: pinsSnapshot?.slots, keeping: preferred)
      imageGrid?.showSearch(search.page(in: .images), loading: search.isLoading,
                            slots: pinsSnapshot?.slots, keeping: preferred)
      let keptPanel = preferred.flatMap { id in Panel.allCases.first { search.page(in: $0).contains(id) } }
      if let panel = keptPanel ?? search.preferredPanel { selectPanel(panel) }
      if !search.isLoading {
        searchSelectionAfterPinAction = nil
        finishSearch(failed ? .failed : .shown)
        if !failed, Panel.allCases.allSatisfy({ search.page(in: $0).rows.isEmpty }) {
          let query = search.query
          sayWhenSettled { [weak search] in search?.query == query && search?.isLoading == false ? "No matches" : nil }
        }
      }
    case .page(let panel) where !search.isLoading:
      if panel == .images { imageGrid?.showSearch(search.page(in: panel)) }
      else { textList?.showSearch(search.page(in: panel)) }
    case .page: break
    }
    updateSearchPaging()
  }

  private func finishSearch(_ outcome: PerformanceSignposts.SearchOutcome) {
    guard perfSignposts.hasPendingSearch else { return }
    textList?.table.layoutSubtreeIfNeeded()
    imageGrid?.collectionView.layoutSubtreeIfNeeded()
    perfSignposts.endSearch(outcome)
  }

  private func updateSearchPaging() {
    guard let search else { return }
    searchBar?.updatePaging(previous: search.canTurnPage(activePanel, forward: false),
                            next: search.canTurnPage(activePanel, forward: true))
  }

  private func close(pasting: Bool = false, switching: Bool = false) {
    finishClosing()
    workspaceNotch.hide(keepingRail: switching)
    hover.railRegion = nil
    if !switching { refreshActivityIndicators() }
    let fading = panelMode == .hover && !pasting
    clearStaleDim()
    perfSignposts.endSearch(.cancelled)
    panelMode = nil
    handoff = nil
    historyApplied = false
    stopHoverTracking()
    cancelWaitingPaste()  // Esc or closing never pastes later
    hoveredPanel = nil
    previewDwell?.cancel()
    preview?.close()
    let animated = !OrbitMotion.reduceMotion
    // Going to another destination keeps the shape up: it becomes that destination.
    if !switching { shell.close(animated: animated) }
    isClosing = true
    if fading, animated, !switching {
      // Only panels that never had the keyboard wait for the fade; the rest hand focus back now.
      for panel in [leftPanel, rightPanel].compactMap({ $0 }) { panel.fadeContentOut() }
      let timer = Timer(timeInterval: NotchMotion.contentFadeOut, repeats: false) { [weak self] _ in
        MainActor.assumeIsolated { self?.finishClosing() }
      }
      closingTimer = timer
      RunLoop.main.add(timer, forMode: .common)
    } else {
      finishClosing()
    }
  }

  /// Takes the closed panels off screen and lets their rows go. A new open runs it early.
  private func finishClosing() {
    guard isClosing else { return }
    closingTimer?.invalidate()
    closingTimer = nil
    textList?.releaseWindow()
    imageGrid?.panelDidClose()
    for panel in [leftPanel, rightPanel].compactMap({ $0 }) {
      panel.orderOut(nil)
      panel.resetFade()
    }
    rightPanel?.acceptsKeyboard = false
    searchBar?.setKeyboard(false)
    searchBar?.clearField()
    captureControls?.setPanelsOpen(false)
    searchSelectionAfterPinAction = nil
    search?.clearQuery()
    isClosing = false
    recheckBadges()
  }

  private func releaseIdleMemory() {
    if !isOpen {
      textList?.purgeIdleViews()
    }
    store?.releaseIdleMemory()
    CATransaction.flush()
    // Run pressure relief on the next main-queue turn after AppKit's autoreleasepool
    // and CoreAnimation's transaction commit have actually freed the detached view pools.
    DispatchQueue.main.async {
      CATransaction.flush()
      malloc_zone_pressure_relief(nil, 0)
    }
  }

  /// Return: paste the selection, which is the newest item unless the user chose a row.
  /// While a capture is in flight the newest item isn't known yet, so Return waits for it,
  /// without blocking. If it hasn't landed after `returnWaitLimit`, or it failed, nothing is
  /// pasted: Orbit beeps and the panel stays open (Return again, or Esc).
  private func returnPressed(_ flags: NSEvent.ModifierFlags) {
    // Captured before any lookup and retained by this Return's callback.
    let destination = snapshotDestination(for: Paster.writeMode(
      flags: flags, plainTextByDefault: settings.values.plainTextDefault))
    switch search?.returnAction(selected: selectedItemID) ?? .history {
    case .paste(let id):
      let activation = perfSignposts.beginPaste()
      activate(id, flags: flags, activation: activation, destination: destination)
      return
    case .ignore: return
    case .history: break
    }
    guard let list = textList else { return }
    let gate = capture?.gate ?? PasteGate()
    returnWaitTimer?.invalidate()
    endWaitingSlot(.captureWaitCancelled)
    let decision = perfSignposts.returnPressed(
      gate: gate,
      userHasMoved: chosePanel || list.userHasMoved
    ) { [weak self] activation in
      guard let self else {
        activation.end(with: .captureWaitCancelled)
        return
      }
      returnWaitTimer?.invalidate()
      let id = chosePanel || list.userHasMoved ? selectedItemID : (try? store?.initialSelection()?.id)
      guard let id else {
        activation.end(with: activation.waitedForCapture ? .failedAfterCaptureWait : .cancelled)
        return
      }
      activate(id, flags: flags, activation: activation, destination: destination)
    }
    if decision == .waiting { startWaitTimer() }
  }

  private func startWaitTimer() {
    let timer = Timer(timeInterval: Self.returnWaitLimit, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        let slot = self.endWaitingSlot(.captureWaitTimedOut)
        if self.perfSignposts.timeoutWaitingReturn(gate: self.capture?.gate) || slot { NSSound.beep() }
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    returnWaitTimer = timer
  }

  func snapshotDestination(for mode: WriteMode) -> Paster.Destination? {
    guard mode != .copyOnly else { return nil }
    let front = environment.frontmostApp()
    return Paster.Destination(pid: (Self.isSwitching(front) ? handoff ?? front : front)?.processIdentifier)
  }

  /// Shift reverses the paste default. Command copies without pasting.
  private func activate(_ id: ItemID, flags: NSEvent.ModifierFlags, activation: PasteActivation,
                        destination: Paster.Destination? = nil) {
    activate(
      id,
      mode: Paster.writeMode(flags: flags, plainTextByDefault: settings.values.plainTextDefault),
      activation: activation,
      destination: destination
    )
  }

  private func activate(_ id: ItemID, mode: WriteMode, activation: PasteActivation,
                        destination: Paster.Destination? = nil) {
    // A wrapped nil PID is an unknown target and must not be sampled again.
    let destination = destination ?? snapshotDestination(for: mode)
    guard search?.returnAction(selected: id) != .ignore, (try? store?.summary(id)) != nil else {
      activation.end(with: activation.waitedForCapture ? .failedAfterCaptureWait : .cancelled)
      return
    }
    paste(id, mode: mode, activation: activation, destination: destination)
  }

  private func paste(_ id: ItemID, mode: WriteMode, activation: PasteActivation,
                     destination: Paster.Destination?) {
    guard let store else {
      activation.end(.failed)
      return
    }
    // The welcome panel can be key, and would receive the ⌘V.
    environment.dismissAccessibilityWelcome()
    earlyReturn?.cancel()
    let handoff = handoff
    close(pasting: true)
    let completion: @MainActor (Paster.Outcome) -> Void = { [weak self] outcome in
      self?.finishPaste(outcome, activation: activation)
    }
    let send = { [self] in
      if let performPaste {
        performPaste(id, mode, store, completion)
      } else {
        Paster.paste(id, mode: mode, store: store, destination: destination,
                     frontmostApp: { [weak self] in
                       guard let self, self.panelMode != .keyboard else { return nil }
                       return environment.frontmostApp()?.processIdentifier
                     }, completion: completion)
      }
    }
    guard let handoff, destination?.pid == handoff.processIdentifier,
          Self.isSwitching(environment.frontmostApp()) else { return send() }
    // Return came before that app did. If it doesn't come, Paster only copies.
    earlyReturn = Task {
      _ = await returned(to: handoff, frontmost: environment.frontmostApp)
      guard !isTerminating, !Task.isCancelled else { return activation.end(with: .cancelled) }
      send()
    }
  }

  private func finishPaste(_ outcome: Paster.Outcome, activation: PasteActivation) {
    if outcome.result == .pasted { OrbitWorkspace.shared.pasteMode?.otherPaste() }
    let signpost: PerformanceSignposts.PasteOutcome = switch outcome.result {
    case .pasted: .posted
    case .copiedOnly: .copiedOnly
    case .copiedOnlyWithHint: .copiedOnlyMissingAccessibility
    case .filesMissing, .failed: .failed
    }
    activation.end(signpost)
    guard let geometry = panelGeometry ?? screenUnderPointer.map({ NotchGeometry(screen: $0) }) else { return }
    if case .copiedOnlyWithHint(let message) = outcome.result {
      accessibilityHint.show(message: outcome.notice.map { "\($0.title) Press ⌘V to paste" } ?? message, in: geometry)
    } else if let notice = outcome.notice {
      accessibilityHint.show(notice, in: geometry)
    }
  }

  private func menu(for id: ItemID) -> NSMenu? {
    guard !isClosing, search?.returnAction(selected: id) != .ignore, let summary = try? store?.summary(id) else { return nil }
    return historyMenu.menu(for: id, pinned: summary.isPinned, plainTextByDefault: settings.values.plainTextDefault,
                            workspace: OrbitWorkspace.shared.data)
  }

  private func handleMenuAction(_ action: HistoryContextMenu.Action, id: ItemID) {
    switch action {
    case .paste(let mode):
      let activation = perfSignposts.beginPaste()
      activate(id, mode: mode, activation: activation)
    // While the menu was open the clip can have joined an older one, which gets the place.
    case .enqueue:
      let id = (store?.ownClip(id) ?? id).rawValue
      OrbitWorkspace.shared.editQueue { queue in
        if !queue.contains(id) { queue.append(id) }
      }
    case .shelf(let shelf):
      let id = (store?.ownClip(id) ?? id).rawValue
      OrbitWorkspace.shared.update { $0.add(id, to: shelf) }
    case .togglePin: handlePins(.toggle, item: id)
    case .preview:
      if let item = try? store?.summary(id) { togglePreview(id, in: item.panel, origin: .contextMenu) }
    case .delete: handlePins(.delete, item: id)
    }
  }

  private func togglePreview(_ id: ItemID, in panel: Panel, origin: PreviewOrigin = .selection) {
    guard let rightPanel, let leftPanel else { return }
    previewDwell?.cancel()
    preview?.toggle(id, beside: rightPanel, imagePanel: leftPanel.frame, onLeftOf: panel == .images ? leftPanel : nil)
    if preview?.isOpen == true { previewOrigin = origin }
  }

  /// Opens the side preview on the item's panel, or retargets it in place.
  private func showPreview(_ id: ItemID, in panel: Panel, origin: PreviewOrigin = .selection) {
    guard isOpen, let rightPanel, let leftPanel, search?.returnAction(selected: id) != .ignore else { return }
    preview?.show(id, beside: rightPanel, imagePanel: leftPanel.frame, onLeftOf: panel == .images ? leftPanel : nil)
    if preview?.target == id { previewOrigin = origin }
  }

  /// The open preview (and the gap beside it) counts as inside the hover union.
  private func previewRegionChanged(_ region: NSRect?) {
    hover.extraRegion = region
    if region == nil { previewOrigin = .selection }
    if region == nil, panelMode == .hover {
      // A preview closing under the pointer must not leave the panels open forever.
      hover.pointerCrossedBoundary(at: NSEvent.mouseLocation)
    }
  }

  private func trackHistoryMenu(_ tracking: Bool) {
    guard panelMode == .hover, let panelGeometry else { return }
    if tracking {
      hover.stop()
    } else {
      hover.beginHover(in: panelGeometry)
      hover.pointerCrossedBoundary(at: NSEvent.mouseLocation)
    }
  }

  @objc private func benchLibrary(_ note: Notification) {
    guard benchStore != nil, let command = note.object as? String else { return }
    if !libraryWindow.isOpen { openLibrary(section: .library) }
    libraryWindow.benchDrive(command)
  }

  @objc private func benchToggle() {
    if isOpen { close() } else {
      stopHoverTracking()
      finishClosing()
      guard let leftPanel,
            let screen = NSScreen.screens.first(where: { $0.frame.contains(leftPanel.frame) }) else { return }
      showPanels(in: NotchGeometry(screen: screen))
    }
  }

  private var screenUnderPointer: NSScreen? {
    let point = NSEvent.mouseLocation
    return NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    panelBackgrounds.refresh()
    captureControls?.updateMenu()
    indicator.limitsOnHold = settings.values.limitsOnHold
    indicator.savesNothing = settings.values.savesNothing
    collectMenuItem?.state = OrbitWorkspace.shared.collector.isOn ? .on : .off
    guard let screen = screenUnderPointer else { return }
    hoverMenuItem?.state = settings.hoverEnabled(hasNotch: screen.safeAreaInsets.top > 0) ? .on : .off
  }

  /// The menu enables its own items, so setting `isEnabled` on a clear command would not last.
  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    !clearMenuItems.contains(item) || canClear
  }

  private var canClear: Bool {
    guard let clearDispatcher else { return false }
    return !clearDispatcher.isClearing && !isConfirmingClear
  }

  @objc private func deleteLastHourMenuAction() { runClear(.deleteLastHour) }
  @objc private func clearHistoryMenuAction() { runClear(.clearHistory) }
  @objc private func clearAllMenuAction() { runClear(.clearAll) }

  private func runClear(_ command: ClearCommand) {
    guard canClear else { return }
    isConfirmingClear = true
    defer { isConfirmingClear = false }
    clearDispatcher?.run(command)
  }

  private func confirmClear(_ confirmation: ClearCommand.Confirmation) -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = confirmation.title
    alert.informativeText = confirmation.message
    if let left = clipsLeftByClear {
      alert.messageText = "\(confirmation.confirmButtonTitle) Did Not Finish"
      alert.informativeText = "Not every clip was deleted. "
        + (left == 1 ? "1 clip is left. " : "\(left) clips are left. ") + confirmation.message
    }
    let confirmButton = alert.addButton(withTitle: confirmation.confirmButtonTitle)
    confirmButton.hasDestructiveAction = true
    confirmButton.keyEquivalent = ""
    let cancelButton = alert.addButton(withTitle: clipsLeftByClear == nil ? confirmation.cancelButtonTitle : "Keep")
    cancelButton.keyEquivalent = "\u{1b}"
    alert.window.preventsApplicationTerminationWhenModal = false // or Quit would wait for an answer
    // Quit ends the question, and that is No, also for a button pressed while Soltro is already quitting.
    let confirmed = environment.runClearAlert(alert) == .alertFirstButtonReturn && !isTerminating
    if confirmed { userDeletes.flushStaged() }
    return confirmed
  }

  /// Set while the question about a clear that didn't finish is open.
  private var clipsLeftByClear: Int?

  /// After a crash during a clear on a full disk. A yes is an ordinary clear, which also ends the note.
  private func offerToFinishClear() {
    guard let store, let (command, left) = try? store.unfinishedClear() else { return }
    guard left > 0 else { return store.forgetUnfinishedClear() } // or it would ask about clips that are copied later
    clipsLeftByClear = left
    defer { clipsLeftByClear = nil }
    if case .cancelled? = clearDispatcher?.run(command), !isTerminating { store.forgetUnfinishedClear() }
  }

  /// Runs on both success and failure of a confirmed clear, because `ClipStore.clear*` commits
  /// SQLite row deletes before sweeping blobs and checkpointing WAL.
  private func didFinishClearAttempt(_ command: ClearCommand) {
    perfSignposts.endSearch(.cancelled)
    previewDwell?.cancel()
    preview?.close()
    cancelWaitingPaste()
    searchSelectionAfterPinAction = nil
    pinsTask?.cancel()
    pinsTask = nil
    pinsSnapshot = nil
    pinsCacheValid = false
    chosePanel = false
    historyApplied = false
    textList?.releaseWindow()
    imageGrid?.clearAfterHistoryReset()
    if let store { OrbitWorkspace.shared.reconcile(store) }
    libraryWindow.invalidateAfterDestructiveAttemptIfOpen()
    if isOpen {
      refreshPins()
      if search?.query.isEmpty == false { search?.refresh() }
    }
  }

  private func reportClearError(_ command: ClearCommand, errorType: String) {
    log.error("clear failed: \(command.rawValue, privacy: .public), \(errorType, privacy: .public)")
    guard !isTerminating else { return }
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = command.failureTitle
    alert.informativeText = "Soltro could not finish clearing clipboard storage (\(errorType))."
    alert.addButton(withTitle: "OK")
    alert.window.preventsApplicationTerminationWhenModal = false // or Quit would wait for an answer
    _ = environment.runClearAlert(alert)
  }

  private func rememberQuitDeletionFailure(_ failure: StorageFailure) {
    // A later genuine failure keeps its own category even if the clear's rewrite is retried.
    quitClearRewriteFailure = nil
    log.error("quit deletion failed: \(failure.rawValue, privacy: .public)")
    if !settings.recordQuitDeletionFailure(failure) {
      log.error("could not persist quit deletion failure notice")
    }
  }

  private func showQuitDeletionFailureIfNeeded() {
    guard let failure = settings.quitDeletionFailure else { return }
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "History Cleanup Did Not Finish"
    alert.informativeText = "Soltro could not finish clearing history while quitting: \(failure.reason). Some history or clipboard storage may remain."
    alert.addButton(withTitle: "OK")
    alert.window.preventsApplicationTerminationWhenModal = false // or Quit would wait for an answer
    _ = environment.runClearAlert(alert)
    settings.clearQuitDeletionFailure()
  }

  /// Waits for an open store: only that one knows whether the clips are gone. A clear, or a copy that was
  /// still saved, can have settled it before Orbit quit.
  private func showQuitUndoFailureIfNeeded() {
    guard let store, let failure = settings.quitUndoFailure else { return }
    let count = store.deletedAtLaunch
    if count > 0 {
      let alert = NSAlert()
      alert.alertStyle = .warning
      alert.messageText = "Undo Did Not Work"
      alert.informativeText = "Soltro could not undo a delete before it quit: \(failure.reason). "
        + (count == 1 ? "The clip is deleted for good." : "The \(count) clips are deleted for good.")
      alert.addButton(withTitle: "OK")
      alert.window.preventsApplicationTerminationWhenModal = false // or Quit would wait for an answer
      _ = environment.runClearAlert(alert)
    }
    settings.quitUndoFailure = nil
  }

  @objc private func showAbout() {
    AboutPanel.show()
    NSApp.activate(ignoringOtherApps: true)
  }

  @objc private func toggleHover() {
    guard leftPanel != nil, let screen = screenUnderPointer else { return }
    let hasNotch = screen.safeAreaInsets.top > 0
    settings.toggleHover(hasNotch: hasNotch)
  }

  private func updateHoverPreference() {
    guard leftPanel != nil else { return }
    if panelMode == .hover || workspaceNotch.isShowingTool { dismissWorkspace() }
    rebuildHoverWindows()
  }

  func applicationDidChangeScreenParameters(_ notification: Notification) {
    if waitsForScreen, screenUnderPointer != nil { openHistory(); return }
    guard leftPanel != nil else { return }
    dropToNotch?.cancel()
    accessibilityHint.dismiss()
    dismissWorkspace()
    rebuildHoverWindows()
  }

  /// Panels never stay open across a Space switch (they belong to the Space they opened on,
  /// and a hover session there can't see the pointer any more). Always-on windows that the
  /// window server pinned to one Space are rebuilt so the notch keeps working everywhere.
  @objc private func activeSpaceDidChange() {
    guard leftPanel != nil else { return }
    dismissWorkspace()
    if hoverWindows.contains(where: { $0.isVisible && !$0.isOnActiveSpace }) {
      log.notice("hover window was off the active Space; rebuilding")
      rebuildHoverWindows()
    }
    captureControls?.repairSpaces()
  }

  func makeHoverWindow(in geometry: NotchGeometry) -> OrbitPanel {
    let window = OrbitPanel.trackingWindow(frame: geometry.notchRect)
    (window.contentView as? HoverTrackingView)?.onBoundary = { [weak self] point, entered in
      guard let self else { return }
      if dropToNotch?.isDragActive == true { return }
      hover.pointerCrossedBoundary(at: point)
      let target = AgentDashboardRest.region(geometry.notchRect, chips: workspaceNotch.rest.current)
      guard entered, !isOpen, !workspaceNotch.isShowingTool, target.contains(point) else { return }
      hover.enterNotch(target) { [weak self] in
        guard let self, !isOpen, !workspaceNotch.isShowingTool, dropToNotch?.isDragActive != true else { return }
        // What runs or asks for attention never decides this. A bench launch measures Clipboard.
        let saved = OrbitWorkspace.shared.lastSection
        let section: WorkspaceNotch.Destination =
          environment.isBenchLaunch() ? .clipboard
          : (saved == .system && !OrbitWorkspace.shared.showsSystemPage ? .home : saved)
        if section == .clipboard {
          openOnHover(in: geometry)
        } else {
          route(section, from: geometry, explicit: false)
        }
      }
    }
    return window
  }

  private func rebuildHoverWindows() {
    stopHoverTracking()
    hoverWindows.forEach { $0.orderOut(nil) }
    hoverWindows = NSScreen.screens.compactMap { screen in
      guard settings.hoverEnabled(hasNotch: screen.safeAreaInsets.top > 0) else { return nil }
      let geometry = historyGeometry(NotchGeometry(screen: screen))
      let window = makeHoverWindow(in: geometry)
      window.orderFrontRegardless()
      return window
    }
    refreshActivityIndicators()
  }

  private func openOnHover(in geometry: NotchGeometry) {
    guard dropToNotch?.isDragActive != true else { return }
    let interval = perfSignposts.beginHoverOpen()
    hover.beginHover(in: geometry)
    // The panels hang flush under the notch, so the notch window and the two panels'
    // own tracking views cover the whole hover union.
    open(.hover, in: geometry, hoverInterval: interval)
  }

  private func stopHoverTracking() {
    hover.stop()
  }
}

private struct OSSignpostPerformanceSink: PerformanceSignpostSink {
  let signposter: OSSignposter

  func begin(_ name: PerformanceSignposts.IntervalName) -> OSSignpostIntervalState {
    let id = signposter.makeSignpostID()
    switch name {
    case .hotkeyPanelsVisible: return signposter.beginInterval("HotkeyPanelsVisible", id: id)
    case .hoverPanelsVisible: return signposter.beginInterval("HoverPanelsVisible", id: id)
    case .searchResultsShown: return signposter.beginInterval("SearchResultsShown", id: id)
    case .pastePosted: return signposter.beginInterval("PastePosted", id: id)
    }
  }

  func end(_ name: PerformanceSignposts.IntervalName, _ token: OSSignpostIntervalState, message: String?) {
    switch (name, message) {
    case (.hotkeyPanelsVisible, nil):
      signposter.endInterval("HotkeyPanelsVisible", token)
    case (.hotkeyPanelsVisible, let msg?):
      signposter.endInterval("HotkeyPanelsVisible", token, "\(msg, privacy: .public)")
    case (.hoverPanelsVisible, nil):
      signposter.endInterval("HoverPanelsVisible", token)
    case (.hoverPanelsVisible, let msg?):
      signposter.endInterval("HoverPanelsVisible", token, "\(msg, privacy: .public)")
    case (.searchResultsShown, nil):
      signposter.endInterval("SearchResultsShown", token)
    case (.searchResultsShown, let msg?):
      signposter.endInterval("SearchResultsShown", token, "\(msg, privacy: .public)")
    case (.pastePosted, nil):
      signposter.endInterval("PastePosted", token)
    case (.pastePosted, let msg?):
      signposter.endInterval("PastePosted", token, "\(msg, privacy: .public)")
    }
  }
}
