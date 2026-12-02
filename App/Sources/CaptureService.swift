import AppKit
import ClipCore
import CoreGraphics
import os

/// Polls `changeCount` adaptively (SPEC capture pipeline 1, DD-26, F043) and hands changes
/// to ClipCore off the main thread.
///
/// Uses `PollScheduler` to run one timer at 0.5 s while active (HID idle < 60 s) and 2 s
/// after 60 s idle, with ~20 % tolerance. Stops polling while the screen is locked or the
/// display/system is asleep, and performs one immediate poll when resuming on unlock or wake.
@MainActor
final class CaptureService {
  private let store: ClipStore
  private let scheduler: PollScheduler
  private let queue = DispatchQueue(label: "com.sunnybagal.orbit.capture", qos: .utility)
  private var timer: Timer?
  private var scheduledInterval: TimeInterval?
  private var workspaceObservers: [NSObjectProtocol] = []
  private var distributedObservers: [NSObjectProtocol] = []
  private var lastChangeCount: Int
  /// Called on the main thread after an item was stored, merged or touched.
  var onChange: (() -> Void)?
  /// Captures in flight, for Return to wait on (user story 28).
  let gate = PasteGate()
  /// Called on the main thread when a failed capture dropped a waiting Return.
  var onWaitingReturnDropped: (() -> Void)?

  // Privacy: log outcomes and counts only, never content (CLAUDE.md).
  private let log = Logger(subsystem: "com.sunnybagal.orbit", category: "capture")

  init(store: ClipStore) {
    self.store = store
    self.scheduler = PollScheduler(idleSeconds: Self.hidIdleSeconds)
    lastChangeCount = NSPasteboard.general.changeCount
  }

  func start() {
    guard !scheduler.isStarted else { return }
    installObservers()
    apply(scheduler.start())
  }

  func stop() {
    removeObservers()
    apply(scheduler.stop())
  }

  /// Opening the panel: capture a pending change now instead of waiting for the timer.
  func captureNow() { poll() }

  private static func hidIdleSeconds() -> TimeInterval {
    guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
    return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
  }

  private func installObservers() {
    let workspace = NSWorkspace.shared.notificationCenter
    let workspaceEvents: [(Notification.Name, Bool, PollScheduler.PauseReasons)] = [
      (NSWorkspace.screensDidSleepNotification, true, .displayAsleep),
      (NSWorkspace.screensDidWakeNotification, false, .displayAsleep),
      (NSWorkspace.willSleepNotification, true, .systemAsleep),
      (NSWorkspace.didWakeNotification, false, .systemAsleep),
      (NSWorkspace.sessionDidResignActiveNotification, true, .sessionInactive),
      (NSWorkspace.sessionDidBecomeActiveNotification, false, .sessionInactive),
    ]
    workspaceObservers = workspaceEvents.map { name, shouldPause, reason in
      workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          let action = shouldPause ? self.scheduler.pause(reason: reason) : self.scheduler.resume(reason: reason)
          self.apply(action)
        }
      }
    }

    let distributed = DistributedNotificationCenter.default()
    let lockEvents: [(Notification.Name, Bool)] = [
      (Notification.Name("com.apple.screenIsLocked"), true),
      (Notification.Name("com.apple.screenIsUnlocked"), false),
    ]
    distributedObservers = lockEvents.map { name, shouldPause in
      distributed.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          let action = shouldPause ? self.scheduler.pause(reason: .screenLocked) : self.scheduler.resume(reason: .screenLocked)
          self.apply(action)
        }
      }
    }
  }

  private func removeObservers() {
    let workspace = NSWorkspace.shared.notificationCenter
    workspaceObservers.forEach(workspace.removeObserver)
    workspaceObservers.removeAll()
    let distributed = DistributedNotificationCenter.default()
    distributedObservers.forEach(distributed.removeObserver)
    distributedObservers.removeAll()
  }

  private func apply(_ action: PollScheduler.Action) {
    if action.pollNow { poll() }
    switch action.schedule {
    case .paused:
      invalidateTimer()
    case .poll(let spec):
      guard timer == nil || scheduledInterval != spec.interval else { return }
      invalidateTimer()
      let timer = Timer(timeInterval: spec.interval, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          self.apply(self.scheduler.tick())
        }
      }
      timer.tolerance = spec.tolerance
      RunLoop.main.add(timer, forMode: .common)
      self.timer = timer
      self.scheduledInterval = spec.interval
    }
  }

  private func invalidateTimer() {
    timer?.invalidate()
    timer = nil
    scheduledInterval = nil
  }

  private func poll() {
    let pasteboard = NSPasteboard.general
    let count = pasteboard.changeCount
    guard count != lastChangeCount else { return }
    lastChangeCount = count
    // The frontmost app is only true for this changeCount. The snapshot is taken later on
    // the queue; if the pasteboard changed by then, ClipStore drops it and the next poll
    // captures the newer copy with its own frontmost app.
    let polled = PolledCapture(
      changeCount: count,
      context: CaptureContext(frontmostAppBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier, now: Date()))
    let store = self.store
    gate.captureStarted()
    queue.async { [weak self] in
      let snapshot = LivePasteboardSnapshot(NSPasteboard.general)
      let outcome: IngestOutcome?
      let failed: Bool
      do {
        outcome = try store.ingest(snapshot, polled: polled)
        failed = false
      } catch {
        Logger(subsystem: "com.sunnybagal.orbit", category: "capture")
          .error("ingest failed: \(String(describing: type(of: error)), privacy: .public)")
        outcome = nil
        failed = true
      }
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self else { return }
          // Every outcome finishes the capture, after the list has refreshed, so a waiting
          // Return sees the newest item. A failure drops a waiting Return instead.
          defer {
            if self.gate.captureFinished(failed: failed) == .droppedWaitingReturn { self.onWaitingReturnDropped?() }
          }
          if failed { return }
          switch outcome {
          case nil, .skipped(.changedDuringCapture)?:
            // The pasteboard moved on during this capture: capture the newer copy right away,
            // before this one finishes, so a waiting Return waits for it too.
            self.log.debug("dropped: pasteboard changed during capture")
            self.poll()
          case .skipped(let reason)?:
            self.log.debug("skipped: \(reason.rawValue, privacy: .public)")
          case .some:
            self.onChange?()
          }
        }
      }
    }
  }
}
