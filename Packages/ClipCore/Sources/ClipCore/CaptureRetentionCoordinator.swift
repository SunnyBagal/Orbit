import Foundation

/// Coordinates off-main live capture ingest and background retention at launch and after
/// captures that store or merge items (SPEC capture pipeline 10, issue 117).
///
/// Running retention on a dedicated serial `.utility` queue outside `ClipStore.ingest`:
/// - keeps `ClipStore.ingest` eviction-free so the F037 100,000-row fixture path is unchanged;
/// - defers post-capture eviction until `gate.captureFinished` (and any waiting Return) has
///   completed and no captures remain in flight, so retention can never race ahead of a
///   waiting Return reading `initialSelection` or building its write plan;
/// - delivers a dedicated `onEviction` callback when eviction removes rows so the app can
///   refresh search results on eviction without disrupting active search on ordinary captures;
/// - coalesces rapid back-to-back retention triggers while always re-running if a new capture
///   lands during an in-flight eviction.
///
/// Privacy: never logs clipboard text, titles, or bytes — only counts and error types.
public final class CaptureRetentionCoordinator: @unchecked Sendable {
  public struct EvictionOutcome: Equatable, Sendable {
    public let evictedCount: Int
    public let ranOffMainThread: Bool
    public let failed: Bool

    public init(evictedCount: Int, ranOffMainThread: Bool, failed: Bool) {
      self.evictedCount = evictedCount
      self.ranOffMainThread = ranOffMainThread
      self.failed = failed
    }
  }

  public let gate: PasteGate

  private let captureQueue: DispatchQueue
  private let retentionQueue: DispatchQueue
  private let deliver: @Sendable (@escaping @Sendable () -> Void) -> Void
  private let now: @Sendable () -> Date
  private let ingestAction: @Sendable (any PasteboardSnapshot, PolledCapture) throws -> IngestOutcome?
  private let evictAction: @Sendable (Date) throws -> EvictionReport

  private let lock = NSLock()
  private var pendingRetentionDate: Date?
  private var retentionRunning = false
  private var deferredPostCaptureRetentionDate: Date?

  /// Called on `deliver` when a capture stored, merged, or touched an item.
  public var onChange: (@Sendable () -> Void)?
  /// Called on `deliver` when background retention removed one or more items (evicted count only).
  public var onEviction: (@Sendable (Int) -> Void)?
  /// Called on `deliver` when a failed capture dropped a waiting Return.
  public var onWaitingReturnDropped: (@Sendable () -> Void)?
  /// Called on `deliver` when a poll was dropped as stale (`nil` or `.changedDuringCapture`).
  public var onStaleCapture: (@Sendable () -> Void)?
  /// Called on `deliver` when a poll was skipped for a non-stale `SkipReason`.
  public var onSkipped: (@Sendable (SkipReason) -> Void)?
  /// Called on `deliver` when `ingest` threw an error (type only; never content).
  public var onIngestError: (@Sendable (any Error) -> Void)?
  /// Called on `deliver` when `evict` threw an error (type only; never content).
  public var onRetentionError: (@Sendable (any Error) -> Void)?
  /// Called on `deliver` after each background retention pass completes.
  public var onRetentionCompleted: (@Sendable (EvictionOutcome) -> Void)?

  public init(
    store: ClipStore,
    gate: PasteGate = PasteGate(),
    now: @escaping @Sendable () -> Date = { Date() },
    captureQueue: DispatchQueue = DispatchQueue(label: "com.sunnybagal.orbit.capture", qos: .utility),
    retentionQueue: DispatchQueue = DispatchQueue(label: "com.sunnybagal.orbit.retention", qos: .utility),
    deliver: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
    ingest: (@Sendable (any PasteboardSnapshot, PolledCapture) throws -> IngestOutcome?)? = nil,
    evict: (@Sendable (Date) throws -> EvictionReport)? = nil
  ) {
    self.gate = gate
    self.now = now
    self.captureQueue = captureQueue
    self.retentionQueue = retentionQueue
    self.deliver = deliver
    self.ingestAction = ingest ?? { snapshot, polled in try store.ingest(snapshot, polled: polled) }
    self.evictAction = evict ?? { date in try store.evict(now: date) }
  }

  /// Schedules background retention at live capture startup, even if the pasteboard never changes.
  public func scheduleLaunchRetention() {
    scheduleRetention(at: now())
  }

