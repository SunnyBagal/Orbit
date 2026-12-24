import Foundation

/// Pause options exposed in the status bar menu (SPEC story 9, A024, issue 122).
public enum PauseDuration: String, CaseIterable, Equatable, Sendable {
  case untilResumed
  case fifteenMinutes
  case oneHour

  public var interval: TimeInterval? {
    switch self {
    case .untilResumed: nil
    case .fifteenMinutes: 15 * 60
    case .oneHour: 60 * 60
    }
  }

  public var menuTitle: String {
    switch self {
    case .untilResumed: "Until Resumed"
    case .fifteenMinutes: "15 Minutes"
    case .oneHour: "1 Hour"
    }
  }
}

/// Current capture pause state (SPEC stories 9–10, issue 122).
public enum PauseState: Equatable, Sendable {
  case active
  case pausedIndefinitely
  case pausedUntil(Date)

  public var isPaused: Bool {
    switch self {
    case .active: false
    case .pausedIndefinitely, .pausedUntil: true
    }
  }

  public var endDate: Date? {
    if case .pausedUntil(let date) = self { return date }
    return nil
  }
}

/// Cancellable handle returned by a single-shot pause end timer.
public protocol PauseTimerToken: AnyObject {
  func cancel()
}

private final class RunLoopPauseTimerToken: PauseTimerToken {
  private var timer: Timer?

  init(delay: TimeInterval, fire: @escaping () -> Void) {
    nonisolated(unsafe) let callback = fire
    let timer = Timer(timeInterval: max(0, delay), repeats: false) { _ in
      callback()
    }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  func cancel() {
    timer?.invalidate()
    timer = nil
  }

  deinit {
    timer?.invalidate()
  }
}

/// Controls Pause Capture (Until Resumed / 15 Minutes / 1 Hour) and Ignore Next Copy
/// (SPEC stories 9–10, A024, issue 122).
///
/// - Persists the pause state and optional end timestamp in `UserDefaults` so a relaunch
///   during an active pause stays paused (privacy first) and an expired pause resumes.
/// - Updates `ClipStore.settings.paused` and `ClipStore.settings.ignoreNextCopy` through
///   `ClipStore.update(settings:)` without clobbering other settings.
/// - Schedules at most one single-shot end timer for timed pauses (zero timers while active
///   or paused indefinitely; zero idle CPU).
public final class CapturePauseController {
  public static let pausedDefaultsKey = "OrbitCapturePaused"
  public static let pauseUntilDefaultsKey = "OrbitCapturePauseUntil"
  public static let ignoreNextDefaultsKey = "OrbitIgnoreNextCopy"

  public typealias TimerScheduler = (_ delay: TimeInterval, _ fire: @escaping () -> Void) -> any PauseTimerToken

  private let store: ClipStore
  private let defaults: UserDefaults
  private let now: () -> Date
  private let scheduleTimer: TimerScheduler
  private var activeTimer: (any PauseTimerToken)?
  private var timerGeneration: UInt64 = 0

  public private(set) var state: PauseState = .active

  /// A pause ran or Ignore Next Copy was on when Orbit last stopped. A pause can have ended since, and
  /// nobody can know whether a copy made meanwhile is older than its end.
  public let wasHoldingBack: Bool

  /// Invoked whenever `state` changes (pause started, duration updated, or resumed).
  public var onStateChange: ((PauseState) -> Void)?

  /// Benchmark launches have no pause controller and never restore or persist user pause keys.
  public static func forLaunch(
    store: ClipStore, benchmark: Bool, defaults: UserDefaults = .standard
  ) throws -> CapturePauseController? {
    guard benchmark else { return CapturePauseController(store: store, defaults: defaults) }
    try store.update(settings: {
      $0.paused = false
      $0.ignoreNextCopy = false
    })
    return nil
  }

  public init(
    store: ClipStore,
    defaults: UserDefaults = .standard,
    now: @escaping () -> Date = { Date() },
    scheduleTimer: TimerScheduler? = nil
  ) {
    self.store = store
    self.defaults = defaults
    self.now = now
    self.scheduleTimer = scheduleTimer ?? { delay, fire in RunLoopPauseTimerToken(delay: delay, fire: fire) }
    wasHoldingBack = Self.isHoldingBack(defaults)
    defaults.removeObject(forKey: Self.ignoreNextDefaultsKey)
    restorePersistedPause()
  }

  deinit {
    activeTimer?.cancel()
  }

  public var isPaused: Bool { state.isPaused }

  /// Pause or Ignore Next Copy was pressed. The store can follow later, behind a copy being saved.
  public static func isHoldingBack(_ defaults: UserDefaults) -> Bool {
    defaults.bool(forKey: pausedDefaultsKey) || defaults.bool(forKey: ignoreNextDefaultsKey)
  }

  /// Seconds remaining in a timed pause, or `nil` when active or paused indefinitely.
  public var timeRemaining: TimeInterval? {
    guard case .pausedUntil(let endDate) = state else { return nil }
    return max(0, endDate.timeIntervalSince(now()))
  }

