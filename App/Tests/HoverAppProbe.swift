import AppKit

/// A standalone AppKit probe using in-process pointer positions and disposable preferences.
@main
@MainActor
enum HoverAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try verifyPreferences()
      try await verifyHover()
    } catch {
      print("Hover probe failed: \(error)")
      exit(1)
    }
  }

  static func verifyPreferences() throws {
    let suite = "orbit-hover-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else {
      throw Failure(description: "Could not create disposable preferences")
    }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = HoverPreferences(defaults: defaults)
    try require(settings.isEnabled(hasNotch: true), "A notched display should default to enabled")
    try require(!settings.isEnabled(hasNotch: false), "A non-notched display should default to disabled")
    settings.setEnabled(false, hasNotch: true)
    settings.setEnabled(true, hasNotch: false)
    let reloaded = HoverPreferences(defaults: defaults)
    try require(!reloaded.isEnabled(hasNotch: true) && reloaded.isEnabled(hasNotch: false),
                "Overrides should persist independently for the two display types")
    print("Hover preferences: both defaults and independent overrides passed.")
  }

  static func verifyHover() async throws {
    let geometry = NotchGeometry(screenFrame: CGRect(x: -1600, y: 800, width: 1600, height: 1000),
                                 menuBarHeight: 32, notchWidth: 200)
    let notch = center(of: geometry.notchRect)
    let left = center(of: geometry.leftPanelRect)
    let right = center(of: geometry.rightPanelRect)
    // The point where the two flush panels meet, and the pixel either side of it.
    let seam = CGPoint(x: geometry.rightPanelRect.minX, y: left.y)
    let seamLeft = CGPoint(x: seam.x - 0.5, y: seam.y)
    let underNotch = CGPoint(x: notch.x, y: geometry.notchRect.minY - 1)
    let outside = CGPoint(x: 2, y: seam.y)
    try require(geometry.leftPanelRect.size == NotchGeometry.defaultPanelSize &&
                geometry.leftPanelRect.width == 440 && geometry.leftPanelRect.height == 720,
                "Default panels should keep 440 pt width and doubled 720 pt height")
    let shortScreen = NotchGeometry(screenFrame: CGRect(x: 0, y: 0, width: 1280, height: 600),
                                    menuBarHeight: 32, notchWidth: 200)
    try require(shortScreen.leftPanelRect.height == 544 && shortScreen.leftPanelRect.minY >= 24,
                "Short-screen panel height did not clamp cleanly inside the display")
    try require(geometry.leftPanelRect.maxX == geometry.rightPanelRect.minX &&
                geometry.leftPanelRect.maxY == geometry.rightPanelRect.maxY &&
                geometry.leftPanelRect.size == geometry.rightPanelRect.size,
                "The panels are not flush side by side with the same top edge")
    try require(abs(seam.x - geometry.notchRect.midX) <= 0.5 &&
                abs(geometry.panelsRect.midX - geometry.screenFrame.midX) <= 0.5,
                "The flush panels are not centred under the notch")
    try require(geometry.rightPanelRect.maxY == geometry.notchRect.minY,
                "The panels do not hang directly from the notch")
    // The shape also covers the menu bar beside the notch, up to the screen's edge.
    let strip = [CGPoint(x: geometry.panelsRect.minX + 1, y: geometry.notchRect.midY),
                 CGPoint(x: geometry.panelsRect.maxX - 1, y: geometry.screenFrame.maxY - 1)]
    try require(strip.allSatisfy(geometry.containsHoverPoint), "The hover union omitted the strip above the panels")
    try require([notch, seam, seamLeft, underNotch, left, right].allSatisfy(geometry.containsHoverPoint),
                "The hover union omitted a panel, the seam or the notch on the offset display")
    try require(!geometry.containsHoverPoint(outside), "The hover union extends past its supported rectangles")
    try require(!geometry.containsHoverPoint(CGPoint(x: geometry.panelsRect.maxX + 1, y: seam.y)) &&
                !geometry.containsHoverPoint(CGPoint(x: seam.x, y: geometry.panelsRect.minY - 1)),
                "The hover union extends past the panels")

    var pointer = notch
    var opened = 0
    var closed = 0
    let hover = HoverInteraction(dwell: 0.05, leaveDelay: 0.08, pointerLocation: { pointer }) { closed += 1 }
    let enter: () -> Void = {
      hover.enterNotch(geometry.notchRect) {
        opened += 1
        hover.beginHover(in: geometry)
      }
    }
    enter()
    pointer = outside
    hover.pointerCrossedBoundary(at: pointer)
    try await Task.sleep(for: .milliseconds(100))
    try require(opened == 0, "A pass over the notch opened the panels")

    pointer = notch
    enter()
    try await eventually("A sustained dwell did not open the panels") { opened == 1 }
    for position in [left, seamLeft, seam, right, underNotch] {
      pointer = position
      hover.pointerCrossedBoundary(at: pointer)
      try await Task.sleep(for: .milliseconds(110))
      try require(closed == 0, "The panels closed while crossing their hover union")
    }
    pointer = outside
    hover.pointerCrossedBoundary(at: pointer)
    pointer = seam
    hover.pointerCrossedBoundary(at: pointer)
    try await Task.sleep(for: .milliseconds(110))
    try require(closed == 0, "Reentry failed to cancel the pending close")
    pointer = outside
    hover.pointerCrossedBoundary(at: pointer)
    try require(closed == 0, "Leaving the union closed the panels immediately")
    try await eventually("Staying outside did not close the hover panels") { closed == 1 }

    hover.beginHover(in: geometry)
    hover.pointerCrossedBoundary(at: outside)
    hover.stop()  // The hotkey promotes a hover session to keyboard mode.
    try await Task.sleep(for: .milliseconds(110))
    try require(closed == 1, "The old hover timer closed the keyboard panels")

    // N1: counting only the strip's exact width dismisses both diagonal approaches.
    let rail = NSRect(x: seam.x - 160, y: geometry.panelsRect.minY - 51, width: 320, height: 41)
    hover.railRegion = rail
    hover.beginHover(in: geometry)
    for edge in [rail.minX - 32, rail.maxX + 32] {
      pointer = CGPoint(x: edge, y: rail.maxY + 5)
      hover.pointerCrossedBoundary(at: pointer)
      try await Task.sleep(for: .milliseconds(130))
      try require(closed == 1, "N1 diagonal pause beside the rail closed the notch")
      pointer = center(of: rail)
      hover.pointerCrossedBoundary(at: pointer)
    }
    // A shorter page moved the strip up. A small initial dip must not end the approach.
    pointer = CGPoint(x: rail.midX, y: rail.minY - 90)
    hover.waitForPointerMovement()
    pointer.y -= 6
    hover.pointerCrossedBoundary(at: pointer)
    pointer.y += 30
    hover.pointerCrossedBoundary(at: pointer)
    try await Task.sleep(for: .milliseconds(130))
    try require(closed == 1, "N1 slight reversal lost the moving rail")
    pointer = center(of: rail)
    hover.pointerCrossedBoundary(at: pointer)
    pointer = CGPoint(x: rail.minX - 32, y: rail.maxY + 5)
    hover.pointerCrossedBoundary(at: pointer)
    try await Task.sleep(for: .milliseconds(130))
    pointer.x = geometry.panelsRect.minX - 30
    hover.pointerCrossedBoundary(at: pointer)
    try await eventually("N1 lateral exit from the gap left the notch open") { closed == 2 }
    hover.railRegion = nil

    let panel = OrbitPanel.make(frame: geometry.rightPanelRect, background: .defaultStyle, edge: .right)
    let leftPanel = OrbitPanel.make(frame: geometry.leftPanelRect, background: .defaultStyle, edge: .left)
    try verifySeam(left: leftPanel, right: panel)
    let tracker = OrbitPanel.trackingWindow(frame: geometry.notchRect)
    for window in [panel, leftPanel, tracker] {
      try require(!window.canBecomeKey && !window.canBecomeMain, "A hover window can acquire focus")
      try require(window.styleMask.contains(.nonactivatingPanel), "A hover window can activate the app")
      try require(window.collectionBehavior.contains([.fullScreenAuxiliary, .canJoinAllApplications]),
                  "A hover window is missing its full-screen behavior")
    }
    // Panels follow the user to the active Space on every open; the notch trigger is on every Space.
    for window in [panel, leftPanel] {
      try require(window.collectionBehavior.contains(.moveToActiveSpace) && !window.collectionBehavior.contains(.canJoinAllSpaces),
                  "A history panel can be left pinned to another Space")
    }
    try require(tracker.collectionBehavior.contains(.canJoinAllSpaces), "The notch trigger is not on every Space")
    panel.acceptsKeyboard = true
    try require(panel.canBecomeKey && !tracker.canBecomeKey, "Keyboard promotion changed the wrong window")
    try verifyTrackingView(in: tracker)
    print("Hover interaction: flush geometry, dwell cancellation, seam traversal, delayed close, promotion and window policy passed.")
  }

  /// Outer bottom corners curved, every other edge flat, one hairline on the text panel's inner edge.
  static func verifySeam(left: OrbitPanel, right: OrbitPanel) throws {
    for (panel, isLeft) in [(left, true), (right, false)] {
      guard let path = (panel.contentView?.layer?.mask as? CAShapeLayer)?.path else {
        throw Failure(description: "A panel is not clipped to the notch shape")
      }
      let size = panel.frame.size
      let outer = isLeft ? 4 : size.width - 4
      let inner = isLeft ? size.width - 0.5 : 0.5
      try require(!path.contains(CGPoint(x: outer, y: 4)), "A panel's outer bottom corner is square")
      try require([CGPoint(x: inner, y: 0.5), CGPoint(x: inner, y: size.height - 0.5),
                   CGPoint(x: isLeft ? 0.5 : size.width - 0.5, y: size.height - 0.5)].allSatisfy { path.contains($0) },
                  "The flush panels round a corner that meets the shape or each other")
    }
    let seams = right.contentView?.subviews.filter { $0.identifier?.rawValue == "seam" } ?? []
    try require(seams.count == 1 && seams[0].frame.minX == 0 && seams[0].frame.width == 1 &&
                seams[0].frame.height == right.frame.height, "The text panel lacks its hairline seam")
    try require(left.contentView?.subviews.contains { $0.identifier?.rawValue == "seam" } == false,
                "The seam was drawn twice")
  }

  static func verifyTrackingView(in window: NSWindow) throws {
    guard let view = window.contentView as? HoverTrackingView else {
      throw Failure(description: "The transparent window omitted the hover tracking view")
    }
    view.updateTrackingAreas()
    let options = view.trackingAreas.first?.options
    try require(options?.contains([.activeAlways, .mouseEnteredAndExited, .inVisibleRect]) == true,
                "Tracking should follow the view's size and work while the app is inactive")
    let position = NSPoint(x: 2, y: 2)
    var boundary: (NSPoint, Bool)?
    view.onBoundary = { boundary = ($0, $1) }
    defer { view.onBoundary = nil }
    guard let event = NSEvent.enterExitEvent(with: .mouseEntered, location: position, modifierFlags: [],
      timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, trackingNumber: 1,
      userData: nil) else {
      throw Failure(description: "Could not construct an in-process tracking event")
    }
    view.mouseEntered(with: event)
    try require(boundary?.0 == window.convertPoint(toScreen: position) && boundary?.1 == true,
                "The tracking view did not report the boundary in screen coordinates")
    try require(view.hitTest(position) == nil, "The tracking view intercepted a control's mouse event")
  }

  static func center(of rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func eventually(_ message: String, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while !condition() {
      try require(ContinuousClock.now < deadline, message)
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}