  /// Runs a polled capture off the main thread, publishes the capture and finishes `PasteGate`
  /// on `deliver` in the existing order, and enqueues off-main retention only after
  /// `gate.captureFinished` (and any waiting Return) has completed with zero captures left in flight.
  public func submitCapture(
    polled: PolledCapture,
    snapshot: @escaping @Sendable () -> any PasteboardSnapshot
  ) {
    gate.captureStarted()
    let ingestAction = self.ingestAction
    captureQueue.async { [weak self] in
      let snap = snapshot()
      let outcome: IngestOutcome?
      let failed: Bool
      let ingestError: (any Error)?
      do {
        outcome = try ingestAction(snap, polled)
        failed = false
        ingestError = nil
      } catch {
        outcome = nil
        failed = true
        ingestError = error
      }

      self?.deliver { [weak self] in
        guard let self else { return }
        if failed {
          if let ingestError { self.onIngestError?(ingestError) }
        } else {
          switch outcome {
          case nil, .skipped(.changedDuringCapture)?:
            self.onStaleCapture?()
          case .skipped(let reason)?:
            self.onSkipped?(reason)
          case .ownWriteTouched?:
            self.onChange?()
          case .stored?, .merged?:
            self.onChange?()
            self.recordDeferredPostCaptureRetention(at: polled.context.now)
          }
        }

        // Finish the capture AFTER publishing onChange (or starting any stale re-poll), so a
        // waiting Return sees the newest item and runs synchronously before eviction can begin.
        if self.gate.captureFinished(failed: failed) == .droppedWaitingReturn {
          self.onWaitingReturnDropped?()
        }

        // Only enqueue deferred post-capture retention once all overlapping captures and any
        // waiting Return have completed.
        if self.gate.capturesInFlight == 0, let retentionDate = self.takeDeferredPostCaptureRetention() {
          self.scheduleRetention(at: retentionDate)
        }
      }
    }
  }

  /// Enqueues an off-main retention pass, coalescing multiple triggers while a pass is in flight.
  public func scheduleRetention(at date: Date) {
    let shouldEnqueue: Bool = lock.withLock {
      if let existing = pendingRetentionDate {
        pendingRetentionDate = max(existing, date)
      } else {
        pendingRetentionDate = date
      }
      guard !retentionRunning else { return false }
      retentionRunning = true
      return true
    }
    if shouldEnqueue {
      retentionQueue.async { [weak self] in
        self?.runRetentionLoop()
      }
    }
  }

  /// Waits for all queued captures, background retention passes, and delivery callbacks to finish.
  public func drain() async {
    await barrier(on: captureQueue)
    await deliverBarrier()
    await barrier(on: retentionQueue)
    await deliverBarrier()
  }

  private func recordDeferredPostCaptureRetention(at date: Date) {
    lock.withLock {
      if let existing = deferredPostCaptureRetentionDate {
        deferredPostCaptureRetentionDate = max(existing, date)
      } else {
        deferredPostCaptureRetentionDate = date
      }
    }
  }

  private func takeDeferredPostCaptureRetention() -> Date? {
    lock.withLock {
      defer { deferredPostCaptureRetentionDate = nil }
      return deferredPostCaptureRetentionDate
    }
  }

  private func runRetentionLoop() {
    while true {
      let runDate: Date? = lock.withLock {
        guard let date = pendingRetentionDate else {
          retentionRunning = false
          return nil
        }
        pendingRetentionDate = nil
        return date
      }
      guard let runDate else { return }
      let offMain = !Thread.isMainThread
      do {
        let report = try evictAction(runDate)
        let count = report.evictedItems.count
        deliver { [weak self] in
          guard let self else { return }
          self.onRetentionCompleted?(EvictionOutcome(evictedCount: count, ranOffMainThread: offMain, failed: false))
          if count > 0 {
            self.onEviction?(count)
          }
        }
      } catch {
        deliver { [weak self] in
          guard let self else { return }
          self.onRetentionCompleted?(EvictionOutcome(evictedCount: 0, ranOffMainThread: offMain, failed: true))
          self.onRetentionError?(error)
        }
      }
    }
  }

  private func barrier(on queue: DispatchQueue) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      queue.async { continuation.resume() }
    }
  }

  private func deliverBarrier() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      deliver { continuation.resume() }
    }
  }
}
