import AppKit
import ClipCore
import os

/// Polls `changeCount` and hands changes to ClipCore off the main thread.
///
/// Walking skeleton: fixed 0.5 s poll with ~20 % tolerance (copy-exactly #15).
/// The adaptive idle backoff and lock/sleep pause (DD-26) come in a later slice.
@MainActor
final class CaptureService {
  private let store: ClipStore
  private let queue = DispatchQueue(label: "com.sunnybagal.orbit.capture", qos: .utility)
  private var timer: Timer?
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
    lastChangeCount = NSPasteboard.general.changeCount
  }

  func start() {
    let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.poll() }
    }
    timer.tolerance = 0.1
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  /// Opening the panel: capture a pending change now instead of waiting for the timer.
  func captureNow() { poll() }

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
