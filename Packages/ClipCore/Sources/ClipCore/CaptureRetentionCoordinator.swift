import Foundation

/// Coordinates off-main live capture ingest and background retention at launch and after
/// captures that store or merge items (SPEC capture pipeline 10, issue 117).
///
/// Running capture ingest and background retention on one dedicated serial `.utility` queue
/// outside `ClipStore.ingest`:
/// - keeps `ClipStore.ingest` eviction-free so the F037 100,000-row fixture path is unchanged;
/// - guarantees an already-running startup or prior retention pass finishes on pre-capture state
///   before a newly submitted capture ingests its row, and defers any queued/post-capture
///   retention until `gate.captureFinished` (and any waiting Return) has completed with zero
///   captures left in flight — so retention can never delete a newly captured row before a
///   waiting Return reads `initialSelection` or builds its write plan;
/// - delivers a dedicated `onEviction` callback when eviction removes rows so the app can
///   refresh search results on eviction without disrupting active search on ordinary captures;
/// - coalesces rapid back-to-back retention triggers while always re-running if a new capture
///   lands during an in-flight eviction;
/// - runs a pass in short steps with the queue free between them, so a copy never waits for a big
///   cut. While a capture is in flight the pass stands still, and it checks every limit again after it;
/// - applies a limit that was lowered in Settings once it has stood for `settleDelay`;
/// - waits while a delete can be undone. Its clips still count towards every limit, so a pass in that time
///   would remove others for them, or the very clips that Undo is to bring back.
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

  private let workQueue: DispatchQueue
  private let deliver: @Sendable (@escaping @Sendable () -> Void) -> Void
  private let now: @Sendable () -> Date
  private let ingestAction: @Sendable (any PasteboardSnapshot, PolledCapture) throws -> IngestOutcome?
  /// One step of a pass; `true` when more remains.
  private let evictStep: @Sendable (inout ClipStore.LimitsPass, Date) throws -> Bool
  private let settleDelay: TimeInterval
  private weak var store: ClipStore?

  private let lock = NSLock()
  private var activeCaptures = 0
  private var pendingRetentionDate: Date?
  private var retentionScheduled = false
  private var limitChanges = 0
  /// Something was saved, or a limit changed, since the last step.
  private var newWork = false
  /// The date for a pass that waits for the end of Undo. While it is set, a look at it is queued.
  private var dateAfterUndo: Date?
  private static let undoLookInterval: TimeInterval = 0.5
  /// The pass that is under way. Only touched on `workQueue`.
  private var pass: ClipStore.LimitsPass?

  /// Called on `deliver` when a capture stored, merged, or touched an item.
  public var onChange: (@Sendable () -> Void)?
  /// Called on `deliver` when a capture was saved (stored or merged), so writing works again.
  public var onSaved: (@Sendable () -> Void)?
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
    settleDelay: TimeInterval = 1.5,
    workQueue: DispatchQueue = DispatchQueue(label: "com.sunnybagal.orbit.capture", qos: .utility),
    deliver: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
    ingest: (@Sendable (any PasteboardSnapshot, PolledCapture) throws -> IngestOutcome?)? = nil,
    evict: (@Sendable (Date) throws -> EvictionReport)? = nil
  ) {
    self.gate = gate
    self.now = now
    self.settleDelay = settleDelay
    self.store = store
    self.workQueue = workQueue
    self.deliver = deliver
    self.ingestAction = ingest ?? { snapshot, polled in try store.ingest(snapshot, polled: polled) }
    self.evictStep = { pass, date in
      guard let evict else { return try store.stepLimits(&pass, now: date) }
      pass.evicted = try evict(date).evictedItems
      return false
    }
  }

  /// Schedules background retention at live capture startup, even if the pasteboard never changes.
  /// From here on a limit lowered in Settings is applied too, without waiting for the next copy.
  public func scheduleLaunchRetention() {
    store?.setLimitsTightenedHandler { [weak self] in self?.limitsTightened() }
    scheduleRetention(at: now())
  }

  /// Waits until the limits have stood for a moment: a number typed wrong can still be corrected.
  private func limitsTightened() {
    let change = lock.withLock { limitChanges += 1; return limitChanges }
    workQueue.asyncAfter(deadline: .now() + settleDelay) { [weak self] in
      guard let self, self.lock.withLock({ self.limitChanges == change }) else { return }
      self.scheduleRetention(at: self.now())
    }
  }

  /// Runs a polled capture off the main thread, publishes the capture and finishes `PasteGate`
  /// on `deliver` in the existing order, and enqueues off-main retention only after
  /// `gate.captureFinished` (and any waiting Return) has completed with zero captures left in flight.
  public func submitCapture(
    polled: PolledCapture,
    snapshot: @escaping @Sendable () -> any PasteboardSnapshot
  ) {
    gate.captureStarted()
    lock.withLock { activeCaptures += 1 }
    let ingestAction = self.ingestAction
    workQueue.async { [weak self] in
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
            self.onSaved?()
            self.onChange?()
            self.recordPendingRetention(at: polled.context.now)
          }
        }

        // Finish the capture AFTER publishing onChange (or starting any stale re-poll), so a
        // waiting Return sees the newest item and runs synchronously before eviction can begin.
        if self.gate.captureFinished(failed: failed) == .droppedWaitingReturn {
          self.onWaitingReturnDropped?()
        }

        // Release this capture AFTER gate.captureFinished (and any waiting Return) has returned,
        // and only enqueue pending retention once no captures remain in flight.
        let shouldEnqueue: Bool = self.lock.withLock {
          self.activeCaptures = max(0, self.activeCaptures - 1)
          guard self.activeCaptures == 0,
                self.pendingRetentionDate != nil,
                !self.retentionScheduled
          else { return false }
          self.retentionScheduled = true
          return true
        }
        if shouldEnqueue {
          self.enqueueRetentionPass()
        }
      }
    }
  }

  /// Enqueues an off-main retention pass when no captures are in flight, coalescing multiple
  /// triggers while a pass or capture is active.
  public func scheduleRetention(at date: Date) {
    let shouldEnqueue: Bool = lock.withLock {
      newWork = true
      mergePendingRetentionDate(date)
      guard activeCaptures == 0, !retentionScheduled else { return false }
      retentionScheduled = true
      return true
    }
    if shouldEnqueue {
      enqueueRetentionPass()
    }
  }

  /// Puts the pass off, and looks again until no delete can be undone any more.
  private func waitForUndo(_ date: Date) {
    let isFirst: Bool = lock.withLock {
      defer {
        dateAfterUndo = [date, dateAfterUndo, pendingRetentionDate].compactMap { $0 }.max()
        pendingRetentionDate = nil
        retentionScheduled = false
      }
      return dateAfterUndo == nil
    }
    guard isFirst else { return }
    workQueue.asyncAfter(deadline: .now() + Self.undoLookInterval) { [weak self] in
      guard let self, let date = self.lock.withLock({ defer { self.dateAfterUndo = nil }; return self.dateAfterUndo }) else { return }
      self.scheduleRetention(at: date)
    }
  }

  /// Waits for all queued captures, background retention passes, and delivery callbacks to finish.
  /// Not for a pass that waits for the end of Undo.
  public func drain() async {
    while true {
      await barrier(on: workQueue)
      await deliverBarrier()
      let isIdle = lock.withLock {
        activeCaptures == 0 && !retentionScheduled && pendingRetentionDate == nil
      }
      if isIdle {
        await barrier(on: workQueue)
        await deliverBarrier()
        let stillIdle = lock.withLock {
          activeCaptures == 0 && !retentionScheduled && pendingRetentionDate == nil
        }
        if stillIdle { return }
      }
    }
  }

  private func recordPendingRetention(at date: Date) {
    lock.withLock {
      newWork = true
      mergePendingRetentionDate(date)
    }
  }

  /// Must be called while holding `lock`.
  private func mergePendingRetentionDate(_ date: Date) {
    if let existing = pendingRetentionDate {
      pendingRetentionDate = max(existing, date)
    } else {
      pendingRetentionDate = date
    }
  }

  private func enqueueRetentionPass() {
    workQueue.async { [weak self] in
      self?.runRetentionPass()
    }
  }

  /// Runs one step of the pass and queues the next one behind whatever came in meanwhile.
  private func runRetentionPass() {
    let runDate: Date? = lock.withLock {
      // If a capture started before this step began executing, yield and keep pendingRetentionDate
      // so the pass goes on only after that capture's gate.captureFinished (and waiting Return).
      guard activeCaptures == 0, let date = pendingRetentionDate else {
        retentionScheduled = false
        return nil
      }
      pendingRetentionDate = nil
      return date
    }
    guard let runDate else { return }
    if store?.isUndoOnOffer == true { return waitForUndo(runDate) }

    let offMain = !Thread.isMainThread
    var pass = self.pass ?? ClipStore.LimitsPass()
    self.pass = nil
    if lock.withLock({ defer { newWork = false }; return newWork }) { pass.startAgain() }
    do {
      if try evictStep(&pass, runDate) {
        let goesOn: Bool = lock.withLock {
          mergePendingRetentionDate(runDate)
          retentionScheduled = activeCaptures == 0
          return retentionScheduled
        }
        self.pass = pass
        if goesOn { enqueueRetentionPass() }
        return
      }
      let count = pass.evicted.count
      deliver { [weak self] in
        guard let self else { return }
        self.onRetentionCompleted?(EvictionOutcome(evictedCount: count, ranOffMainThread: offMain, failed: false))
        if count > 0 {
          self.onEviction?(count)
        }
      }
    } catch {
      // Earlier steps may have removed clips: lists must let go of them all the same.
      let count = pass.evicted.count
      deliver { [weak self] in
        guard let self else { return }
        self.onRetentionCompleted?(EvictionOutcome(evictedCount: count, ranOffMainThread: offMain, failed: true))
        if count > 0 {
          self.onEviction?(count)
        }
        self.onRetentionError?(error)
      }
    }

    let shouldContinue: Bool = lock.withLock {
      guard activeCaptures == 0, pendingRetentionDate != nil else {
        retentionScheduled = false
        return false
      }
      return true
    }
    if shouldContinue {
      enqueueRetentionPass()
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
