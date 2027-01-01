import Foundation

/// Tries again to empty the database's log while it can still hold the text of removed clips.
///
/// Another connection that reads, or a full disk, can keep a removal from emptying the log. The next
/// removal or saved copy tries again, but an idle Orbit has neither, and nothing reports that the
/// reader is gone.
///
/// - Only a try that failed starts a wait. All failures share one wait, and one try follows it on `queue`.
/// - Each failed try doubles the wait, from 5 seconds to 10 minutes. So a short read costs seconds. A
///   connection that never lets go costs 7 tries in the first 11 minutes and 6 an hour after that.
/// - Ten minutes limit the wait between two tries, not the time until the text is gone. Once the connection
///   lets go, the next try still has to get its turn on `queue`, and it can fail again. Time asleep doesn't count.
/// - Nothing is held during a wait. A try on a full disk borrows the reserve for that try only.
public final class LogEmptier: @unchecked Sendable {
  static let shortestWait: TimeInterval = 5, longestWait: TimeInterval = 600

  private let store: ClipStore
  private let queue: DispatchQueue
  private let schedule: SearchIndexRebuilder.Schedule
  private let lock = NSLock()
  private var wait = LogEmptier.shortestWait
  private var isWaiting = false
  private var isStopped = false

  public init(store: ClipStore, queue: DispatchQueue, schedule: SearchIndexRebuilder.Schedule? = nil) {
    self.store = store
    self.queue = queue
    self.schedule = schedule ?? { delay, work in
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: work)
    }
    store.setLogKeptHandler { [weak self] in self?.logKept() }
  }

  /// For quit: no try starts after this. The next launch empties a log that is left.
  public func stop() { lock.withLock { isStopped = true } }

  /// After each failed try, also one of its own.
  private func logKept() {
    let delay: TimeInterval? = lock.withLock {
      guard !isWaiting, !isStopped else { return nil }
      isWaiting = true
      defer { wait = min(wait * 2, Self.longestWait) }
      return wait
    }
    guard let delay else { return }
    schedule(delay) { [weak self] in
      guard let self else { return }
      self.queue.async(qos: .utility) { [weak self] in self?.tryAgain() }
    }
  }

  private func tryAgain() {
    let isStopped = lock.withLock {
      isWaiting = false
      return self.isStopped
    }
    // A failure comes back through `logKept`, which starts the next wait.
    guard !isStopped, store.checkpointAfterRemoval(required: false) else { return }
    lock.withLock { if !isWaiting { wait = Self.shortestWait } }
  }
}
