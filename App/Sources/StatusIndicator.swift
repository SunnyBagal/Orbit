import AppKit
import ClipCore

/// Something wrong with saving history, shown by the status item and the top of its menu.
enum StatusProblem: Equatable {
  /// History didn't open, so nothing is captured.
  case historyUnavailable(StorageFailure)

  var menuTitle: String {
    switch self {
    case .historyUnavailable: "History unavailable. Orbit isn’t saving copies."
    }
  }

  fileprivate var symbolName: String {
    switch self {
    case .historyUnavailable: "exclamationmark.triangle"
    }
  }

  fileprivate var label: String {
    switch self {
    case .historyUnavailable: "Orbit (History Unavailable)"
    }
  }
}

/// The only place that decides how the status item looks, so paused and problem states can't
/// overwrite each other. Also owns the menu lines that say what is wrong.
@MainActor
final class StatusIndicator: NSObject {
  var isPaused = false { didSet { if isPaused != oldValue { update() } } }
  var problem: StatusProblem? { didSet { if problem != oldValue { update() } } }

  private(set) var image: NSImage?
  private(set) var toolTip = "Orbit"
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
    update()
  }

  /// Puts the problem lines first in `menu`. They stay hidden until there is a problem.
  func insertMenuItems(into menu: NSMenu) {
    for (index, item) in [problemLine, tryAgainItem, separator].enumerated() { menu.insertItem(item, at: index) }
  }

  private func update() {
    let symbol: String?
    let label: String
    switch problem {
    case .historyUnavailable?:
      symbol = problem?.symbolName
      label = problem?.label ?? "Orbit"
    case nil:
      symbol = isPaused ? "pause.circle" : nil
      label = isPaused ? "Orbit (Paused)" : "Orbit"
    }
    image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: label) }
      ?? BrandIcons.menuBar(accessibilityDescription: label)
      ?? NSImage(systemSymbolName: "circle.dotted", accessibilityDescription: label)
    toolTip = problem?.menuTitle ?? (isPaused ? "Orbit — Capture Paused" : "Orbit")
    statusItem?.button?.image = image
    statusItem?.button?.toolTip = toolTip

    problemLine.title = problem?.menuTitle ?? ""
    problemLine.isHidden = problem == nil
    separator.isHidden = problem == nil
    if case .historyUnavailable? = problem { tryAgainItem.isHidden = false } else { tryAgainItem.isHidden = true }
  }

  @objc private func tryAgain() { onTryAgain() }
}

/// Explains why history isn't open, when the user asks for it.
struct HistoryUnavailableAlert: Equatable {
  let title = "Orbit can’t open its history"
  let message: String

  init(_ failure: StorageFailure) {
    let cause = switch failure {
    case .diskFull: "The disk is full. Free up some space, then try again."
    case .noPermission: "Orbit doesn’t have permission to use its history folder."
    case .other: "The history couldn’t be opened because of an unexpected error."
    }
    message = cause + "\n\nOrbit isn’t saving copies until this is fixed. It hasn’t removed or replaced your history."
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
    NSApp.activate()
    return alert.runModal() == .alertFirstButtonReturn
  }
}
