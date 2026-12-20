import AppKit

struct HoverPreferences {
  var defaults: UserDefaults = .standard

  func isEnabled(hasNotch: Bool) -> Bool {
    defaults.object(forKey: key(hasNotch: hasNotch)) as? Bool ?? hasNotch
  }

  func setEnabled(_ enabled: Bool, hasNotch: Bool) {
    defaults.set(enabled, forKey: key(hasNotch: hasNotch))
  }

  private func key(hasNotch: Bool) -> String {
    hasNotch ? "OrbitOpenOnHoverNotched" : "OrbitOpenOnHoverUnnotched"
  }
}

@MainActor
final class HoverInteraction {
  private(set) var dwell: TimeInterval
  private let leaveDelay: TimeInterval
  private let pointerLocation: () -> NSPoint
  private let onLeave: () -> Void
  private var timer: Timer?
  private var pendingNotch: NSRect?
  private var activeGeometry: NotchGeometry?
  /// Extra screen area that counts as inside the hover union, such as the open side preview.
  var extraRegion: NSRect?
  var railRegion: NSRect?
  private var switchOrigin: NSPoint?
  private var movementMonitor: Any?
  private var localMovementMonitor: Any?

  // Shrinking a panel can move the rail away from a stationary click. Ignore the
  // synthetic exit, then track real motion until the pointer reaches the new panel.
  func waitForPointerMovement() {
    cancelTimer()
    endTransition()
    guard let geometry = activeGeometry else { return }
    let origin = pointerLocation()
    guard !contains(origin, in: geometry) else { return }
    switchOrigin = origin
    localMovementMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown]) { [weak self] event in
      MainActor.assumeIsolated {
        if let self { self.pointerCrossedBoundary(at: self.pointerLocation()) }
      }
      return event
    }
    movementMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown]) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.pointerCrossedBoundary(at: self.pointerLocation())
      }
    }
  }

  private func endTransition() {
    if let localMovementMonitor { NSEvent.removeMonitor(localMovementMonitor) }
    localMovementMonitor = nil
    if let movementMonitor { NSEvent.removeMonitor(movementMonitor) }
    movementMonitor = nil
    switchOrigin = nil
  }

  init(dwell: TimeInterval = 0.2, leaveDelay: TimeInterval = 0.3,
       pointerLocation: @escaping () -> NSPoint = { NSEvent.mouseLocation },
       onLeave: @escaping () -> Void) {
    self.dwell = dwell
    self.leaveDelay = leaveDelay
    self.pointerLocation = pointerLocation
    self.onLeave = onLeave
  }

  func updateDwell(_ delay: TimeInterval) {
    guard dwell != delay else { return }
    dwell = delay
    if pendingNotch != nil { cancelTimer() }
  }

  func enterNotch(_ notch: NSRect, onDwell: @escaping @MainActor () -> Void) {
    guard activeGeometry == nil, pendingNotch != notch else { return }
    cancelTimer()
    pendingNotch = notch
    schedule(after: dwell) { interaction in
      interaction.cancelTimer()
      if notch.contains(interaction.pointerLocation()) { onDwell() }
    }
  }

  func pointerCrossedBoundary(at point: NSPoint) {
    guard let geometry = activeGeometry else {
      if let pendingNotch, !pendingNotch.contains(point) { cancelTimer() }
      return
    }
    if let origin = switchOrigin {
      if contains(point, in: geometry) {
        endTransition()
      } else if abs(point.x - origin.x) < 3 && abs(point.y - origin.y) < 3 {
        return
      } else if let railRegion, point.y > origin.y && point.y < railRegion.minY &&
                  point.x >= min(origin.x, railRegion.minX) && point.x <= max(origin.x, railRegion.maxX) {
        cancelTimer()
        return
      } else {
        endTransition()
      }
    }
    if contains(point, in: geometry) {
      cancelTimer()
    } else if timer == nil {
      schedule(after: leaveDelay) { interaction in
        interaction.cancelTimer()
        let point = interaction.pointerLocation()
        guard !interaction.contains(point, in: geometry) else { return }
        // No tracking view owns the air between windows. If the pointer
        // pauses there, observe its next motion so a lateral exit still closes.
        if let rail = interaction.railRegion,
           point.x >= rail.minX, point.x < rail.maxX,
           point.y >= rail.maxY, point.y < geometry.shellRect.minY {
          interaction.waitForPointerMovement()
          return
        }
        interaction.stop()
        interaction.onLeave()
      }
    }
  }

  private func contains(_ point: NSPoint, in geometry: NotchGeometry) -> Bool {
    geometry.containsHoverPoint(point) || railRegion?.contains(point) == true || extraRegion?.contains(point) == true
  }

  func beginHover(in geometry: NotchGeometry) {
    cancelTimer()
    endTransition()
    activeGeometry = geometry
  }

  func stop() {
    cancelTimer()
    endTransition()
    activeGeometry = nil
  }

  private func cancelTimer() {
    timer?.invalidate()
    timer = nil
    pendingNotch = nil
  }

  private func schedule(after delay: TimeInterval, action: @escaping @MainActor (HoverInteraction) -> Void) {
    let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        if let self { action(self) }
      }
    }
    self.timer = timer
    RunLoop.main.add(timer, forMode: .common)
  }
}

/// Observes only enter/exit events for its window and lets the panel's controls handle clicks.
final class HoverTrackingView: NSView {
  var onBoundary: ((NSPoint, Bool) -> Void)?
  private var hoverArea: NSTrackingArea?

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let hoverArea { removeTrackingArea(hoverArea) }
    let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                              owner: self, userInfo: nil)
    hoverArea = area
    addTrackingArea(area)
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func mouseEntered(with event: NSEvent) { report(event, entered: true) }
  override func mouseExited(with event: NSEvent) { report(event, entered: false) }

  private func report(_ event: NSEvent, entered: Bool) {
    if let window { onBoundary?(window.convertPoint(toScreen: event.locationInWindow), entered) }
  }
}
