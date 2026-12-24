// Takes macOS's place when test_copy_helpers.py builds burst-footprint.swift and copy-latency.swift.
// A name declared here wins over the imported one, so the helpers run unchanged, on a private pasteboard,
// and no line of theirs can move the pointer, wait, or see a real screen, window or program.
import AppKit

private let settings = ProcessInfo.processInfo.environment

private func log(_ line: String) {
  let file = FileHandle(forWritingAtPath: settings["STAND_IN_LOG"]!)!
  file.seekToEndOfFile()
  file.write(Data((line + " \(NSPasteboard.general.changeCount)\n").utf8))
}

enum NSPasteboard {
  static var general: AppKit.NSPasteboard { AppKit.NSPasteboard(name: .init(settings["STAND_IN_BOARD"]!)) }
}

struct CGEvent {
  let type: CGEventType, point: CGPoint
  init?(mouseEventSource: Never?, mouseType: CGEventType, mouseCursorPosition: CGPoint, mouseButton: CGMouseButton) {
    type = mouseType
    point = mouseCursorPosition
  }
  func post(tap: CGEventTapLocation) { log("\(type == .mouseMoved ? "move" : "other") \(point.x) \(point.y)") }
}

func CGWarpMouseCursorPosition(_ point: CGPoint) -> CGError { log("warp \(point.x) \(point.y)"); return .success }

enum CGEventSource {
  nonisolated(unsafe) private static var idle = (settings["STAND_IN_IDLE"] ?? "0").split(separator: ",").compactMap { Double($0) }
  static func secondsSinceLastEventType(_: CGEventSourceStateID, eventType: CGEventType) -> TimeInterval {
    idle.count > 1 ? idle.removeFirst() : idle[0]
  }
}

func AXIsProcessTrusted() -> Bool { settings["STAND_IN_TRUSTED"] != "no" }
func CGPreflightPostEventAccess() -> Bool { settings["STAND_IN_TRUSTED"] != "no" }

enum Thread {
  static func sleep(forTimeInterval seconds: TimeInterval) { log("sleep \(seconds)") }
}

/// A MacBook's screen with a notch.
struct NSScreen {
  static var screens: [NSScreen] { [NSScreen()] }
  let frame = NSRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame = NSRect(x: 0, y: 60, width: 1512, height: 884)
  let safeAreaInsets = NSEdgeInsets(top: 38, left: 0, bottom: 0, right: 0)
}

struct NSRunningApplication {
  init?(processIdentifier: pid_t) {}
  let executableURL: URL? = URL(fileURLWithPath: "/Applications/Orbit.app/Contents/MacOS/Orbit")
}

func CGWindowListCopyWindowInfo(_: CGWindowListOption, _: CGWindowID) -> CFArray? { [] as CFArray }
