import AppKit
import os

/// Sees key presses while "Paste with ⌘V" is on, for one question: is this ⌘V? Every other key
/// goes straight on; nothing about it is kept, counted or logged. The queue decides about ⌘V.
///
/// It listens on its own thread, because a second ⌘V can come before the app has read the first
/// item. That press then waits here for a moment. macOS holds the keys typed after it meanwhile,
/// so they still arrive in the order they were typed, and the main thread stays free to hand the
/// first item over.
final class PasteQueueTap: @unchecked Sendable {
  enum Key: Equatable, Sendable { case press, repeated }

  /// What becomes of one ⌘V.
  enum Answer: Sendable {
    /// The app gets it, with the next clip on the clipboard.
    case paste
    /// It is taken away from the app, and a note says so.
    case take
    /// It isn't the queue's: the app gets an ordinary ⌘V.
    case normal
  }

  /// One ⌘V. Whoever comes first settles it: the queue by answering, or the tap by giving up.
  final class Turn: @unchecked Sendable {
    private enum State { case open, claimed, answered(Answer), expired }
    private let lock = NSLock()
    private let decided = DispatchSemaphore(value: 0)
    private var state = State.open

    /// `false` once the tap has given up and taken the press away: write nothing for it.
    func claim() -> Bool {
      lock.withLock {
        guard case .open = state else { return false }
        state = .claimed
        return true
      }
    }

    /// `false` when the tap has given up: the app never got this press, whatever the answer.
    func finish(_ answer: Answer) -> Bool {
      let inTime = lock.withLock {
        if case .expired = state { return false }
        state = .answered(answer)
        return true
      }
      decided.signal()
      return inTime
    }

    /// Waits once. A press nobody answered in time is taken: letting it through would paste the
    /// previous item again.
    func wait(_ limit: TimeInterval) -> Answer {
      _ = decided.wait(timeout: .now() + limit)
      return lock.withLock {
        if case .answered(let answer) = state { return answer }
        state = .expired
        return .take
      }
    }
  }

  /// The longest a press holds the keyboard. Longer than the queue itself makes a press wait, for
  /// a main thread that is busy.
  private static let limit: TimeInterval = 0.6

  private let decide: @MainActor (Turn) async -> PasteQueueTap.Answer
  /// The tap gave up on a press and took it, before this answer came.
  private let onMissed: @MainActor (PasteQueueTap.Answer) -> Void
  /// macOS switched the tap off and it could not be switched on again.
  private let onLost: @MainActor () -> Void
  private let lock = NSLock()
  private var keyCode: Int64 = 0
  /// What a held key's repeats do: go on after an ordinary ⌘V, otherwise nothing.
  private var dropsRepeats = true
  private var droppedAt: TimeInterval = 0
  private var tap: CFMachPort?
  private var loop: CFRunLoop?

  init(onLost: @escaping @MainActor () -> Void, onMissed: @escaping @MainActor (Answer) -> Void,
       decide: @escaping @MainActor (Turn) async -> Answer) {
    self.onLost = onLost
    self.onMissed = onMissed
    self.decide = decide
  }

  var isRunning: Bool { lock.withLock { tap != nil } }
  /// When a held key last tried to repeat, in system uptime.
  var lastDrop: TimeInterval { lock.withLock { droppedAt } }

  /// The key that types V with ⌘ in the current layout.
  func use(_ code: CGKeyCode) { lock.withLock { keyCode = Int64(code) } }

  /// `false` when macOS refuses the tap (no Accessibility access). Never prompts.
  func start() -> Bool {
    #if ORBIT_GUARDED_PROBE
    // The isolated host feeds synthetic events to received(_:_:). Never query trust or listen globally.
    return false
    #else
    guard !isRunning else { return true }
    guard AXIsProcessTrusted() else { return false }
    let callback: CGEventTapCallBack = { _, type, event, info in
      guard let info else { return Unmanaged.passUnretained(event) }
      let taken = Unmanaged<PasteQueueTap>.fromOpaque(info).takeUnretainedValue().received(type, event)
      return taken ? nil : Unmanaged.passUnretained(event)
    }
    guard let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
      eventsOfInterest: CGEventMask(1) << CGEventType.keyDown.rawValue, callback: callback,
      userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
    lock.withLock { self.tap = tap }
    nonisolated(unsafe) let port = tap
    // The thread keeps this object alive until the port is gone, so the callback's pointer holds.
    let thread = Thread { [self] in
      let source = CFMachPortCreateRunLoopSource(nil, port, 0)
      CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
      let wanted = lock.withLock { () -> Bool in
        guard self.tap === port else { return false }
        loop = CFRunLoopGetCurrent()
        return true
      }
      while wanted, CFMachPortIsValid(port) { CFRunLoopRunInMode(.defaultMode, 3600, false) }
      CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
    }
    thread.name = "com.sunnybagal.orbit.paste-queue"
    thread.qualityOfService = .userInteractive
    thread.start()
    return true
    #endif
  }

  func stop() {
    let (tap, loop) = lock.withLock { () -> (CFMachPort?, CFRunLoop?) in
      defer { self.tap = nil; self.loop = nil }
      return (self.tap, self.loop)
    }
    guard let tap else { return }
    CGEvent.tapEnable(tap: tap, enable: false)
    CFMachPortInvalidate(tap)
    if let loop { CFRunLoopStop(loop) }
  }

  /// Returns `true` to take the key away from the app in front.
  func received(_ type: CGEventType, _ event: CGEvent) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      if let tap = lock.withLock({ tap }) {
        CGEvent.tapEnable(tap: tap, enable: true)
        if !CGEvent.tapIsEnabled(tap: tap) { DispatchQueue.main.async { [onLost] in MainActor.assumeIsolated { onLost() } } }
      }
      return false
    }
    guard type == .keyDown, let key = Self.key(event, pasteKey: lock.withLock { keyCode }) else { return false }
    // One press pastes one item, however long it is held, so its repeats have nothing to wait for.
    if key == .repeated {
      return lock.withLock {
        if dropsRepeats { droppedAt = ProcessInfo.processInfo.systemUptime }
        return dropsRepeats
      }
    }
    let turn = Turn()
    Task { @MainActor [decide, onMissed] in
      let answer = await decide(turn)
      if !turn.finish(answer), answer != .take { onMissed(answer) }
    }
    let answer = turn.wait(Self.limit)
    lock.withLock { dropsRepeats = answer != .normal }
    return answer == .take
  }

  /// Plain ⌘V from the person's keyboard, or nil. A ⌘V that a program posts, Orbit included, pastes
  /// what that program put on the clipboard, so it isn't the queue's.
  static func key(_ event: CGEvent, pasteKey: Int64) -> Key? {
    guard event.getIntegerValueField(.keyboardEventKeycode) == pasteKey,
          event.flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn]) == .maskCommand,
          event.getIntegerValueField(.eventSourceUnixProcessID) == 0,
          event.getIntegerValueField(.eventSourceUserData) != Paster.postedMark else { return nil }
    return event.getIntegerValueField(.keyboardEventAutorepeat) == 0 ? .press : .repeated
  }
}
