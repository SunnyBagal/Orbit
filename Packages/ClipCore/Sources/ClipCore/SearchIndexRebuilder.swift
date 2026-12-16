import Foundation

/// Batches the search index rewrite after single user deletes (owner decision 2026-12-15).
///
/// - Each committed single delete restarts a wait of `delay` (about 2 s). When the wait ends
///   with no newer delete, one rewrite runs on `queue` (the app's history writers' queue) at
///   user-initiated priority.
/// - `ClipStore.delete` persists the pending flag in the delete's own transaction, so a quit or
///   crash before the rewrite leaves it set: `launch()` runs the rewrite after the store opens,
///   and `drainForQuit()` runs it in the quit drain.
/// - Delete Last Hour and the clears rewrite at once and clear the flag, so a batch that comes
///   due afterwards finds nothing to do. Capture and retention never set the flag.
/// - A failed rewrite keeps the flag for the next launch and reports only the error's type.
public final class SearchIndexRebuilder: @unchecked Sendable {
  /// Runs `work` once after `delay` seconds. Tests pass a manual scheduler.
  public typealias Schedule = @Sendable (_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) -> Void

  private let store: ClipStore
  private let queue: DispatchQueue
  private let delay: TimeInterval
  private let pagesPerStep: Int
  private let schedule: Schedule
  private let onError: @Sendable (String) -> Void
  private let lock = NSLock()
  private var generation = 0
  private var pending = false

  public init(
    store: ClipStore,
    queue: DispatchQueue,
    delay: TimeInterval = 2,
    pagesPerStep: Int = ClipStore.defaultSearchRebuildPages,
    schedule: Schedule? = nil,
    onError: @escaping @Sendable (String) -> Void = { _ in }
  ) {
    self.store = store
    self.queue = queue
    self.delay = delay
    self.pagesPerStep = max(1, pagesPerStep)
    self.schedule = schedule ?? { delay, work in
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: work)
    }
    self.onError = onError
  }

  /// Whether a rewrite is scheduled, queued or left over from launch in this session.
  public var isPending: Bool { lock.withLock { pending } }

  /// Call after each committed single delete; restarts the wait.
  public func singleDeleteCommitted() {
    let current = lock.withLock {
      generation += 1
      pending = true
      return generation
    }
    schedule(delay) { [weak self] in
      guard let self, self.lock.withLock({ self.generation == current }) else { return }
      self.queue.async(qos: .userInitiated, flags: .enforceQoS) { [weak self] in
        self?.runStep(expectedGeneration: current)
      }
    }
  }

  /// Call once after the store opens: runs any interrupted Delete Last Hour remainder and/or
  /// search-index rewrite a quit or crash left pending, off the caller's thread, yielding between
  /// incremental chunks so captures stay responsive. Does nothing if no flags are set. A quit
  /// before this check runs leaves an FTS-only flag for the next launch, while a persisted
  /// Delete Last Hour remainder marks `isPending` immediately so quit drains it before replying.
  public func launch() {
    let hasPendingDelete = (try? store.hasPendingDeleteLastHour()) ?? false
    let current = lock.withLock {
      if hasPendingDelete { pending = true }
      return generation
    }
    queue.async(qos: .userInitiated, flags: .enforceQoS) { [weak self] in
      self?.runStep(expectedGeneration: current)
    }
  }

  /// For the quit drain: cancels any debounce wait or incremental continuation and finishes
  /// any pending Delete Last Hour remainder and search-index rewrite to completion on `queue`,
  /// after work already queued there.
  public func drainForQuit() async {
    let hasPendingDelete = (try? store.hasPendingDeleteLastHour()) ?? false
    guard isPending || hasPendingDelete else { return }
    let drainGeneration = lock.withLock {
      generation += 1
      return generation
    }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      queue.async(qos: .userInitiated, flags: .enforceQoS) { [weak self] in
        self?.runToCompletion(expectedGeneration: drainGeneration)
        continuation.resume()
      }
    }
  }

  private func runStep(expectedGeneration: Int) {
    guard lock.withLock({ generation == expectedGeneration }) else { return }
    do {
      let outcome = try store.stepSearchIndexRebuild(pages: pagesPerStep)
      switch outcome {
      case .moreWork:
        let shouldContinue = lock.withLock { () -> Bool in
          guard generation == expectedGeneration else { return false }
          pending = true
          return true
        }
        if shouldContinue {
          // Yield to the back of `queue` so clipboard captures and user deletes interleave
          // between ~15-45 ms merge chunks without waiting for the whole 100k rewrite.
          queue.async(qos: .utility) { [weak self] in
            self?.runStep(expectedGeneration: expectedGeneration)
          }
        }
      case .idle, .completed:
        lock.withLock { if generation == expectedGeneration { pending = false } }
      }
    } catch {
      // The flag stays set in the store; the next launch retries.
      onError(String(describing: type(of: error)))
      lock.withLock { if generation == expectedGeneration { pending = false } }
    }
  }

  private func runToCompletion(expectedGeneration: Int) {
    do {
      _ = try store.rebuildSearchIndexIfPending(pages: pagesPerStep)
    } catch {
      onError(String(describing: type(of: error)))
    }
    lock.withLock { if generation == expectedGeneration { pending = false } }
  }
}
