import AppKit

/// Trackpad pinches and two-finger double taps for a window of an app that isn't active.
///
/// macOS sends those gestures to the active app, and `NSEvent` global monitors never report them
/// (measured: none, while an event tap saw about two thousand gesture events). So this is an event
/// tap that asks for the gesture event type alone: it never sees keys, clicks or pointer moves. It
/// uses the Accessibility access Orbit already has for pasting, and runs only while in use.
@MainActor
final class TrackpadGestureTap {
  /// `kCGEventGesture`, which Core Graphics doesn't name. `NSEvent` tells the kinds apart.
  nonisolated static let eventType: UInt32 = 29

  /// Return `true` to take the gesture, so the app under the window doesn't zoom as well.
  private let handle: (NSEvent) -> Bool
  private var tap: CFMachPort?
  private var source: CFRunLoopSource?

  init(handle: @escaping (NSEvent) -> Bool) { self.handle = handle }

  var isRunning: Bool { tap != nil }

  /// `false` when macOS refuses the tap (no Accessibility access). Never prompts.
  func start() -> Bool {
    #if ORBIT_GUARDED_PROBE
    // The isolated host feeds synthetic events to received(_:_:). Never query trust or listen globally.
    return false
    #else
    guard tap == nil else { return true }
    guard AXIsProcessTrusted() else { return false }
    let callback: CGEventTapCallBack = { _, type, event, info in
      guard let info else { return Unmanaged.passUnretained(event) }
      // The source is on the main run loop, so this is the main thread.
      let taken = MainActor.assumeIsolated {
        Unmanaged<TrackpadGestureTap>.fromOpaque(info).takeUnretainedValue().received(type, event)
      }
      return taken ? nil : Unmanaged.passUnretained(event)
    }
    guard let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
      eventsOfInterest: CGEventMask(1) << Self.eventType, callback: callback,
      userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
    let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    self.tap = tap
    self.source = source
    return true
    #endif
  }

  /// Must run before this object goes away: the tap holds an unretained pointer to it.
  func stop() {
    guard let tap else { return }
    CGEvent.tapEnable(tap: tap, enable: false)
    if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    CFMachPortInvalidate(tap)
    self.tap = nil
    source = nil
  }

  func received(_ type: CGEventType, _ event: CGEvent) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
      return false
    }
    guard type.rawValue == Self.eventType, let gesture = NSEvent(cgEvent: event),
          gesture.type == .magnify || gesture.type == .smartMagnify else { return false }
    return handle(gesture)
  }
}
