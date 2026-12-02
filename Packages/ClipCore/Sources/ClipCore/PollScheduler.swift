import Foundation

/// Adaptive pasteboard poll schedule (SPEC capture pipeline 1, DD-26, F043).
///
/// Decides the next poll interval (0.5 s while active, ~2 s after 60 s HID idle),
/// stops polling while the screen is locked or the display/system is asleep, and
/// requests a single immediate poll when polling resumes on unlock or wake.
///
/// Pure logic with injected clock and HID idle-time source; no real timers or AppKit
/// dependencies. Not thread-safe: use it from one thread (the app's main thread).
public final class PollScheduler {
  public struct Config: Equatable, Sendable {
    public var activeInterval: TimeInterval
    public var idleInterval: TimeInterval
    public var idleThreshold: TimeInterval
    public var toleranceRatio: Double

    public init(
      activeInterval: TimeInterval = 0.5,
      idleInterval: TimeInterval = 2.0,
      idleThreshold: TimeInterval = 60.0,
      toleranceRatio: Double = 0.2
    ) {
      self.activeInterval = activeInterval
      self.idleInterval = idleInterval
      self.idleThreshold = idleThreshold
      self.toleranceRatio = toleranceRatio
    }
  }

  public struct PauseReasons: OptionSet, Equatable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let screenLocked = PauseReasons(rawValue: 1 << 0)
    public static let displayAsleep = PauseReasons(rawValue: 1 << 1)
    public static let systemAsleep = PauseReasons(rawValue: 1 << 2)
    public static let sessionInactive = PauseReasons(rawValue: 1 << 3)
  }

  public struct TimerSpec: Equatable, Sendable {
    public let interval: TimeInterval
    public let tolerance: TimeInterval
    public let fireAt: Date

    public init(interval: TimeInterval, tolerance: TimeInterval, fireAt: Date) {
      self.interval = interval
      self.tolerance = tolerance
      self.fireAt = fireAt
    }
  }

  public enum Schedule: Equatable, Sendable {
    /// No timer should be scheduled (stopped, screen locked, display asleep, or system asleep).
    case paused
    /// Schedule a timer with the given interval and ~20 % tolerance.
    case poll(TimerSpec)
  }

  public struct Action: Equatable, Sendable {
    /// Whether the caller should poll `changeCount` immediately.
    public let pollNow: Bool
    /// The timer state that should be active after handling this event.
    public let schedule: Schedule

    public init(pollNow: Bool, schedule: Schedule) {
      self.pollNow = pollNow
      self.schedule = schedule
    }
  }

  public let config: Config
  private let now: () -> Date
  private let idleSeconds: () -> TimeInterval

  public private(set) var pauseReasons: PauseReasons = []
  public private(set) var isStarted = false
  public private(set) var currentInterval: TimeInterval?

  public var isPaused: Bool { !pauseReasons.isEmpty }

  public init(
    config: Config = Config(),
    now: @escaping () -> Date = { Date() },
    idleSeconds: @escaping () -> TimeInterval
  ) {
    self.config = config
    self.now = now
    self.idleSeconds = idleSeconds
  }

  /// Start polling. Returns the initial schedule, or `.paused` if already locked/asleep.
  public func start() -> Action {
    isStarted = true
    return Action(pollNow: false, schedule: computeSchedule())
  }

  /// Stop polling and clear any active interval.
  public func stop() -> Action {
    isStarted = false
    currentInterval = nil
    return Action(pollNow: false, schedule: .paused)
  }

  /// Handle a timer tick: polls once and computes the next interval from current HID idle time.
  public func tick() -> Action {
    guard isStarted, !isPaused else {
      currentInterval = nil
      return Action(pollNow: false, schedule: .paused)
    }
    return Action(pollNow: true, schedule: computeSchedule())
  }

  /// Pause polling for a lock, display sleep, system sleep, or inactive session reason.
  public func pause(reason: PauseReasons) -> Action {
    pauseReasons.insert(reason)
    currentInterval = nil
    return Action(pollNow: false, schedule: .paused)
  }

  /// Clear a pause reason. When the scheduler is started and the last active pause reason clears,
  /// requests a single immediate poll and resumes periodic polling.
  public func resume(reason: PauseReasons) -> Action {
    let wasPaused = isPaused
    pauseReasons.remove(reason)
    guard isStarted, !isPaused else {
      currentInterval = nil
      return Action(pollNow: false, schedule: .paused)
    }
    return Action(pollNow: wasPaused, schedule: computeSchedule())
  }

  private func computeSchedule() -> Schedule {
    guard isStarted, !isPaused else {
      currentInterval = nil
      return .paused
    }
    let rawIdle = idleSeconds()
    let idle = (rawIdle.isFinite && rawIdle >= 0) ? rawIdle : 0
    let interval = idle >= config.idleThreshold ? config.idleInterval : config.activeInterval
    let tolerance = interval * config.toleranceRatio
    currentInterval = interval
    return .poll(TimerSpec(interval: interval, tolerance: tolerance, fireAt: now().addingTimeInterval(interval)))
  }
}