  /// Whether Ignore Next Copy is currently armed in `ClipStore`.
  /// Reads `store.settings.ignoreNextCopy` directly because `ClipStore.ingest` atomically
  /// clears it when one copy is skipped.
  public var isIgnoringNextCopy: Bool {
    store.settings.ignoreNextCopy
  }

  /// Pauses capture for the chosen duration, persisting the state and scheduling a single-shot
  /// end timer when the duration is finite.
  public func pause(_ duration: PauseDuration) {
    cancelTimer()
    switch duration.interval {
    case nil:
      state = .pausedIndefinitely
      applyPausedToStore(true) // First: it looks for a copy made before the pause.
      persist(paused: true, endDate: nil)
    case let interval?:
      let endDate = now().addingTimeInterval(interval)
      state = .pausedUntil(endDate)
      applyPausedToStore(true)
      persist(paused: true, endDate: endDate)
      armTimer(until: endDate)
    }
    onStateChange?(state)
  }

  /// Resumes capture immediately, clearing any end timer and persisted pause state.
  public func resume() {
    let wasPaused = state.isPaused
    cancelTimer()
    state = .active
    clearPersistedPause()
    applyPausedToStore(false)
    if wasPaused {
      onStateChange?(state)
    }
  }

  /// Re-evaluates a timed pause against the current clock (e.g., on system wake or menu open).
  public func syncClock() {
    guard case .pausedUntil(let endDate) = state else { return }
    if now() >= endDate {
      resume()
    }
  }

  /// Sets whether the next copy should be ignored atomically via `ClipStore.update(settings:)`.
  public func setIgnoreNextCopy(_ enabled: Bool) {
    store.changeCapture { $0.ignoreNextCopy = enabled }
    persistIgnoreNext(enabled)
  }

  /// A copy or a drop may have used up Ignore Next Copy.
  public func ignoreNextMayBeUsed() { persistIgnoreNext(isIgnoringNextCopy) }

  private func persistIgnoreNext(_ enabled: Bool) {
    if enabled { defaults.set(true, forKey: Self.ignoreNextDefaultsKey) }
    else { defaults.removeObject(forKey: Self.ignoreNextDefaultsKey) }
  }

  /// Toggles Ignore Next Copy and returns the new armed state.
  @discardableResult
  public func toggleIgnoreNextCopy() -> Bool {
    let next = !isIgnoringNextCopy
    setIgnoreNextCopy(next)
    return next
  }

  /// Human-readable remaining time for a timed pause (e.g. `"15 min left"`, `"< 1 min left"`).
  public func formattedTimeRemaining() -> String? {
    guard let remaining = timeRemaining else { return nil }
    let minutes = Int(ceil(remaining / 60))
    if minutes <= 1 {
      return "< 1 min left"
    }
    return "\(minutes) min left"
  }

  private func restorePersistedPause() {
    guard defaults.bool(forKey: Self.pausedDefaultsKey) else {
      state = .active
      applyPausedToStore(false)
      return
    }
    if let timestamp = defaults.object(forKey: Self.pauseUntilDefaultsKey) as? Double {
      let endDate = Date(timeIntervalSince1970: timestamp)
      if endDate > now() {
        state = .pausedUntil(endDate)
        applyPausedToStore(true)
        armTimer(until: endDate)
      } else {
        state = .active
        clearPersistedPause()
        applyPausedToStore(false)
      }
    } else {
      state = .pausedIndefinitely
      applyPausedToStore(true)
    }
  }

  private func armTimer(until endDate: Date) {
    cancelTimer()
    let delay = max(0, endDate.timeIntervalSince(now()))
    timerGeneration &+= 1
    let generation = timerGeneration
    activeTimer = scheduleTimer(delay) { [weak self] in
      self?.handleTimerFired(generation: generation, expectedEndDate: endDate)
    }
  }

  private func handleTimerFired(generation: UInt64, expectedEndDate: Date) {
    guard generation == timerGeneration, case .pausedUntil(let currentEnd) = state, currentEnd == expectedEndDate else {
      return
    }
    let remaining = currentEnd.timeIntervalSince(now())
    if remaining <= 0 {
      resume()
    } else {
      armTimer(until: currentEnd)
    }
  }

  private func cancelTimer() {
    timerGeneration &+= 1
    activeTimer?.cancel()
    activeTimer = nil
  }

  private func applyPausedToStore(_ paused: Bool) {
    store.changeCapture { $0.paused = paused }
  }

  private func persist(paused: Bool, endDate: Date?) {
    defaults.set(paused, forKey: Self.pausedDefaultsKey)
    if let endDate {
      defaults.set(endDate.timeIntervalSince1970, forKey: Self.pauseUntilDefaultsKey)
    } else {
      defaults.removeObject(forKey: Self.pauseUntilDefaultsKey)
    }
  }

  private func clearPersistedPause() {
    defaults.removeObject(forKey: Self.pausedDefaultsKey)
    defaults.removeObject(forKey: Self.pauseUntilDefaultsKey)
  }
}
