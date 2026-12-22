import AppKit
import ApplicationServices
import CoreGraphics
import Dispatch
import Foundation

@main
@MainActor
enum CPUWakeupsPointerDriver {
  private struct DriverFailure: Error {
    let message: String
    init(_ message: String) { self.message = message }
  }

  /// Safe lower-screen ellipse well below the notch / menu bar hover strip.
  struct SafeOrbitPath {
    let center: CGPoint
    let radiusX: CGFloat
    let radiusY: CGFloat
    let safeRect: CGRect

    init?(displayBounds: CGRect, barHeight: CGFloat) {
      guard displayBounds.width >= 320, displayBounds.height >= 320 else { return nil }
      let topExclusion = max(barHeight + 120, 160)
      let margin: CGFloat = 60
      let minX = displayBounds.minX + margin
      let maxX = displayBounds.maxX - margin
      let minY = displayBounds.minY + topExclusion
      let maxY = displayBounds.maxY - margin
      guard maxX - minX >= 80, maxY - minY >= 80 else { return nil }
      let rect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
      self.safeRect = rect
      self.center = CGPoint(x: rect.midX, y: rect.midY)
      self.radiusX = min(rect.width * 0.35, 280)
      self.radiusY = min(rect.height * 0.35, 180)
    }

    func point(atPhase radians: Double) -> CGPoint {
      CGPoint(
        x: center.x + radiusX * CGFloat(cos(radians)),
        y: center.y + radiusY * CGFloat(sin(radians * 2.0) * 0.5)
      )
    }
  }

  private nonisolated(unsafe) static var stopRequested = false

  static func main() {
    do {
      let args = CommandLine.arguments
      guard args.count == 5, args[1] == "--owner-run",
            let pid = pid_t(args[2]), pid > 0,
            let maxSeconds = Double(args[3]), maxSeconds.isFinite, maxSeconds > 0,
            let hz = Double(args[4]), hz.isFinite, hz >= 1, hz <= 60 else {
        throw DriverFailure("usage: cpu-wakeups --owner-run <pid> <max-seconds> <hz>")
      }
      FileHandle.standardError.write(Data("B11 moves the real pointer and measures the running Orbit. No launch, quit or clipboard write.\n".utf8))
      guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
        throw DriverFailure("Accessibility for the terminal is required")
      }
      guard NSRunningApplication(processIdentifier: pid)?.executableURL?.path
              == "/Applications/Orbit.app/Contents/MacOS/Orbit" else {
        throw DriverFailure("the installed Orbit is not running at the requested PID")
      }
      try drivePointer(pid: pid, maxSeconds: maxSeconds, hz: hz)
    } catch let error as DriverFailure {
      FileHandle.standardError.write(Data("cpu-wakeups-driver: \(error.message)\n".utf8))
      exit(1)
    } catch {
      FileHandle.standardError.write(Data("cpu-wakeups-driver: unexpected error\n".utf8))
      exit(1)
    }
  }

  private static func installSignalHandlers() -> [DispatchSourceSignal] {
    var sources: [DispatchSourceSignal] = []
    for sig in [SIGTERM, SIGINT] {
      signal(sig, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .userInteractive))
      source.setEventHandler { stopRequested = true }
      source.resume()
      sources.append(source)
    }
    return sources
  }

  private static func drivePointer(pid: pid_t, maxSeconds: Double, hz: Double) throws {
    guard let primary = NSScreen.screens.first else {
      throw DriverFailure("a display is required")
    }
    guard let panels = panelWindows(pid), panels.isEmpty else {
      throw DriverFailure("close both Orbit panels before running B11")
    }
    let barHeight = max(primary.safeAreaInsets.top,
                        primary.frame.maxY - primary.visibleFrame.maxY,
                        NSStatusBar.system.thickness)
    // Primary display uses CG global coordinates starting at (0, 0) top-left.
    let cgBounds = CGRect(x: 0, y: 0, width: primary.frame.width, height: primary.frame.height)
    guard let path = SafeOrbitPath(displayBounds: cgBounds, barHeight: barHeight) else {
      throw DriverFailure("display is too small to drive pointer safely away from the notch")
    }

    let signals = installSignalHandlers()
    defer { signals.forEach { $0.cancel() } }

    // Move to the first safe point before signaling READY so HIDIdleTime is already reset.
    try move(to: path.point(atPhase: 0))
    FileHandle.standardOutput.write(Data("READY\n".utf8))
    try? FileHandle.standardOutput.synchronize()

    let interval = 1.0 / hz
    let start = ProcessInfo.processInfo.systemUptime
    let deadline = start + maxSeconds
    var step = 1

    while !stopRequested && ProcessInfo.processInfo.systemUptime < deadline {
      let phase = Double(step) * interval * 0.9  // smooth loop (~7 s per full cycle)
      try move(to: path.point(atPhase: phase))
      step += 1
      let nextTick = start + Double(step) * interval
      let sleepTime = nextTick - ProcessInfo.processInfo.systemUptime
      if sleepTime > 0 {
        Thread.sleep(forTimeInterval: min(sleepTime, 0.25))
      }
    }

    guard let afterPanels = panelWindows(pid), afterPanels.isEmpty else {
      throw DriverFailure("Orbit panels opened unexpectedly during pointer-moving B11 run")
    }
  }

  /// The shape behind the panels is at the status-bar level, the panels one above it
  /// (`OrbitPanel.contentLevel`).
  private static let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
  private static let panelLayer = statusLayer + 1

  private static func panelWindows(_ pid: pid_t) -> [CGRect]? {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
      return nil
    }
    return windows.compactMap { info in
      guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
            let layer = info[kCGWindowLayer as String] as? Int, layer == statusLayer || layer == panelLayer,
            let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
            let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
            bounds.width >= 300, bounds.height >= 200 else { return nil }
      return bounds
    }
  }

  private static func move(to point: CGPoint) throws {
    guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point,
                              mouseButton: .left) else {
      throw DriverFailure("could not post pointer motion")
    }
    event.post(tap: .cghidEventTap)
  }
}
