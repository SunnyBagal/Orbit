import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

@main
@MainActor
enum ChurnLeaksDriver {
  private struct DriverFailure: Error {
    let message: String
    init(_ message: String) { self.message = message }
  }

  private struct Hotkey: Decodable {
    let carbonKeyCode: Int
    let carbonModifiers: Int

    var flags: CGEventFlags {
      var flags: CGEventFlags = []
      if carbonModifiers & cmdKey != 0 { flags.insert(.maskCommand) }
      if carbonModifiers & controlKey != 0 { flags.insert(.maskControl) }
      if carbonModifiers & optionKey != 0 { flags.insert(.maskAlternate) }
      if carbonModifiers & shiftKey != 0 { flags.insert(.maskShift) }
      return flags
    }
  }

  static func main() {
    do {
      let args = CommandLine.arguments
      guard args.count == 4, args[1] == "--owner-run",
            let pid = pid_t(args[2]), let cycles = Int(args[3]), cycles > 0 else {
        throw DriverFailure("owner-run, Orbit PID and cycle count required")
      }
      FileHandle.standardError.write(Data("B02/B12 opens and closes the running Orbit panels using real keyboard, pointer and scroll input on a seeded store.\n".utf8))
      guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
        throw DriverFailure("Accessibility for the terminal is required")
      }
      guard NSRunningApplication(processIdentifier: pid)?.executableURL?.path
              == "/Applications/Orbit.app/Contents/MacOS/Orbit" else {
        throw DriverFailure("the installed Orbit is not running at the requested PID")
      }
      try churn(pid: pid, cycles: cycles)
    } catch let error as DriverFailure {
      FileHandle.standardError.write(Data("churn: \(error.message)\n".utf8))
      exit(1)
    } catch {
      FileHandle.standardError.write(Data("churn: could not decode the configured hotkey\n".utf8))
      exit(1)
    }
  }

  private static func churn(pid: pid_t, cycles: Int) throws {
    let domain = "com.sunnybagal.orbit" as CFString
    let saved = CFPreferencesCopyAppValue("KeyboardShortcuts_OrbitOpenHistory" as CFString, domain)
    let hotkey: Hotkey
    if let encoded = saved as? String {
      hotkey = try JSONDecoder().decode(Hotkey.self, from: Data(encoded.utf8))
    } else if saved == nil {
      hotkey = Hotkey(carbonKeyCode: kVK_ANSI_V, carbonModifiers: controlKey | cmdKey)
    } else {
      throw DriverFailure("Orbit's hotkey is disabled")
    }
    guard let hotkeyCode = CGKeyCode(exactly: hotkey.carbonKeyCode),
          let primary = NSScreen.screens.first else {
      throw DriverFailure("a display and a valid Orbit hotkey are required")
    }
    let screens = NSScreen.screens
    let candidates = screens.filter { $0.safeAreaInsets.top > 0 } + screens.filter { $0.safeAreaInsets.top == 0 }
    guard let screen = candidates.first(where: { screen in
      let notched = screen.safeAreaInsets.top > 0
      let key = notched ? "OrbitOpenOnHoverNotched" : "OrbitOpenOnHoverUnnotched"
      return CFPreferencesCopyAppValue(key as CFString, domain) as? Bool ?? notched
    }) else {
      throw DriverFailure("enable Open on Hover on a test display")
    }

    let top = primary.frame.height - screen.frame.maxY
    let barHeight = max(screen.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY,
                        NSStatusBar.system.thickness)
    let hover = CGPoint(x: screen.frame.midX, y: top + barHeight / 2)
    let away = CGPoint(x: screen.frame.midX, y: top + screen.frame.height - 40)
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    guard panelWindows(pid)?.isEmpty == true else { throw DriverFailure("could not confirm both panels were closed") }
    try move(to: away)
    defer { try? move(to: away) }

    for hoverOpen in [false, true] {
      for _ in 0..<cycles {
        if hoverOpen { try move(to: hover) }
        else { try key(hotkeyCode, flags: hotkey.flags) }
        guard let panels = wait(4, until: {
          panelWindows(pid).flatMap { PanelFrames.find(in: $0, statusLayer: panelLayer) }
        }) else {
          throw DriverFailure(hoverOpen ? "hover did not open both panels" : "hotkey did not open both panels")
        }

        try scroll(panels.images.center, app: app)
        try scroll(panels.text.center, app: app)
        try move(to: away)
        if !hoverOpen { try key(CGKeyCode(kVK_Escape), to: pid) }
        guard wait(2, until: { panelWindows(pid)?.isEmpty == true ? true : nil }) != nil else {
          throw DriverFailure("both panels did not close")
        }
      }
    }
  }

  /// The shape behind the panels is at the status-bar level, the panels one above it
  /// (`OrbitPanel.contentLevel`). Closed means neither is left.
  private static let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
  private static let panelLayer = statusLayer + 1

  private static func panelWindows(_ pid: pid_t) -> [WindowInfo]? {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
    return windows.compactMap { info in
      guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
            let layer = info[kCGWindowLayer as String] as? Int, layer == statusLayer || layer == panelLayer,
            let number = info[kCGWindowNumber as String] as? Int,
            let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
            let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
            bounds.width >= 300, bounds.height >= 200 else { return nil }
      return WindowInfo(number: number, layer: layer, bounds: bounds)
    }
  }

  private static func key(_ code: CGKeyCode, flags: CGEventFlags = [], to pid: pid_t? = nil) throws {
    let source = CGEventSource(stateID: .combinedSessionState)
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
      throw DriverFailure("could not create a keystroke")
    }
    for event in [down, up] {
      event.flags = flags
      if let pid { event.postToPid(pid) }
      else { event.post(tap: .cgSessionEventTap) }
    }
  }

  private static func move(to point: CGPoint) throws {
    guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point,
                              mouseButton: .left) else { throw DriverFailure("could not move the pointer") }
    event.post(tap: .cghidEventTap)
  }

  private static func scroll(_ point: CGPoint, app: AXUIElement) throws {
    try move(to: point)
    var position = scrollPosition(at: point, app: app)
    var remaining = 3
    if position == nil {
      // A wheel pulse can reveal an overlay scrollbar before we read its position.
      try wheel(-120, at: point)
      remaining -= 1
      position = wait(1, until: { scrollPosition(at: point, app: app) })
    }
    guard let before = position else {
      throw DriverFailure("a panel has no readable scrollbar; use the loaded fixture")
    }
    let delta: Int32 = before > 0.75 ? 120 : -120
    for _ in 0..<remaining {
      try wheel(delta, at: point)
      Thread.sleep(forTimeInterval: 0.06)
    }
    guard wait(1, until: {
      scrollPosition(at: point, app: app).flatMap { abs($0 - before) > 0.0001 ? true : nil }
    }) != nil else { throw DriverFailure("a panel did not scroll") }
  }

  private static func wheel(_ delta: Int32, at point: CGPoint) throws {
    guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                              wheel1: delta, wheel2: 0, wheel3: 0) else {
      throw DriverFailure("could not create a scroll event")
    }
    event.location = point
    event.post(tap: .cghidEventTap)
  }

  private static func scrollPosition(at point: CGPoint, app: AXUIElement) -> Double? {
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success else { return nil }
    for _ in 0..<12 {
      guard let element = hit else { return nil }
      let role: String? = attribute(element, kAXRoleAttribute)
      if role == kAXScrollAreaRole as String,
         let bar: AXUIElement = attribute(element, kAXVerticalScrollBarAttribute),
         let number: NSNumber = attribute(bar, kAXValueAttribute) {
        // AXValue is read only from the vertical scrollbar, never from a row or tile.
        return number.doubleValue
      }
      hit = attribute(element, kAXParentAttribute)
    }
    return nil
  }

  private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value as? T
  }

  private static func wait<T>(_ seconds: Double, until observe: () -> T?) -> T? {
    let deadline = ProcessInfo.processInfo.systemUptime + seconds
    repeat {
      if let value = observe() { return value }
      Thread.sleep(forTimeInterval: 0.03)
    } while ProcessInfo.processInfo.systemUptime < deadline
    return nil
  }
}
