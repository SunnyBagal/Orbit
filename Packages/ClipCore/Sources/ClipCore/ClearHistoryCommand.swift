import Foundation

/// Menu-bar destructive clear commands and their explicit confirmation prompts
/// (SPEC story 66, A024, issue 119).
public enum ClearCommand: String, CaseIterable, Equatable, Sendable {
  /// Removes unpinned history while keeping pinned items (`ClipStore.clearHistory()`).
  case clearHistory
  /// Removes all history including pinned items (`ClipStore.clearAll()`).
  case clearAll

  public struct Confirmation: Equatable, Sendable {
    public let command: ClearCommand
    public let title: String
    public let message: String
    public let confirmButtonTitle: String
    public let cancelButtonTitle: String
    public let preservesPins: Bool

    public init(
      command: ClearCommand,
      title: String,
      message: String,
      confirmButtonTitle: String,
      cancelButtonTitle: String,
      preservesPins: Bool
    ) {
      self.command = command
      self.title = title
      self.message = message
      self.confirmButtonTitle = confirmButtonTitle
      self.cancelButtonTitle = cancelButtonTitle
      self.preservesPins = preservesPins
    }
  }

  public var menuTitle: String {
    switch self {
    case .clearHistory: "Clear History…"
    case .clearAll: "Clear All…"
    }
  }

  public var failureTitle: String {
    switch self {
    case .clearHistory: "Could Not Clear History"
    case .clearAll: "Could Not Clear All History"
    }
  }

  public var confirmation: Confirmation {
    switch self {
    case .clearHistory:
      Confirmation(
        command: .clearHistory,
        title: "Clear History?",
        message: "This removes all unpinned clipboard history. Pinned items will be kept.",
        confirmButtonTitle: "Clear History",
        cancelButtonTitle: "Cancel",
        preservesPins: true
      )
    case .clearAll:
      Confirmation(
        command: .clearAll,
        title: "Clear All History and Pins?",
        message: "This removes all clipboard history, including pinned items. This cannot be undone.",
        confirmButtonTitle: "Clear All",
        cancelButtonTitle: "Cancel",
        preservesPins: false
      )
    }
  }
}

/// Production dispatch seam for confirmed menu-bar Clear History and Clear All actions
/// (SPEC story 66, A024, issue 119).
///
/// Guarantees:
/// - Runs confirmation synchronously on the caller's thread (main thread in the app);
///   cancelling leaves pinned and unpinned history intact and triggers no storage or UI work.
/// - Runs confirmed storage clearing off the main thread on a dedicated serial queue,
///   routing `.clearHistory` to `ClipStore.clearHistory()` and `.clearAll` to
///   `ClipStore.clearAll()` (using ClipCore's existing blob cleanup and WAL checkpointing).
/// - Always invokes `onRefresh` on `deliver` after a confirmed attempt — even when clearing
///   throws — because `ClipStore.clear*` commits SQLite row deletes before sweeping blobs
///   and checkpointing WAL, so visible views must reload rather than keep deleted rows selectable.
/// - Reports errors using only the command and error type (never clipboard content).
public final class ClearHistoryDispatcher: @unchecked Sendable {
  public enum DispatchResult: Equatable, Sendable {
    case cancelled(ClearCommand)
    case started(ClearCommand)
  }

  public enum Outcome: Equatable, Sendable {
    case cleared(command: ClearCommand, ranOffMainThread: Bool)
    case failed(command: ClearCommand, errorType: String, ranOffMainThread: Bool)
  }

  private let workQueue: DispatchQueue
  private let deliver: @Sendable (@escaping @Sendable () -> Void) -> Void
  private let confirm: (ClearCommand.Confirmation) -> Bool
  private let clearHistoryAction: @Sendable () throws -> Void
  private let clearAllAction: @Sendable () throws -> Void
  private let onRefresh: @Sendable (ClearCommand) -> Void
  private let onError: @Sendable (ClearCommand, String) -> Void
  private let onCompleted: @Sendable (Outcome) -> Void

  private let lock = NSLock()
  private var inFlightCount = 0

  public var isClearing: Bool {
    lock.withLock { inFlightCount > 0 }
  }

  public init(
    store: ClipStore,
    workQueue: DispatchQueue = DispatchQueue(label: "com.sunnybagal.orbit.clear", qos: .userInitiated),
    deliver: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
    confirm: @escaping (ClearCommand.Confirmation) -> Bool,
    onRefresh: @escaping @Sendable (ClearCommand) -> Void = { _ in },
    onError: @escaping @Sendable (ClearCommand, String) -> Void = { _, _ in },
    onCompleted: @escaping @Sendable (Outcome) -> Void = { _ in },
    clearHistory: (@Sendable () throws -> Void)? = nil,
    clearAll: (@Sendable () throws -> Void)? = nil
  ) {
    self.workQueue = workQueue
    self.deliver = deliver
    self.confirm = confirm
    self.onRefresh = onRefresh
    self.onError = onError
    self.onCompleted = onCompleted
    self.clearHistoryAction = clearHistory ?? { try store.clearHistory() }
    self.clearAllAction = clearAll ?? { try store.clearAll() }
  }

  /// Shows confirmation synchronously on the caller's thread; if confirmed, runs storage
  /// clearing off-main on `workQueue` and delivers `onRefresh`, optional `onError`, and
  /// `onCompleted` on `deliver`.
  @discardableResult
  public func run(_ command: ClearCommand) -> DispatchResult {
    guard confirm(command.confirmation) else {
      return .cancelled(command)
    }
    lock.withLock { inFlightCount += 1 }
    let action: @Sendable () throws -> Void = switch command {
    case .clearHistory: clearHistoryAction
    case .clearAll: clearAllAction
    }
    workQueue.async { [weak self] in
      let offMain = !Thread.isMainThread
      let outcome: Outcome
      do {
        try action()
        outcome = .cleared(command: command, ranOffMainThread: offMain)
      } catch {
        outcome = .failed(
          command: command,
          errorType: String(describing: type(of: error)),
          ranOffMainThread: offMain
        )
      }
      self?.deliver { [weak self] in
        guard let self else { return }
        self.lock.withLock { self.inFlightCount = max(0, self.inFlightCount - 1) }
        // Refresh visible views on BOTH success and error so rows committed before a
        // blob-sweep or WAL-checkpoint failure cannot remain visible or selectable.
        self.onRefresh(command)
        if case .failed(let failedCommand, let errorType, _) = outcome {
          self.onError(failedCommand, errorType)
        }
        self.onCompleted(outcome)
      }
    }
    return .started(command)
  }

  /// Waits for any queued off-main clear operations and their delivery callbacks to finish.
  public func drain() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      workQueue.async { continuation.resume() }
    }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      deliver { continuation.resume() }
    }
  }
}
