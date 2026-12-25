import Foundation

/// Menu-bar destructive clear commands and their explicit confirmation prompts
/// (SPEC story 66, A024, issue 119).
public enum ClearCommand: String, CaseIterable, Equatable, Sendable {
  /// Removes unpinned history while keeping pinned items (`ClipStore.clearHistory()`).
  case clearHistory
  /// Removes all history including pinned items (`ClipStore.clearAll()`).
  case clearAll
  /// Removes unpinned items last copied in the hour before the confirmation
  /// (`ClipStore.deleteLastHour(endingAt:)`).
  case deleteLastHour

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
    case .deleteLastHour: "Delete Last Hour…"
    }
  }

  public var failureTitle: String {
    switch self {
    case .clearHistory: "Could Not Clear History"
    case .clearAll: "Could Not Clear All History"
    case .deleteLastHour: "Could Not Delete Last Hour"
    }
  }

  public var confirmation: Confirmation {
    switch self {
    case .clearHistory:
      Confirmation(
        command: .clearHistory,
        title: "Clear History?",
        message: "Deletes every unpinned clip, also those on shelves and in the queue. Pinned clips are kept.",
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
    case .deleteLastHour:
      Confirmation(
        command: .deleteLastHour,
        title: "Delete Last Hour?",
        message: "This permanently deletes unpinned items last copied in the past hour. Older items copied again in that hour are deleted entirely. Pinned items stay.",
        confirmButtonTitle: "Delete Last Hour",
        cancelButtonTitle: "Cancel",
        preservesPins: true
      )
    }
  }
}

