import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

@main
@MainActor
enum CopyLatencyHelper {
  private struct HelperFailure: Error {
    let message: String
    init(_ message: String) { self.message = message }
  }

  static func main() {
    do {
      let args = CommandLine.arguments
      guard args.count == 4, args[1] == "--owner-run",
            let pid = pid_t(args[2]), pid > 0,
            args[3] == "nudge" || args[3] == "no-nudge" else {
        throw HelperFailure("usage: copy-latency --owner-run <pid> <nudge|no-nudge>")
      }
      FileHandle.standardError.write(Data("B09 writes synthetic text and PNGs to the live clipboard and may move the pointer. Keep Orbit panels closed.\n".utf8))
      let allowNudge = args[3] == "nudge"
      if allowNudge {
        guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
          throw HelperFailure("Accessibility for the terminal is required to nudge the pointer (or pass --no-nudge)")
        }
      }
      guard NSRunningApplication(processIdentifier: pid)?.executableURL?.path
              == "/Applications/Orbit.app/Contents/MacOS/Orbit" else {
        throw HelperFailure("the installed Orbit is not running at the requested PID")
      }
      guard let panels = panelWindows(pid), panels.isEmpty else {
        throw HelperFailure("close both Orbit panels before measuring B09")
      }
      try serve(pid: pid, allowNudge: allowNudge)
    } catch let error as HelperFailure {
      FileHandle.standardError.write(Data("copy-latency-helper: \(error.message)\n".utf8))
      exit(1)
    } catch {
      FileHandle.standardError.write(Data("copy-latency-helper: unexpected error\n".utf8))
      exit(1)
    }
  }

  private static func serve(pid: pid_t, allowNudge: Bool) throws {
    let nudgeOrigin = safeNudgePoint()
    var nudgeToggle = false
    let runTag = String(UUID().uuidString.prefix(8)).lowercased()
    let board = NSPasteboard.general

    writeLine("READY")

    while let raw = readLine() {
      let parts = raw.split(separator: " ")
      guard let verb = parts.first else { continue }
      switch verb {
      case "NUDGE":
        guard allowNudge else { throw HelperFailure("NUDGE requested in no-nudge mode") }
        guard let origin = nudgeOrigin else { throw HelperFailure("a display is required to nudge the pointer") }
        let target = CGPoint(x: origin.x + (nudgeToggle ? 2 : -2), y: origin.y)
        nudgeToggle.toggle()
        guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: target,
                                  mouseButton: .left) else {
          throw HelperFailure("could not post pointer nudge")
        }
        event.post(tap: .cghidEventTap)
        writeLine(String(format: "OK %.6f", Date().timeIntervalSince1970))

      case "COPY_TEXT":
        guard parts.count == 3,
              let byteLen = Int(parts[1]), byteLen >= 32, byteLen <= 4096,
              let trial = Int(parts[2]), trial >= 0 else {
          throw HelperFailure("bad COPY_TEXT arguments")
        }
        let token = syntheticText(runTag: runTag, trial: trial, byteLength: byteLen)
        let before = board.changeCount
        noteOwnChange(board.clearContents())
        guard board.setString(token, forType: .string), board.changeCount != before else {
          throw HelperFailure("failed to write synthetic text to pasteboard")
        }
        let epoch = Date().timeIntervalSince1970
        writeLine(String(format: "COPIED %.6f %d", epoch, token.utf8.count))

      case "COPY_IMAGE":
        guard parts.count == 3,
              let side = Int(parts[1]), side >= 16, side <= 256,
              let trial = Int(parts[2]), trial >= 0 else {
          throw HelperFailure("bad COPY_IMAGE arguments")
        }
        let png = try syntheticPNG(side: side, seed: trial &+ runTag.hashValue)
        let before = board.changeCount
        noteOwnChange(board.clearContents())
        guard board.setData(png, forType: .png), board.changeCount != before else {
          throw HelperFailure("failed to write synthetic PNG to pasteboard")
        }
        let epoch = Date().timeIntervalSince1970
        writeLine(String(format: "COPIED %.6f %d", epoch, png.count))

      case "CHECK_CLOSED":
        guard let panels = panelWindows(pid), panels.isEmpty else {
          throw HelperFailure("Orbit panels opened during B09 measurement")
        }
        writeLine("OK")

      case "QUIT":
        writeLine("BYE")
        return

      default:
        throw HelperFailure("unknown helper command")
      }
    }
  }

  /// Lets the caller empty the clipboard afterwards, if this is still its last change (scripts/own_clip.py).
  private static func noteOwnChange(_ count: Int) {
    guard let path = ProcessInfo.processInfo.environment["ORBIT_OWN_CLIP"] else { return }
    try? Data("\(count)\n".utf8).write(to: URL(fileURLWithPath: path))
  }

  private static func syntheticText(runTag: String, trial: Int, byteLength: Int) -> String {
    let prefix = "orbit-b09-\(runTag)-t\(trial)-"
    if prefix.utf8.count >= byteLength {
      return String(prefix.prefix(byteLength))
    }
    let pad = String(repeating: "x", count: byteLength - prefix.utf8.count)
    return prefix + pad
  }

  private static func syntheticPNG(side: Int, seed: Int) throws -> Data {
    guard let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
      bytesPerRow: side * 4, bitsPerPixel: 32
    ), let pixels = rep.bitmapData else {
      throw HelperFailure("could not allocate synthetic PNG buffer")
    }
    let r = UInt8(truncatingIfNeeded: (seed &* 73) &+ 40)
    let g = UInt8(truncatingIfNeeded: (seed &* 137) &+ 90)
    let b = UInt8(truncatingIfNeeded: (seed &* 199) &+ 140)
    for y in 0..<side {
      for x in 0..<side {
        let offset = (y * side + x) * 4
        pixels[offset] = UInt8(truncatingIfNeeded: Int(r) &+ (x % 32))
        pixels[offset + 1] = UInt8(truncatingIfNeeded: Int(g) &+ (y % 32))
        pixels[offset + 2] = b
        pixels[offset + 3] = 255
      }
    }
    guard let png = rep.representation(using: .png, properties: [:]) else {
      throw HelperFailure("could not encode synthetic PNG")
    }
    return png
  }

  private static func safeNudgePoint() -> CGPoint? {
    guard let primary = NSScreen.screens.first else { return nil }
    let barHeight = max(primary.safeAreaInsets.top,
                        primary.frame.maxY - primary.visibleFrame.maxY,
                        NSStatusBar.system.thickness)
    let y = max(barHeight + 160, primary.frame.height * 0.6)
    return CGPoint(x: primary.frame.width * 0.5, y: min(y, primary.frame.height - 60))
  }

  private static let statusLayer = Int(CGWindowLevelForKey(.statusWindow))

  private static func panelWindows(_ pid: pid_t) -> [CGRect]? {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
      return nil
    }
    return windows.compactMap { info in
      guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
            let layer = info[kCGWindowLayer as String] as? Int, layer == statusLayer,
            let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
            let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
            bounds.width >= 300, bounds.height >= 200 else { return nil }
      return bounds
    }
  }

  private static func writeLine(_ text: String) {
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
    try? FileHandle.standardOutput.synchronize()
  }
}
