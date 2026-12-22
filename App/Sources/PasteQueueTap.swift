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

  /// One ⌘V. Whoever comes first settles it: the queue by claiming it, or the tap by giving up.
  final class Turn: @unchecked Sendable {
    private enum State { case open, claimed, expired }
    private let lock = NSLock()
    private let decided = DispatchSemaphore(value: 0)
    private var state = State.open
    private var takes = true

    /// `false` once the tap has given up and taken the press away: write nothing for it.
    func claim() -> Bool { lock.withLock { if state == .open { state = .claimed }; return state == .claimed } }

    func finish(takesPress: Bool) {
      lock.withLock { takes = takesPress }
      decided.signal()
    }

    /// Whether to take the press away. A press nobody decided in time is taken: letting it through
    /// would paste the previous item again.
    func wait(_ limit: TimeInterval) -> Bool {
      if decided.wait(timeout: .now() + limit) == .success { return lock.withLock { takes } }
      let claimed = lock.withLock { if state == .open { state = .expired }; return state == .claimed }
      guard claimed, decided.wait(timeout: .now() + limit) == .success else { return true }
      return lock.withLock { takes }
    }
  }

  /// Longer than the queue itself makes a press wait, for a main thread that is busy.
  private static let limit: TimeInterval = 0.6

  private let decide: @MainActor (Key, Turn) async -> Bool
  /// macOS switched the tap off and it could not be switched on again.
  private let onLost: @MainActor () -> Void
  private let lock = NSLock()
  private var keyCode: Int64 = 0
  private var tap: CFMachPort?
  private var loop: CFRunLoop?

  init(onLost: @escaping @MainActor () -> Void, decide: @escaping @MainActor (Key, Turn) async -> Bool) {
    self.onLost = onLost
    self.decide = decide
  }

  var isRunning: Bool { lock.withLock { tap != nil } }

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
    let turn = Turn()
    Task { @MainActor [decide] in turn.finish(takesPress: await decide(key, turn)) }
    return turn.wait(Self.limit)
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