/// Production dispatch seam for confirmed menu-bar Clear History, Clear All and Delete Last
/// Hour actions (SPEC story 66, A024, issue 119).
///
/// Guarantees:
/// - Runs confirmation synchronously on the caller's thread (main thread in the app);
///   cancelling leaves pinned and unpinned history intact and triggers no storage or UI work.
/// - Runs confirmed storage clearing off the main thread on a dedicated serial queue,
///   routing `.clearHistory` to `ClipStore.clearHistory()` and `.clearAll` to
///   `ClipStore.clearAll()` (using ClipCore's existing blob cleanup and WAL checkpointing).
/// - Fixes the hour for `.deleteLastHour` once, when the user confirms. Time spent in the
///   prompt or waiting on the queue doesn't move it. The other commands never read the clock.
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

  private let store: ClipStore
  private let workQueue: DispatchQueue
  private let deliver: @Sendable (@escaping @Sendable () -> Void) -> Void
  private let confirm: (ClearCommand.Confirmation) -> Bool
  private let clearHistoryAction: (@Sendable () throws -> Void)?
  private let clearAllAction: (@Sendable () throws -> Void)?
  private let now: @Sendable () -> Date
  private let deleteLastHourAction: (@Sendable (Date) throws -> Void)?
  private let deleteBatchSize: Int
  private let mergePagesPerStep: Int
  private let onRefresh: @Sendable (ClearCommand) -> Void
  private let onError: @Sendable (ClearCommand, String) -> Void
  private let onFailureCategory: @Sendable (StorageFailure) -> Void
  private let onCompleted: @Sendable (Outcome) -> Void

  private let lock = NSLock()
  private var inFlightCount = 0
  private var activeWorkChunks = 0
  private var workDrainWaiters: [CheckedContinuation<Void, Never>] = []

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
    onFailureCategory: @escaping @Sendable (StorageFailure) -> Void = { _ in },
    onCompleted: @escaping @Sendable (Outcome) -> Void = { _ in },
    clearHistory: (@Sendable () throws -> Void)? = nil,
    clearAll: (@Sendable () throws -> Void)? = nil,
    now: @escaping @Sendable () -> Date = { Date() },
    deleteLastHour: (@Sendable (Date) throws -> Void)? = nil,
    deleteBatchSize: Int = ClipStore.defaultClearDeleteBatchSize,
    mergePagesPerStep: Int = ClipStore.defaultSearchRebuildPages
  ) {
    self.store = store
    self.workQueue = workQueue
    self.deliver = deliver
    self.confirm = confirm
    self.onRefresh = onRefresh
    self.onError = onError
    self.onFailureCategory = onFailureCategory
    self.onCompleted = onCompleted
    self.clearHistoryAction = clearHistory
    self.clearAllAction = clearAll
    self.now = now
    self.deleteLastHourAction = deleteLastHour
    self.deleteBatchSize = max(1, deleteBatchSize)
    self.mergePagesPerStep = max(1, mergePagesPerStep)
  }

  /// Shows confirmation synchronously on the caller's thread; if confirmed, runs storage
  /// clearing off-main on `workQueue` (chunked when using `ClipStore` directly so concurrent
  /// clipboard captures interleave within B9) and delivers `onRefresh`, optional `onError`,
  /// and `onCompleted` on `deliver`.
  @discardableResult
  public func run(_ command: ClearCommand) -> DispatchResult {
    guard confirm(command.confirmation) else {
      return .cancelled(command)
    }
    lock.withLock {
      inFlightCount += 1
      activeWorkChunks += 1
    }
    let customAction: (@Sendable () throws -> Void)?
    let hourEnding: Date?
    switch command {
    case .clearHistory:
      customAction = clearHistoryAction
      hourEnding = nil
    case .clearAll:
      customAction = clearAllAction
      hourEnding = nil
    case .deleteLastHour:
      // Read here, not on the queue: an earlier clear can hold the queue for a while.
      let instant = now()
      hourEnding = instant
      if let action = deleteLastHourAction {
        customAction = { try action(instant) }
      } else {
        customAction = nil
      }
    }
    if let customAction {
      // The user is waiting, and the app's queue is `.utility` for background captures.
      workQueue.async(qos: .userInitiated, flags: .enforceQoS) { [weak self] in
        let offMain = !Thread.isMainThread
        let outcome: Outcome
        let failure: StorageFailure?
        do {
          try customAction()
          failure = nil
          outcome = .cleared(command: command, ranOffMainThread: offMain)
        } catch {
          failure = StorageFailure(error)
          outcome = .failed(
            command: command,
            errorType: String(describing: type(of: error)),
            ranOffMainThread: offMain
          )
        }
        self?.finish(command: command, outcome: outcome, failure: failure)
      }
      return .started(command)
    }

    let initialState = store.makeClearBatch(
      preservingPins: command != .clearAll,
      hourEnding: hourEnding
    )
    workQueue.async(qos: .userInitiated, flags: .enforceQoS) { [weak self] in
      self?.runChunk(command: command, state: initialState)
    }
    return .started(command)
  }

  private func runChunk(command: ClearCommand, state: ClipStore.ClearBatchState) {
    let offMain = !Thread.isMainThread
    var mutableState = state
    do {
      let moreWork = try store.stepClear(
        &mutableState,
        deleteBatchSize: deleteBatchSize,
        mergePagesPerStep: mergePagesPerStep
      )
      if moreWork {
        let nextState = mutableState
        workQueue.async(qos: .utility) { [weak self] in
          self?.runChunk(command: command, state: nextState)
        }
        return
      }
      finish(
        command: command,
        outcome: .cleared(command: command, ranOffMainThread: offMain),
        failure: nil
      )
    } catch {
      let failure = StorageFailure(error)
      finish(
        command: command,
        outcome: .failed(
          command: command,
          errorType: String(describing: type(of: error)),
          ranOffMainThread: offMain
        ),
        failure: failure
      )
    }
  }

  private func finish(command: ClearCommand, outcome: Outcome, failure: StorageFailure?) {
    // Enqueue the delivery callback BEFORE releasing workDrainWaiters so `drain()`'s own
    // `deliver` barrier always runs after this callback (even when `deliver` is suspended).
    deliver { [weak self] in
      guard let self else { return }
      self.lock.withLock { self.inFlightCount = max(0, self.inFlightCount - 1) }
      // Refresh visible views on BOTH success and error so rows committed before a
      // blob-sweep or WAL-checkpoint failure cannot remain visible or selectable.
      self.onRefresh(command)
      if case .failed(let failedCommand, let errorType, _) = outcome {
        if let failure { self.onFailureCategory(failure) }
        self.onError(failedCommand, errorType)
      }
      self.onCompleted(outcome)
    }
    let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
      activeWorkChunks = max(0, activeWorkChunks - 1)
      guard activeWorkChunks == 0 else { return [] }
      let ready = workDrainWaiters
      workDrainWaiters.removeAll()
      return ready
    }
    for waiter in waiters { waiter.resume() }
  }

  /// Waits for any queued off-main clear operations (including all incremental chunks) and
  /// their delivery callbacks to finish.
  public func drain() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let done = lock.withLock { () -> Bool in
        if activeWorkChunks == 0 { return true }
        workDrainWaiters.append(continuation)
        return false
      }
      if done { continuation.resume() }
    }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      workQueue.async { continuation.resume() }
    }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      deliver { continuation.resume() }
    }
  }
}
