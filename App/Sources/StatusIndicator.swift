import AppKit
import ClipCore

/// Something wrong with saving history, shown by the status item and the top of its menu.
enum StatusProblem: Equatable {
  /// History didn't open, so nothing is captured.
  case historyUnavailable(StorageFailure)
  /// The last copy or drop was lost. Cleared by the next one that is saved.
  case notSaved(Source, StorageFailure)

  enum Source: String { case copy, drop }

  var menuTitle: String {
    switch self {
    case .historyUnavailable: "History unavailable. Soltro isn’t saving copies."
    case .notSaved(let source, let failure): "Last \(source.rawValue) wasn’t saved: \(failure.reason)"
    }
  }

  fileprivate var symbolName: String {
    switch self {
    case .historyUnavailable: "exclamationmark.triangle"
    case .notSaved: "exclamationmark.circle"
    }
  }

  fileprivate var label: String {
    switch self {
    case .historyUnavailable: "Soltro (History Unavailable)"
    case .notSaved(let source, _): "Soltro (Last \(source.rawValue.capitalized) Not Saved)"
    }
  }
}

/// The only place that decides how the status item looks, so paused and problem states can't
/// overwrite each other. Also owns the menu lines that say what is wrong.
@MainActor
final class StatusIndicator: NSObject {
  var isPaused = false { didSet { if isPaused != oldValue { update() } } }
  var problem: StatusProblem? { didSet { if problem != oldValue { update() } } }

  /// How many clips ⌘V still pastes from the queue: a number beside the icon, and a line that stops it.
  var queueLeft = 0 { didSet { if queueLeft != oldValue { update() } } }
  /// How many clips the queue holds while Collect fills it, nil while that is off. Never beside `queueLeft`.
  var collected: Int? { didSet { if collected != oldValue { update() } } }
  var stopQueue: (() -> Void)?
  private let queueItem = NSMenuItem(title: "", action: #selector(stopPasting), keyEquivalent: "")

  /// Saved settings couldn't be read. The menu says so, and the line opens the limits.
  var limitsOnHold = false { didSet { limitsItem.isHidden = !limitsOnHold } }
  var showLimits: (() -> Void)?
  private let limitsItem = NSMenuItem(title: "Saved settings couldn’t be read. Check your limits and app list.", action: #selector(openLimits), keyEquivalent: "")

  /// "Only these apps" is on without an app. The menu says so, and the line opens where to change it.
  var savesNothing = false { didSet { nothingSavedItem.isHidden = !savesNothing } }
  var showAllowedApps: (() -> Void)?
  private let nothingSavedItem = NSMenuItem(title: "Saving nothing: no app is allowed", action: #selector(openAllowedApps), keyEquivalent: "")

  private(set) var image: NSImage?
  private(set) var toolTip = "Soltro"
  private weak var statusItem: NSStatusItem?
  private let onTryAgain: () -> Void
  private let problemLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
  private let tryAgainItem = NSMenuItem(title: "Try Again", action: #selector(tryAgain), keyEquivalent: "")
  private let separator = NSMenuItem.separator()

  init(statusItem: NSStatusItem?, onTryAgain: @escaping () -> Void) {
    self.statusItem = statusItem
    self.onTryAgain = onTryAgain
    super.init()
    problemLine.isEnabled = false
    tryAgainItem.target = self
    queueItem.target = self
    limitsItem.target = self
    limitsItem.isHidden = true
    nothingSavedItem.target = self
    nothingSavedItem.isHidden = true
    NotificationCenter.default.addObserver(self, selector: #selector(update), name: LogoColour.didChange, object: nil)
    update()
  }

  /// Puts the problem lines first in `menu`. They stay hidden until there is a problem.
  func insertMenuItems(into menu: NSMenu) {
    for (index, item) in [problemLine, tryAgainItem, separator, limitsItem, nothingSavedItem, queueItem].enumerated() { menu.insertItem(item, at: index) }
  }

  @objc private func update() {
    let symbol: String?
    let label: String
    let tip: String
    switch problem {
    // Paused keeps its own symbol after a failed save: it says what Orbit is doing now. The menu
    // still has the line about the save.
    case .notSaved? where isPaused, nil where isPaused:
      (symbol, label, tip) = ("pause.circle", "Soltro (Paused)", "Soltro — Capture Paused")
    case let problem?:
      (symbol, label, tip) = (problem.symbolName, problem.label, problem.menuTitle)
    case nil:
      (symbol, label, tip) = (nil, "Soltro", "Soltro")
    }
    image = symbol.flatMap { BrandIcons.menuBar(symbol: $0, accessibilityDescription: label) }
      ?? BrandIcons.menuBar(accessibilityDescription: label)
      ?? NSImage(systemSymbolName: "circle.dotted", accessibilityDescription: label)
    toolTip = collected.map { tip + " — Collect is on, \(QueueCollector.clips($0)) in the queue" }
      ?? (queueLeft == 0 ? tip : tip + " — ⌘V pastes the queue, \(queueLeft) left")
    let count = collected.map { " +\($0)" } ?? (queueLeft == 0 ? "" : " \(queueLeft)")
    statusItem?.button?.image = image
    statusItem?.button?.imagePosition = count.isEmpty ? .imageOnly : .imageLeading
    statusItem?.button?.title = count
    queueItem.title = "Stop Pasting Queue with ⌘V (\(queueLeft) Left)"
    queueItem.isHidden = queueLeft == 0
    statusItem?.button?.toolTip = toolTip

    problemLine.title = problem?.menuTitle ?? ""
    problemLine.isHidden = problem == nil
    separator.isHidden = problem == nil
    if case .historyUnavailable? = problem { tryAgainItem.isHidden = false } else { tryAgainItem.isHidden = true }
  }

  @objc private func tryAgain() { onTryAgain() }
  @objc private func stopPasting() { stopQueue?() }
  @objc private func openLimits() { showLimits?() }
  @objc private func openAllowedApps() { showAllowedApps?() }
}

/// Explains why history isn't open, when the user asks for it.
struct HistoryUnavailableAlert: Equatable {
  let title = "Soltro can’t open its history"
  let message: String

  init(_ failure: StorageFailure) {
    let cause = switch failure {
    case .diskFull: "The disk is full. Free up some space, then try again."
    case .noPermission: "Soltro doesn’t have permission to use its history folder."
    case .other: "The history couldn’t be opened because of an unexpected error."
    }
    message = cause + "\n\nSoltro isn’t saving copies until this is fixed. It hasn’t removed or replaced your history."
  }

  /// Returns true for Try Again.
  @MainActor
  func run() -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = title
    alert.informativeText = message
    alert.addButton(withTitle: "Try Again")
    alert.addButton(withTitle: "Close").keyEquivalent = "\u{1b}"
    alert.window.preventsApplicationTerminationWhenModal = false // or Quit would wait for an answer
    NSApp.activate()
    return alert.runModal() == .alertFirstButtonReturn
  }
}
