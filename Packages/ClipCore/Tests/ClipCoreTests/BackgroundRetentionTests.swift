import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Background retention scheduling (issue 117)")
struct BackgroundRetentionTests {
  private struct SimulatedError: Error {}

  private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    var events: [String] = []
    var changeCount = 0
    var evictionNotifications: [Int] = []
    var staleCount = 0
    var skippedReasons: [SkipReason] = []
    var droppedWaitingReturnCount = 0
    var waitingReturnRanCount = 0
    var waitingReturnReadTitle: String?
    var waitingReturnBuiltWritePlan = false
    var retentionOutcomes: [CaptureRetentionCoordinator.EvictionOutcome] = []
    var retentionErrors = 0
    var ingestErrors = 0
    var evictCalls = 0

    func record(_ body: (Recorder) -> Void) {
      lock.withLock { body(self) }
    }

    func snapshot<T>(_ body: (Recorder) -> T) -> T {
      lock.withLock { body(self) }
    }
  }

  private func makeDeliveryQueue() -> (DispatchQueue, @Sendable (@escaping @Sendable () -> Void) -> Void) {
    let queue = DispatchQueue(label: "com.sunnybagal.orbit.tests.deliver.\(UUID().uuidString)")
    return (queue, { work in queue.async(execute: work) })
  }

  @Test("Startup retention evicts over-limit history off main without any pasteboard activity")
  func startupEvictsOverLimitHistoryOffMainWithoutPasteboardActivity() async throws {
    var settings = Settings()
    settings.historyLimit = 3
    let store = try freshStore(settings)
    let clock = Clock()

    var ids: [ItemID] = []
    for i in 1...5 {
      let id = try #require(try store.copyText("item-\(i)", clock: clock).itemID)
      ids.append(id)
    }
    #expect(try store.allItems(.text).count == 5)

    let (_, deliver) = makeDeliveryQueue()
    let recorder = Recorder()
    let launchTime = Date(timeIntervalSince1970: 1_800_000_500)
    let coordinator = CaptureRetentionCoordinator(store: store, now: { launchTime }, deliver: deliver)
    coordinator.onChange = { recorder.record { $0.changeCount += 1 } }
    coordinator.onEviction = { count in
      recorder.record { $0.evictionNotifications.append(count) }
    }
    coordinator.onRetentionCompleted = { outcome in
      recorder.record { $0.retentionOutcomes.append(outcome) }
    }

    coordinator.scheduleLaunchRetention()
    await coordinator.drain()

    let remaining = try store.allItems(.text)
    #expect(remaining.map(\.id) == [ids[4], ids[3], ids[2]])
    #expect(recorder.retentionOutcomes == [
      CaptureRetentionCoordinator.EvictionOutcome(evictedCount: 2, ranOffMainThread: true, failed: false),
    ])
    #expect(recorder.evictionNotifications == [2], "eviction refresh fires once eviction removes items")
    #expect(recorder.changeCount == 0, "launch eviction uses dedicated eviction callback, not capture onChange")
  }

  @Test("Startup retention within limits does not trigger a spurious history refresh")
  func startupUnderLimitDoesNotSpuriouslyRefreshHistory() async throws {
    var settings = Settings()
    settings.historyLimit = 5
    let store = try freshStore(settings)
    let clock = Clock()
    _ = try store.copyText("keep-1", clock: clock)
    _ = try store.copyText("keep-2", clock: clock)

    let (_, deliver) = makeDeliveryQueue()
    let recorder = Recorder()
    let coordinator = CaptureRetentionCoordinator(store: store, deliver: deliver)
    coordinator.onChange = { recorder.record { $0.changeCount += 1 } }
    coordinator.onEviction = { count in
      recorder.record { $0.evictionNotifications.append(count) }
    }
    coordinator.onRetentionCompleted = { outcome in
      recorder.record { $0.retentionOutcomes.append(outcome) }
    }

    coordinator.scheduleLaunchRetention()
    await coordinator.drain()

    #expect(try store.allItems(.text).count == 2)
    #expect(recorder.retentionOutcomes == [
      CaptureRetentionCoordinator.EvictionOutcome(evictedCount: 0, ranOffMainThread: true, failed: false),
    ])
    #expect(recorder.evictionNotifications.isEmpty)
    #expect(recorder.changeCount == 0)
  }

  @Test("Live capture crossing limit preserves pins, begins eviction only after waiting Return reads newest item, and notifies on eviction")
  func liveCaptureCrossingLimitPreservesPinAndEvictsOnlyAfterWaitingReturn() async throws {
    var settings = Settings()
    settings.historyLimit = 2
    let store = try freshStore(settings)
    let clock = Clock()

    let pinnedID = try #require(try store.copyText("pinned-item", clock: clock).itemID)
    try store.pin(pinnedID)
    let oldestUnpinned = try #require(try store.copyText("unpinned-1", clock: clock).itemID)
    let secondUnpinned = try #require(try store.copyText("unpinned-2", clock: clock).itemID)

    let (deliverQueue, deliver) = makeDeliveryQueue()
    let recorder = Recorder()
    let coordinator = CaptureRetentionCoordinator(
      store: store,
      deliver: deliver,
      evict: { date in
        recorder.record {
          $0.evictCalls += 1
          $0.events.append("evictStarted")
        }
        return try store.evict(now: date)
      }
    )
    coordinator.onChange = {
      recorder.record {
        $0.changeCount += 1
        $0.events.append("captureChange")
      }
    }
    coordinator.onEviction = { count in
      recorder.record {
        $0.evictionNotifications.append(count)
        $0.events.append("onEviction-\(count)")
      }
    }
    coordinator.onRetentionCompleted = { outcome in
      recorder.record { $0.retentionOutcomes.append(outcome) }
    }
    coordinator.onWaitingReturnDropped = {
      recorder.record { $0.droppedWaitingReturnCount += 1 }
    }

    let (changeCount, now) = clock.tick()
    let polled = PolledCapture(changeCount: changeCount, context: CaptureContext(now: now))
    let snapshot = RecordingSnapshot(changeCount: changeCount, [(T.plainText, .text("unpinned-3"))])

    deliverQueue.sync {
      coordinator.submitCapture(polled: polled) { snapshot }
      let decision = coordinator.gate.returnPressed(userHasMoved: false) {
        let initial = try? store.initialSelection()
        let plan = initial.flatMap { try? store.writePlan(for: $0.id, mode: .normal) }
        recorder.record {
          $0.waitingReturnRanCount += 1
          $0.waitingReturnReadTitle = initial?.title
          $0.waitingReturnBuiltWritePlan = (plan != nil)
          $0.events.append("waitingReturn")
        }
      }
      #expect(decision == .waiting)
    }

    await coordinator.drain()

    // Exact causal ordering: captureChange -> waitingReturn -> evictStarted (on utility queue) -> onEviction.
    #expect(recorder.waitingReturnRanCount == 1)
    #expect(recorder.droppedWaitingReturnCount == 0)
    #expect(recorder.waitingReturnReadTitle == "unpinned-3")
    #expect(recorder.waitingReturnBuiltWritePlan == true)
    #expect(recorder.events == ["captureChange", "waitingReturn", "evictStarted", "onEviction-1"])
    #expect(recorder.changeCount == 1)
    #expect(recorder.evictionNotifications == [1])

    // Pinned item and two newest unpinned items remain; oldest unpinned item was evicted.
    let items = try store.allItems(.text)
    #expect(items.count == 3)
    #expect(items.contains { $0.id == pinnedID && $0.isPinned })
    #expect(items.contains { $0.id == secondUnpinned })
    #expect(items.contains { $0.title == "unpinned-3" })
    #expect(!items.contains { $0.id == oldestUnpinned })

    #expect(recorder.retentionOutcomes == [
      CaptureRetentionCoordinator.EvictionOutcome(evictedCount: 1, ranOffMainThread: true, failed: false),
    ])
  }

  @Test("Overlapping captures defer eviction until every capture and waiting Return have completed")
  func overlappingCapturesDeferEvictionUntilWaitingReturnCompletes() async throws {
    var settings = Settings()
    // Tight limit (0 unpinned) so eviction removes the just-captured unpinned items once eligible.
    settings.historyLimit = 0
    let store = try freshStore(settings)
    let clock = Clock()

    let pinnedID = try #require(try store.copyText("pinned-only", clock: clock).itemID)
    try store.pin(pinnedID)

    let (deliverQueue, deliver) = makeDeliveryQueue()
    let recorder = Recorder()
    let (captureADeliveredStream, captureADeliveredContinuation) = AsyncStream.makeStream(of: Void.self)
    let allowCaptureB = DispatchSemaphore(value: 0)

    let coordinator = CaptureRetentionCoordinator(
      store: store,
      deliver: deliver,
      evict: { date in
        recorder.record {
          $0.evictCalls += 1
          $0.events.append("evictStarted")
        }
        return try store.evict(now: date)
      }
    )
    coordinator.onChange = {
      recorder.record {
        $0.changeCount += 1
        $0.events.append("captureChange-\($0.changeCount)")
      }
      if recorder.snapshot({ $0.changeCount }) == 1 {
        captureADeliveredContinuation.yield()
        captureADeliveredContinuation.finish()
      }
    }
    coordinator.onEviction = { count in
      recorder.record {
        $0.evictionNotifications.append(count)
        $0.events.append("onEviction-\(count)")
      }
    }

    let (c1, t1) = clock.tick()
    let (c2, t2) = clock.tick()
    let polledA = PolledCapture(changeCount: c1, context: CaptureContext(now: t1))
    let polledB = PolledCapture(changeCount: c2, context: CaptureContext(now: t2))
    let snapA = RecordingSnapshot(changeCount: c1, [(T.plainText, .text("capture-A"))])
    let snapB = RecordingSnapshot(changeCount: c2, [(T.plainText, .text("capture-B"))])

    deliverQueue.sync {
      coordinator.submitCapture(polled: polledA) { snapA }
      coordinator.submitCapture(polled: polledB) {
        allowCaptureB.wait()
        return snapB
      }
      let decision = coordinator.gate.returnPressed(userHasMoved: false) {
        let initial = try? store.initialSelection()
        let plan = initial.flatMap { try? store.writePlan(for: $0.id, mode: .normal) }
        recorder.record {
          $0.waitingReturnRanCount += 1
          $0.waitingReturnReadTitle = initial?.title
          $0.waitingReturnBuiltWritePlan = (plan != nil)
          $0.events.append("waitingReturn")
        }
      }
      #expect(decision == .waiting)
    }

    // Wait for capture A to publish on deliver while capture B is still blocked in flight.
    for await _ in captureADeliveredStream { break }
    deliverQueue.sync {}
    #expect(recorder.snapshot { $0.evictCalls } == 0, "eviction must not begin while overlapping capture B is still in flight")
    #expect(recorder.snapshot { $0.waitingReturnRanCount } == 0)

    // Release capture B: waiting Return reads capture-B and builds its write plan BEFORE eviction starts.
    allowCaptureB.signal()
    await coordinator.drain()

    #expect(recorder.waitingReturnRanCount == 1)
    #expect(recorder.waitingReturnReadTitle == "capture-B")
    #expect(recorder.waitingReturnBuiltWritePlan == true)
    #expect(recorder.events == ["captureChange-1", "captureChange-2", "waitingReturn", "evictStarted", "onEviction-2"])
    #expect(try store.allItems(.text).map(\.id) == [pinnedID])
  }

  @Test("Disk budget occupied by pins still lets a waiting Return paste the just-captured item before eviction deletes it")
  func diskBudgetOccupiedByPinStillLetsWaitingReturnUseLiveCapture() async throws {
    var settings = Settings()
    settings.diskBudgetBytes = 0
    let store = try freshStore(settings)
    let clock = Clock()

    let pinnedID = try #require(try store.copyText("pinned-disk-item", clock: clock).itemID)
    try store.pin(pinnedID)

    let (deliverQueue, deliver) = makeDeliveryQueue()
    let recorder = Recorder()
    let coordinator = CaptureRetentionCoordinator(
      store: store,
      deliver: deliver,
      evict: { date in
        recorder.record {
          $0.evictCalls += 1
          $0.events.append("evictStarted")
        }
        return try store.evict(now: date)
      }
    )
    coordinator.onChange = {
      recorder.record {
        $0.changeCount += 1
        $0.events.append("captureChange")
      }
    }
    coordinator.onEviction = { count in
      recorder.record {
        $0.evictionNotifications.append(count)
        $0.events.append("onEviction-\(count)")
      }
    }
    coordinator.onRetentionCompleted = { outcome in
      recorder.record { $0.retentionOutcomes.append(outcome) }
    }

    let (count, now) = clock.tick()
    let polled = PolledCapture(changeCount: count, context: CaptureContext(now: now))
    let snapshot = RecordingSnapshot(changeCount: count, [(T.plainText, .text("disk-budget-live-copy"))])

    deliverQueue.sync {
      coordinator.submitCapture(polled: polled) { snapshot }
      let decision = coordinator.gate.returnPressed(userHasMoved: false) {
        #expect(recorder.snapshot { $0.evictCalls } == 0, "eviction must not run before waiting Return uses the live capture")
        let initial = try? store.initialSelection()
        let plan = initial.flatMap { try? store.writePlan(for: $0.id, mode: .normal) }
        recorder.record {
          $0.waitingReturnRanCount += 1
          $0.waitingReturnReadTitle = initial?.title
          $0.waitingReturnBuiltWritePlan = (plan != nil)
          $0.events.append("waitingReturn")
        }
      }
      #expect(decision == .waiting)
    }

    await coordinator.drain()

    #expect(recorder.waitingReturnRanCount == 1)
    #expect(recorder.waitingReturnReadTitle == "disk-budget-live-copy")
    #expect(recorder.waitingReturnBuiltWritePlan == true)
    #expect(recorder.events == ["captureChange", "waitingReturn", "evictStarted", "onEviction-1"])
    #expect(try store.allItems(.text).map(\.id) == [pinnedID])
    #expect(recorder.retentionOutcomes == [
      CaptureRetentionCoordinator.EvictionOutcome(evictedCount: 1, ranOffMainThread: true, failed: false),
    ])
  }

  @Test("Live capture that merges an item also runs background retention")
  func mergedLiveCaptureRunsRetention() async throws {
    var settings = Settings()
    settings.ageLimit = 60
    let store = try freshStore(settings)

    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let expiredID = try #require(try store.ingest(
      RecordingSnapshot(changeCount: 1, [(T.plainText, .text("expired-old"))]),
      context: CaptureContext(now: t0)
    ).itemID)
    let keptID = try #require(try store.ingest(
      RecordingSnapshot(changeCount: 2, [(T.plainText, .text("re-copied"))]),
      context: CaptureContext(now: t0.addingTimeInterval(100))
    ).itemID)

    let (deliverQueue, deliver) = makeDeliveryQueue()
    let recorder = Recorder()
    let coordinator = CaptureRetentionCoordinator(store: store, deliver: deliver)
    coordinator.onChange = { recorder.record { $0.changeCount += 1 } }
    coordinator.onEviction = { count in
      recorder.record { $0.evictionNotifications.append(count) }
    }
    coordinator.onRetentionCompleted = { outcome in
      recorder.record { $0.retentionOutcomes.append(outcome) }
    }

    let mergeTime = t0.addingTimeInterval(110)
    let polled = PolledCapture(changeCount: 3, context: CaptureContext(now: mergeTime))
    let snapshot = RecordingSnapshot(changeCount: 3, [(T.plainText, .text("re-copied"))])
    deliverQueue.sync {
      coordinator.submitCapture(polled: polled) { snapshot }
    }
    await coordinator.drain()

    let remaining = try store.allItems(.text)
    #expect(remaining.map(\.id) == [keptID])
    #expect(remaining.first?.numberOfCopies == 2)
    #expect(!remaining.contains { $0.id == expiredID })
    #expect(recorder.retentionOutcomes == [
      CaptureRetentionCoordinator.EvictionOutcome(evictedCount: 1, ranOffMainThread: true, failed: false),
    ])
    #expect(recorder.changeCount == 1)
    #expect(recorder.evictionNotifications == [1])
  }

  @Test("Stale, ignored, and own-write polls keep their outcomes and do not schedule retention")
  func staleIgnoredAndOwnWritePollsDoNotRunRetention() async throws {
    var settings = Settings()
    settings.historyLimit = 2
    let store = try freshStore(settings)
    let clock = Clock()

    // Seed over-limit history without calling scheduleLaunchRetention.
    let firstID = try #require(try store.copyText("one", clock: clock).itemID)
    _ = try store.copyText("two", clock: clock)
    _ = try store.copyText("three", clock: clock)
    _ = try store.copyText("four", clock: clock)

    let (deliverQueue, deliver) = makeDeliveryQueue()
    let recorder = Recorder()
    let coordinator = CaptureRetentionCoordinator(
      store: store,
      deliver: deliver,
      evict: { date in
        recorder.record { $0.evictCalls += 1 }
        return try store.evict(now: date)
      }
    )
    coordinator.onChange = { recorder.record { $0.changeCount += 1 } }
    coordinator.onEviction = { count in recorder.record { $0.evictionNotifications.append(count) } }
    coordinator.onStaleCapture = { recorder.record { $0.staleCount += 1 } }
    coordinator.onSkipped = { reason in recorder.record { $0.skippedReasons.append(reason) } }

    // 1. Stale poll (changeCount moved ahead before snapshot).
    let (c1, t1) = clock.tick()
    let stalePolled = PolledCapture(changeCount: c1, context: CaptureContext(now: t1))
    let staleSnapshot = RecordingSnapshot(changeCount: c1 + 1, [(T.plainText, .text("newer"))])

    // 2. Ignored copy (concealed marker).
    let (c2, t2) = clock.tick()
    let concealedPolled = PolledCapture(changeCount: c2, context: CaptureContext(now: t2))
    let concealedSnapshot = RecordingSnapshot(changeCount: c2, [
      (T.plainText, .text("secret")),
      (T.concealed, .bytes(Data())),
    ])

    // 3. Own write prepared via writePlan + recordOwnWrite (issue 71 rule).
    let plan = try store.writePlan(for: firstID, mode: .normal)
    let (c3, t3) = clock.tick()
    try store.recordOwnWrite(itemID: firstID, changeCount: c3)
    let ownEntries: [(String, Provider)] = plan.items[0].compactMap { type, value in
      guard case .data(let data) = value else { return nil }
      return (type, .bytes(data))
    }
    let ownPolled = PolledCapture(changeCount: c3, context: CaptureContext(now: t3))
    let ownSnapshot = RecordingSnapshot(changeCount: c3, ownEntries)

    deliverQueue.sync {
      coordinator.submitCapture(polled: stalePolled) { staleSnapshot }
      coordinator.submitCapture(polled: concealedPolled) { concealedSnapshot }
      coordinator.submitCapture(polled: ownPolled) { ownSnapshot }
    }
    await coordinator.drain()

    #expect(recorder.staleCount == 1)
    #expect(recorder.skippedReasons == [.concealed])
    #expect(recorder.changeCount == 1, "own-write touch publishes a capture change")
    #expect(recorder.evictionNotifications.isEmpty, "own-write touch must not fire eviction notification")
    #expect(recorder.evictCalls == 0, "stale, ignored, and own-write polls must not trigger eviction")
    #expect(try store.allItems(.text).count == 4)
  }

  @Test("Retention failure preserves committed capture outcome and pending-Return behavior")
  func retentionFailurePreservesCaptureAndPendingReturn() async throws {
    let store = try freshStore()
    let clock = Clock()
    let (deliverQueue, deliver) = makeDeliveryQueue()
    let recorder = Recorder()

    let coordinator = CaptureRetentionCoordinator(
      store: store,
      deliver: deliver,
      evict: { _ in
        recorder.record { $0.events.append("evictStarted") }
        throw SimulatedError()
      }
    )
    coordinator.onChange = {
      recorder.record {
        $0.changeCount += 1
        $0.events.append("captureChange")
      }
    }
    coordinator.onEviction = { count in
      recorder.record { $0.evictionNotifications.append(count) }
    }
    coordinator.onWaitingReturnDropped = {
      recorder.record { $0.droppedWaitingReturnCount += 1 }
    }
    coordinator.onRetentionError = { _ in
      recorder.record { $0.retentionErrors += 1 }
    }
    coordinator.onRetentionCompleted = { outcome in
      recorder.record { $0.retentionOutcomes.append(outcome) }
    }

    let (count, now) = clock.tick()
    let polled = PolledCapture(changeCount: count, context: CaptureContext(now: now))
    let snapshot = RecordingSnapshot(changeCount: count, [(T.plainText, .text("committed-copy"))])

    deliverQueue.sync {
      coordinator.submitCapture(polled: polled) { snapshot }
      let decision = coordinator.gate.returnPressed(userHasMoved: false) {
        recorder.record {
          $0.waitingReturnRanCount += 1
          $0.events.append("waitingReturn")
        }
      }
      #expect(decision == .waiting)
    }
    await coordinator.drain()

    // Capture stayed committed, published, and released the waiting Return before eviction began.
    #expect(try store.allItems(.text).map(\.title) == ["committed-copy"])
    #expect(recorder.changeCount == 1)
    #expect(recorder.evictionNotifications.isEmpty)
    #expect(recorder.waitingReturnRanCount == 1)
    #expect(recorder.droppedWaitingReturnCount == 0)
    #expect(recorder.events == ["captureChange", "waitingReturn", "evictStarted"])
    #expect(recorder.retentionErrors == 1)
    #expect(recorder.retentionOutcomes == [
      CaptureRetentionCoordinator.EvictionOutcome(evictedCount: 0, ranOffMainThread: true, failed: true),
    ])
  }

  @Test("Ingest failure still drops a waiting Return and does not schedule retention")
  func ingestFailureDropsWaitingReturnAndSkipsRetention() async throws {
    let store = try freshStore()
    let clock = Clock()
    let (deliverQueue, deliver) = makeDeliveryQueue()
    let recorder = Recorder()

    let coordinator = CaptureRetentionCoordinator(
      store: store,
      deliver: deliver,
      ingest: { _, _ in throw SimulatedError() },
      evict: { date in
        recorder.record { $0.evictCalls += 1 }
        return try store.evict(now: date)
      }
    )
    coordinator.onChange = { recorder.record { $0.changeCount += 1 } }
    coordinator.onEviction = { count in recorder.record { $0.evictionNotifications.append(count) } }
    coordinator.onIngestError = { _ in recorder.record { $0.ingestErrors += 1 } }
    coordinator.onWaitingReturnDropped = {
      recorder.record { $0.droppedWaitingReturnCount += 1 }
    }

    let (count, now) = clock.tick()
    let polled = PolledCapture(changeCount: count, context: CaptureContext(now: now))
    let snapshot = RecordingSnapshot(changeCount: count, [(T.plainText, .text("will-fail"))])

    deliverQueue.sync {
      coordinator.submitCapture(polled: polled) { snapshot }
      let decision = coordinator.gate.returnPressed(userHasMoved: false) {
        recorder.record { $0.waitingReturnRanCount += 1 }
      }
      #expect(decision == .waiting)
    }
    await coordinator.drain()

    #expect(recorder.ingestErrors == 1)
    #expect(recorder.droppedWaitingReturnCount == 1)
    #expect(recorder.waitingReturnRanCount == 0)
    #expect(recorder.changeCount == 0)
    #expect(recorder.evictionNotifications.isEmpty)
    #expect(recorder.evictCalls == 0)
  }
}
