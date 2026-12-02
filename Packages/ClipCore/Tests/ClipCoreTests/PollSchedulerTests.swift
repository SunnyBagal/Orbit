import ClipCore
import Foundation
import Testing

@Suite("Adaptive poll scheduler (F043, DD-26)")
struct PollSchedulerTests {
  @Test("F043 active user polls every 0.5 s with 20 % tolerance")
  func activePollsAtHalfSecondWithTolerance() {
    var currentTime = Date(timeIntervalSince1970: 1_800_000_000)
    var idle: TimeInterval = 0
    let scheduler = PollScheduler(now: { currentTime }, idleSeconds: { idle })

    let started = scheduler.start()
    #expect(started == PollScheduler.Action(
      pollNow: false,
      schedule: .poll(.init(interval: 0.5, tolerance: 0.1, fireAt: currentTime.addingTimeInterval(0.5)))
    ))
    #expect(scheduler.currentInterval == 0.5)

    currentTime = currentTime.addingTimeInterval(0.5)
    idle = 59.9
    let ticked = scheduler.tick()
    #expect(ticked == PollScheduler.Action(
      pollNow: true,
      schedule: .poll(.init(interval: 0.5, tolerance: 0.1, fireAt: currentTime.addingTimeInterval(0.5)))
    ))
  }

  @Test("F043 after 60 s without input, polling backs off to 2.0 s with 20 % tolerance")
  func idleBackoffAtSixtySeconds() {
    var currentTime = Date(timeIntervalSince1970: 1_800_000_000)
    var idle: TimeInterval = 10
    let scheduler = PollScheduler(now: { currentTime }, idleSeconds: { idle })
    _ = scheduler.start()

    currentTime = currentTime.addingTimeInterval(50)
    idle = 60.0
    let backedOff = scheduler.tick()
    #expect(backedOff == PollScheduler.Action(
      pollNow: true,
      schedule: .poll(.init(interval: 2.0, tolerance: 0.4, fireAt: currentTime.addingTimeInterval(2.0)))
    ))
    #expect(scheduler.currentInterval == 2.0)

    currentTime = currentTime.addingTimeInterval(2.0)
    idle = 120.0
    let staysIdle = scheduler.tick()
    #expect(staysIdle == PollScheduler.Action(
      pollNow: true,
      schedule: .poll(.init(interval: 2.0, tolerance: 0.4, fireAt: currentTime.addingTimeInterval(2.0)))
    ))
  }

  @Test("F043 first input after idle returns to 0.5 s on the next tick")
  func inputAfterIdleReturnsToActiveInterval() {
    var currentTime = Date(timeIntervalSince1970: 1_800_000_000)
    var idle: TimeInterval = 90.0
    let scheduler = PollScheduler(now: { currentTime }, idleSeconds: { idle })
    _ = scheduler.start()
    #expect(scheduler.currentInterval == 2.0)

    currentTime = currentTime.addingTimeInterval(2.0)
    idle = 0.2
    let resumedActive = scheduler.tick()
    #expect(resumedActive == PollScheduler.Action(
      pollNow: true,
      schedule: .poll(.init(interval: 0.5, tolerance: 0.1, fireAt: currentTime.addingTimeInterval(0.5)))
    ))
    #expect(scheduler.currentInterval == 0.5)
  }

  @Test("F043 screen lock stops polling completely; unlock polls immediately once and resumes")
  func screenLockPausesAndUnlockPollsImmediately() {
    var currentTime = Date(timeIntervalSince1970: 1_800_000_000)
    var idle: TimeInterval = 0
    let scheduler = PollScheduler(now: { currentTime }, idleSeconds: { idle })
    _ = scheduler.start()

    let locked = scheduler.pause(reason: .screenLocked)
    #expect(locked == PollScheduler.Action(pollNow: false, schedule: .paused))
    #expect(scheduler.isPaused)
    #expect(scheduler.currentInterval == nil)

    // Any stray tick while locked must neither poll nor reschedule.
    #expect(scheduler.tick() == PollScheduler.Action(pollNow: false, schedule: .paused))

    currentTime = currentTime.addingTimeInterval(300)
    idle = 0.1
    let unlocked = scheduler.resume(reason: .screenLocked)
    #expect(unlocked == PollScheduler.Action(
      pollNow: true,
      schedule: .poll(.init(interval: 0.5, tolerance: 0.1, fireAt: currentTime.addingTimeInterval(0.5)))
    ))
    #expect(!scheduler.isPaused)

    // A duplicate unlock notification while already active does not trigger another immediate poll.
    let duplicateUnlock = scheduler.resume(reason: .screenLocked)
    #expect(duplicateUnlock.pollNow == false)
    #expect(duplicateUnlock.schedule == .poll(.init(interval: 0.5, tolerance: 0.1, fireAt: currentTime.addingTimeInterval(0.5))))
  }

  @Test("F043 display sleep stops polling; wake polls immediately once and resumes")
  func displaySleepPausesAndWakePollsImmediately() {
    var currentTime = Date(timeIntervalSince1970: 1_800_000_000)
    let idle: TimeInterval = 75.0
    let scheduler = PollScheduler(now: { currentTime }, idleSeconds: { idle })
    _ = scheduler.start()

    #expect(scheduler.pause(reason: .displayAsleep) == PollScheduler.Action(pollNow: false, schedule: .paused))
    #expect(scheduler.tick() == PollScheduler.Action(pollNow: false, schedule: .paused))

    currentTime = currentTime.addingTimeInterval(600)
    // Even if idle time is still >= 60 s at the instant of wake, wake polls once immediately
    // and resumes at the idle interval until user input arrives.
    let woke = scheduler.resume(reason: .displayAsleep)
    #expect(woke == PollScheduler.Action(
      pollNow: true,
      schedule: .poll(.init(interval: 2.0, tolerance: 0.4, fireAt: currentTime.addingTimeInterval(2.0)))
    ))
  }

  @Test("F043 overlapping lock and sleep stay paused until every pause reason clears")
  func overlappingPauseReasonsAndDarkWake() {
    var currentTime = Date(timeIntervalSince1970: 1_800_000_000)
    let scheduler = PollScheduler(now: { currentTime }, idleSeconds: { 0 })
    _ = scheduler.start()

    // Lock, then display sleeps, then system sleeps.
    _ = scheduler.pause(reason: .screenLocked)
    _ = scheduler.pause(reason: .displayAsleep)
    _ = scheduler.pause(reason: .systemAsleep)

    // DarkWake: system wakes while display is still asleep and screen is locked -> stay paused.
    currentTime = currentTime.addingTimeInterval(120)
    #expect(scheduler.resume(reason: .systemAsleep) == PollScheduler.Action(pollNow: false, schedule: .paused))

    // Display wakes while screen is still locked -> stay paused.
    currentTime = currentTime.addingTimeInterval(10)
    #expect(scheduler.resume(reason: .displayAsleep) == PollScheduler.Action(pollNow: false, schedule: .paused))

    // Screen unlocks -> last reason clears -> single immediate poll + resume.
    currentTime = currentTime.addingTimeInterval(5)
    let resumed = scheduler.resume(reason: .screenLocked)
    #expect(resumed == PollScheduler.Action(
      pollNow: true,
      schedule: .poll(.init(interval: 0.5, tolerance: 0.1, fireAt: currentTime.addingTimeInterval(0.5)))
    ))
  }

  @Test("F043 non-finite or negative HID idle time falls back safely to active 0.5 s polling")
  func invalidIdleValuesFallBackToActive() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    for badIdle in [-5.0, Double.nan, Double.infinity, -Double.infinity] {
      let scheduler = PollScheduler(now: { now }, idleSeconds: { badIdle })
      let action = scheduler.start()
      #expect(action == PollScheduler.Action(
        pollNow: false,
        schedule: .poll(.init(interval: 0.5, tolerance: 0.1, fireAt: now.addingTimeInterval(0.5)))
      ))
    }
  }

  @Test("F043 pause and resume before start never poll early; starting while locked stays paused until unlock")
  func lifecycleBeforeStartAndStop() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let scheduler = PollScheduler(now: { now }, idleSeconds: { 0 })

    #expect(scheduler.pause(reason: .screenLocked) == PollScheduler.Action(pollNow: false, schedule: .paused))
    #expect(scheduler.resume(reason: .screenLocked) == PollScheduler.Action(pollNow: false, schedule: .paused))

    // Locked before start(): start stays paused until unlock.
    _ = scheduler.pause(reason: .screenLocked)
    #expect(scheduler.start() == PollScheduler.Action(pollNow: false, schedule: .paused))
    let unlocked = scheduler.resume(reason: .screenLocked)
    #expect(unlocked.pollNow == true)
    #expect(scheduler.currentInterval == 0.5)

    // stop() halts polling and ignores ticks.
    #expect(scheduler.stop() == PollScheduler.Action(pollNow: false, schedule: .paused))
    #expect(scheduler.tick() == PollScheduler.Action(pollNow: false, schedule: .paused))
  }
}
