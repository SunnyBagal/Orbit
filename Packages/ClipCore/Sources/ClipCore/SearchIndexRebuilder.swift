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
  private let schedule: Schedule
  private let onError: @Sendable (String) -> Void
  private let lock = NSLock()
  private var generation = 0
  private var pending = false

  public init(
    store: ClipStore,
    queue: DispatchQueue,
    delay: TimeInterval = 2,
    schedule: Schedule? = nil,
    onError: @escaping @Sendable (String) -> Void = { _ in }
  ) {
    self.store = store
    self.queue = queue
    self.delay = delay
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
        guard let self, self.lock.withLock({ self.generation == current }) else { return }
        self.run()
      }
    }
  }

  /// Call once after the store opens: runs a rewrite a quit or crash left pending, off the
  /// caller's thread. Does nothing if the flag is clear. A quit before this check runs leaves
  /// the flag for the next launch.
  public func launch() {
    queue.async(qos: .userInitiated, flags: .enforceQoS) { [weak self] in self?.run() }
  }

  /// For the quit drain: cancels the wait and runs a pending rewrite on `queue`, after the
  /// work already queued there.
  public func drainForQuit() async {
    guard isPending else { return }
    lock.withLock { generation += 1 }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      queue.async(qos: .userInitiated, flags: .enforceQoS) { [weak self] in
        self?.run()
        continuation.resume()
      }
    }
  }

  private func run() {
    let started = lock.withLock { generation }
    do {
      try store.rebuildSearchIndexIfPending()
    } catch {
      // The flag stays set in the store; the next launch retries.
      onError(String(describing: type(of: error)))
    }
    // A delete that came in meanwhile has its own wait running.
    lock.withLock { if generation == started { pending = false } }
  }
}
