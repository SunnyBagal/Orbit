import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Pause capture and Ignore next copy controls (issue 122)")
struct CapturePauseControllerTests {
  private final class FakeClock {
    var now: Date
    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
      self.now = start
    }
    func advance(by seconds: TimeInterval) {
      now = now.addingTimeInterval(seconds)
    }
  }

  private final class FakeTimerToken: PauseTimerToken {
    let fireDate: Date
    let delay: TimeInterval
    private let fire: () -> Void
    private(set) var isCancelled = false
    private(set) var didFire = false

    init(delay: TimeInterval, fireDate: Date, fire: @escaping () -> Void) {
      self.delay = delay
      self.fireDate = fireDate
      self.fire = fire
    }

    func cancel() {
      isCancelled = true
    }

    func trigger() {
      guard !isCancelled, !didFire else { return }
      didFire = true
      fire()
    }

    /// Simulates a stale callback firing even after cancellation (guard check).
    func forceFireIgnoringCancellation() {
      fire()
    }
  }

  private final class FakeTimerScheduler {
    let clock: FakeClock
    private(set) var scheduled: [FakeTimerToken] = []

    init(clock: FakeClock) {
      self.clock = clock
    }

    var activeTimers: [FakeTimerToken] {
      scheduled.filter { !$0.isCancelled && !$0.didFire }
    }

    func schedule(delay: TimeInterval, fire: @escaping () -> Void) -> any PauseTimerToken {
      let token = FakeTimerToken(delay: delay, fireDate: clock.now.addingTimeInterval(delay), fire: fire)
      scheduled.append(token)
      return token
    }

    func advance(by seconds: TimeInterval) {
      clock.advance(by: seconds)
      while let due = scheduled.first(where: { !$0.isCancelled && !$0.didFire && $0.fireDate <= clock.now }) {
        due.trigger()
      }
    }
  }

  private final class SkipRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var reasons: [SkipReason] = []

    func append(_ reason: SkipReason) {
      lock.withLock { reasons.append(reason) }
    }

    func all() -> [SkipReason] {
      lock.withLock { reasons }
    }
  }

  private func makeDisposableDefaults() throws -> (UserDefaults, () -> Void) {
    let suite = "com.sunnybagal.orbit.tests.pause.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    return (defaults, { defaults.removePersistentDomain(forName: suite) })
  }

  @Test("Each pause duration resumes at the right time and reports time remaining accurately")
  func eachDurationResumesAtExactTime() throws {
    let store = try freshStore()
    let (defaults, cleanup) = try makeDisposableDefaults()
    defer { cleanup() }
    let clock = FakeClock()
    let scheduler = FakeTimerScheduler(clock: clock)

    var states: [PauseState] = []
    let controller = CapturePauseController(
      store: store,
      defaults: defaults,
      now: { clock.now },
      scheduleTimer: scheduler.schedule
    )
    controller.onStateChange = { states.append($0) }

    #expect(controller.state == .active)
    #expect(controller.isPaused == false)
    #expect(controller.timeRemaining == nil)
    #expect(store.settings.paused == false)
    #expect(scheduler.scheduled.isEmpty)

    // 1. 15 Minutes
    let start15 = clock.now
    controller.pause(.fifteenMinutes)
    #expect(controller.state == .pausedUntil(start15.addingTimeInterval(900)))
    #expect(controller.isPaused == true)
    #expect(store.settings.paused == true)
    #expect(controller.timeRemaining == 900)
    #expect(controller.formattedTimeRemaining() == "15 min left")
    #expect(scheduler.activeTimers.count == 1)
    #expect(scheduler.activeTimers.first?.delay == 900)

    scheduler.advance(by: 899)
    #expect(controller.isPaused == true)
    #expect(store.settings.paused == true)
    #expect(controller.timeRemaining == 1)
    #expect(controller.formattedTimeRemaining() == "< 1 min left")

    scheduler.advance(by: 1)
    #expect(controller.state == .active)
    #expect(controller.isPaused == false)
    #expect(store.settings.paused == false)
    #expect(controller.timeRemaining == nil)
    #expect(scheduler.activeTimers.isEmpty)

    // 2. 1 Hour
    let start60 = clock.now
    controller.pause(.oneHour)
    #expect(controller.state == .pausedUntil(start60.addingTimeInterval(3600)))
    #expect(store.settings.paused == true)
    #expect(controller.timeRemaining == 3600)
    #expect(controller.formattedTimeRemaining() == "60 min left")
    #expect(scheduler.activeTimers.count == 1)
    #expect(scheduler.activeTimers.first?.delay == 3600)

    scheduler.advance(by: 3599)
    #expect(controller.isPaused == true)
    #expect(store.settings.paused == true)

    scheduler.advance(by: 1)
    #expect(controller.state == .active)
    #expect(store.settings.paused == false)
    #expect(scheduler.activeTimers.isEmpty)

    // 3. Until Resumed (no timer scheduled; never auto-resumes)
    let countBeforeIndefinite = scheduler.scheduled.count
    controller.pause(.untilResumed)
    #expect(controller.state == .pausedIndefinitely)
    #expect(controller.isPaused == true)
    #expect(store.settings.paused == true)
    #expect(controller.timeRemaining == nil)
    #expect(controller.formattedTimeRemaining() == nil)
    #expect(scheduler.scheduled.count == countBeforeIndefinite, "indefinite pause schedules zero timers")

    scheduler.advance(by: 24 * 3600)
    #expect(controller.state == .pausedIndefinitely)
    #expect(store.settings.paused == true)

    controller.resume()
    #expect(controller.state == .active)
    #expect(store.settings.paused == false)
    #expect(states == [
      .pausedUntil(start15.addingTimeInterval(900)),
      .active,
      .pausedUntil(start60.addingTimeInterval(3600)),
      .active,
      .pausedIndefinitely,
      .active,
    ])
  }

  @Test("Resuming early or replacing a pause cancels the old end timer cleanly")
  func resumingEarlyAndReplacingPauseCancelsOldTimer() throws {
    let store = try freshStore()
    let (defaults, cleanup) = try makeDisposableDefaults()
    defer { cleanup() }
    let clock = FakeClock()
    let scheduler = FakeTimerScheduler(clock: clock)

    let controller = CapturePauseController(
      store: store,
      defaults: defaults,
      now: { clock.now },
      scheduleTimer: scheduler.schedule
    )

    controller.pause(.oneHour)
    let firstTimer = try #require(scheduler.scheduled.last)
    #expect(!firstTimer.isCancelled)

    // Resuming early cancels the active timer and clears persistence.
    scheduler.advance(by: 600)
    controller.resume()
    #expect(firstTimer.isCancelled)
    #expect(controller.state == .active)
    #expect(store.settings.paused == false)
    #expect(defaults.bool(forKey: CapturePauseController.pausedDefaultsKey) == false)
    #expect(defaults.object(forKey: CapturePauseController.pauseUntilDefaultsKey) == nil)

    // Replacing 1 hour with 15 minutes cancels the 1-hour timer and resumes at 15 minutes.
    controller.pause(.oneHour)
    let hourTimer = try #require(scheduler.scheduled.last)
    controller.pause(.fifteenMinutes)
    #expect(hourTimer.isCancelled)
    #expect(scheduler.activeTimers.count == 1)

    // Even if a stale cancelled callback were somehow invoked later, it must not resume early.
    hourTimer.forceFireIgnoringCancellation()
    #expect(controller.isPaused == true)

    scheduler.advance(by: 900)
    #expect(controller.state == .active)
    #expect(store.settings.paused == false)
  }

  @Test("Persisted pause survives relaunch while active, and an expired pause resumes on relaunch")
  func persistedPauseSurvivesRelaunchAndExpiredPauseResumes() throws {
    let (defaults, cleanup) = try makeDisposableDefaults()
    defer { cleanup() }
    let clock = FakeClock()

    // Case 1: Indefinite pause survives relaunch (privacy first).
    do {
      let store1 = try freshStore()
      let scheduler1 = FakeTimerScheduler(clock: clock)
      let first = CapturePauseController(store: store1, defaults: defaults, now: { clock.now }, scheduleTimer: scheduler1.schedule)
      first.pause(.untilResumed)
      #expect(defaults.bool(forKey: CapturePauseController.pausedDefaultsKey) == true)
    }

    clock.advance(by: 5 * 3600)
    do {
      let store2 = try freshStore()
      let scheduler2 = FakeTimerScheduler(clock: clock)
      let relaunched = CapturePauseController(store: store2, defaults: defaults, now: { clock.now }, scheduleTimer: scheduler2.schedule)
      #expect(relaunched.state == .pausedIndefinitely)
      #expect(store2.settings.paused == true)
      #expect(scheduler2.scheduled.isEmpty)
      relaunched.resume()
    }

    // Case 2: Unexpired timed pause survives relaunch and resumes at the remaining deadline.
    let timedStart = clock.now
    do {
      let store3 = try freshStore()
      let scheduler3 = FakeTimerScheduler(clock: clock)
      let controller3 = CapturePauseController(store: store3, defaults: defaults, now: { clock.now }, scheduleTimer: scheduler3.schedule)
      controller3.pause(.fifteenMinutes)
    }

    clock.advance(by: 600) // 10 minutes elapsed while quit; 5 minutes left.
    do {
      let store4 = try freshStore()
      let scheduler4 = FakeTimerScheduler(clock: clock)
      let relaunched = CapturePauseController(store: store4, defaults: defaults, now: { clock.now }, scheduleTimer: scheduler4.schedule)
      #expect(relaunched.state == .pausedUntil(timedStart.addingTimeInterval(900)))
      #expect(store4.settings.paused == true)
      #expect(relaunched.timeRemaining == 300)
      #expect(scheduler4.activeTimers.count == 1)
      #expect(scheduler4.activeTimers.first?.delay == 300)

      scheduler4.advance(by: 299)
      #expect(relaunched.isPaused == true)
      scheduler4.advance(by: 1)
      #expect(relaunched.state == .active)
      #expect(store4.settings.paused == false)
    }

    // Case 3: Expired timed pause resumes immediately on relaunch and clears defaults.
    do {
      let store5 = try freshStore()
      let scheduler5 = FakeTimerScheduler(clock: clock)
      let controller5 = CapturePauseController(store: store5, defaults: defaults, now: { clock.now }, scheduleTimer: scheduler5.schedule)
      controller5.pause(.fifteenMinutes)
    }

    clock.advance(by: 901) // Past expiry while quit.
    do {
      let store6 = try freshStore()
      let scheduler6 = FakeTimerScheduler(clock: clock)
      let relaunched = CapturePauseController(store: store6, defaults: defaults, now: { clock.now }, scheduleTimer: scheduler6.schedule)
      #expect(relaunched.state == .active)
      #expect(store6.settings.paused == false)
      #expect(scheduler6.scheduled.isEmpty)
      #expect(defaults.bool(forKey: CapturePauseController.pausedDefaultsKey) == false)
      #expect(defaults.object(forKey: CapturePauseController.pauseUntilDefaultsKey) == nil)
    }
  }

  @Test("Paused capture skips copies without reading data and preserves other store settings")
  func pausedCaptureSkipsWithoutReadingDataAndPreservesSettings() async throws {
    var settings = Settings()
    settings.historyLimit = 42
    settings.ignoredApps.append("com.example.keep-ignored")
    let store = try freshStore(settings)
    let (defaults, cleanup) = try makeDisposableDefaults()
    defer { cleanup() }
    let fakeClock = FakeClock()
    let scheduler = FakeTimerScheduler(clock: fakeClock)
    let controller = CapturePauseController(store: store, defaults: defaults, now: { fakeClock.now }, scheduleTimer: scheduler.schedule)

    let deliveryQueue = DispatchQueue(label: "com.sunnybagal.orbit.tests.pause.deliver.\(UUID().uuidString)")
    let coordinator = CaptureRetentionCoordinator(store: store, deliver: { deliveryQueue.async(execute: $0) })
    let skips = SkipRecorder()
    coordinator.onSkipped = { skips.append($0) }

    controller.pause(.fifteenMinutes)
    #expect(store.settings.historyLimit == 42)
    #expect(store.settings.ignoredApps.contains("com.example.keep-ignored"))

    let pasteClock = Clock()
    let (c1, t1) = pasteClock.tick()
    let pausedSnapshot = RecordingSnapshot(changeCount: c1, [(T.plainText, .text("synthetic-secret-while-paused"))])
    deliveryQueue.sync {
      coordinator.submitCapture(polled: PolledCapture(changeCount: c1, context: CaptureContext(now: t1))) { pausedSnapshot }
    }
    await coordinator.drain()

    #expect(skips.all() == [.paused])
    #expect(pausedSnapshot.reads.isEmpty, "paused capture must skip on type list without reading clipboard data")
    #expect(try store.allItems(.text).isEmpty)

    // Resume via timer expiration -> next copy is captured normally.
    scheduler.advance(by: 900)
    #expect(controller.isPaused == false)
    #expect(store.settings.historyLimit == 42)

    let (c2, t2) = pasteClock.tick()
    let activeSnapshot = RecordingSnapshot(changeCount: c2, [(T.plainText, .text("synthetic-after-resume"))])
    deliveryQueue.sync {
      coordinator.submitCapture(polled: PolledCapture(changeCount: c2, context: CaptureContext(now: t2))) { activeSnapshot }
    }
    await coordinator.drain()

    #expect(try store.allItems(.text).map(\.title) == ["synthetic-after-resume"])
  }

  @Test("Ignore Next Copy skips exactly one copy through the production seam and then disarms")
  func ignoreNextCopySkipsExactlyOneCopyThroughProductionSeam() async throws {
    let store = try freshStore()
    let (defaults, cleanup) = try makeDisposableDefaults()
    defer { cleanup() }
    let fakeClock = FakeClock()
    let scheduler = FakeTimerScheduler(clock: fakeClock)
    let controller = CapturePauseController(store: store, defaults: defaults, now: { fakeClock.now }, scheduleTimer: scheduler.schedule)

    let deliveryQueue = DispatchQueue(label: "com.sunnybagal.orbit.tests.ignorenext.deliver.\(UUID().uuidString)")
    let coordinator = CaptureRetentionCoordinator(store: store, deliver: { deliveryQueue.async(execute: $0) })
    let skips = SkipRecorder()
    coordinator.onSkipped = { skips.append($0) }

    #expect(controller.isIgnoringNextCopy == false)
    #expect(controller.toggleIgnoreNextCopy() == true)
    #expect(controller.isIgnoringNextCopy == true)
    #expect(controller.isPaused == false)

    let pasteClock = Clock()
    let (c1, t1) = pasteClock.tick()
    let skippedSnap = RecordingSnapshot(changeCount: c1, [(T.plainText, .text("synthetic-ignored-once"))])
    deliveryQueue.sync {
      coordinator.submitCapture(polled: PolledCapture(changeCount: c1, context: CaptureContext(now: t1))) { skippedSnap }
    }
    await coordinator.drain()

    #expect(skips.all() == [.ignoreNext])
    #expect(skippedSnap.reads.isEmpty, "ignore-next skips before reading clipboard data")
    #expect(try store.allItems(.text).isEmpty)
    #expect(controller.isIgnoringNextCopy == false, "ignore-next auto-disarms after skipping one copy")

    let (c2, t2) = pasteClock.tick()
    let keptSnap = RecordingSnapshot(changeCount: c2, [(T.plainText, .text("synthetic-kept-second"))])
    deliveryQueue.sync {
      coordinator.submitCapture(polled: PolledCapture(changeCount: c2, context: CaptureContext(now: t2))) { keptSnap }
    }
    await coordinator.drain()

    #expect(try store.allItems(.text).map(\.title) == ["synthetic-kept-second"])

    // Arming then toggling off before a copy does not skip the next copy.
    #expect(controller.toggleIgnoreNextCopy() == true)
    #expect(controller.toggleIgnoreNextCopy() == false)
    let (c3, t3) = pasteClock.tick()
    let thirdSnap = RecordingSnapshot(changeCount: c3, [(T.plainText, .text("synthetic-disarmed-third"))])
    deliveryQueue.sync {
      coordinator.submitCapture(polled: PolledCapture(changeCount: c3, context: CaptureContext(now: t3))) { thirdSnap }
    }
    await coordinator.drain()

    #expect(try store.allItems(.text).map(\.title) == ["synthetic-disarmed-third", "synthetic-kept-second"])
  }
}
