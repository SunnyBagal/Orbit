import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

@main
enum BurstFootprintHelper {
  private struct Workload: Decodable {
    let version: Int
    let generate: Generation

    struct Generation: Decodable {
      let seed: UInt64
      let images: [Batch]
    }

    struct Batch: Decodable {
      let count: Int
      let w: Int
      let h: Int
      let format: Synthetic.ImageFormat
    }
  }

  private struct CopyWindow: Encodable {
    let firstCopy: TimeInterval
    let lastCopy: TimeInterval
    let copies: Int
    let longestIdle: TimeInterval
  }

  private enum Failure: String, Error {
    case invalidCommand, invalidWorkload, pasteboardWrite, accessibilityNeededToMoveThePointer, noDisplay
  }

  static func main() {
    let args = Array(CommandLine.arguments.dropFirst())
    do {
      switch args.first {
      case "generate" where args.count == 3:
        try generate(workload: URL(fileURLWithPath: args[1]), directory: URL(fileURLWithPath: args[2]))
      case "copy" where args.count > 2 && args[1] == "--owner-run":
        FileHandle.standardError.write(Data("B03 moves the pointer a little, replaces the live clipboard with synthetic PNGs and leaves the last one. Orbit must already run on a seeded store.\n".utf8))
        let window = try copyImages(args.dropFirst(2))
        FileHandle.standardOutput.write(try JSONEncoder().encode(window))
      default:
        throw Failure.invalidCommand
      }
    } catch {
      let reason = (error as? Failure)?.rawValue ?? String(describing: type(of: error))
      FileHandle.standardError.write(Data("burst helper: \(reason)\n".utf8))
      exit(1)
    }
  }

  private static func generate(workload: URL, directory: URL) throws {
    let spec = try JSONDecoder().decode(Workload.self, from: Data(contentsOf: workload))
    guard spec.version == 1, spec.generate.images.count == 1, let batch = spec.generate.images.first,
          batch.count > 0, batch.w > 0, batch.h > 0, batch.format == .png else {
      throw Failure.invalidWorkload
    }
    for index in 0..<batch.count {
      try autoreleasepool {
        let data = Synthetic.image(width: batch.w, height: batch.h, format: .png,
                                   seed: spec.generate.seed &+ UInt64(index))
        let name = String(format: "%06ld.png", index)
        try data.write(to: directory.appendingPathComponent(name))
      }
    }
  }

  /// Lets the caller empty the clipboard afterwards, if this is still its last change (scripts/own_clip.py).
  private static func noteOwnChange(_ count: Int) {
    guard let path = ProcessInfo.processInfo.environment["ORBIT_OWN_CLIP"] else { return }
    try? Data("\(count)\n".utf8).write(to: URL(fileURLWithPath: path))
  }

  private static func copyImages(_ files: ArraySlice<String>) throws -> CopyWindow {
    let pasteboard = NSPasteboard.general
    var nextCopy: UInt64 = 0
    var firstCopy: TimeInterval?
    var lastCopy: TimeInterval = 0
    var longestIdle: TimeInterval = 0

    guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else { throw Failure.accessibilityNeededToMoveThePointer }
    guard let origin = safeNudgePoint(), let anyInput = CGEventType(rawValue: ~0) else { throw Failure.noDisplay }
    var nudgeToggle = false
    // After a minute without input Orbit looks at the clipboard only every 2 seconds. Somebody who takes
    // screenshots isn't idle, so the pointer moves a little, as in copy-latency.swift.
    func twitch() throws {
      let target = CGPoint(x: origin.x + (nudgeToggle ? 2 : -2), y: origin.y)
      nudgeToggle.toggle()
      guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: target,
                                mouseButton: .left) else { throw Failure.noDisplay }
      event.post(tap: .cghidEventTap)
    }
    try twitch()
    Thread.sleep(forTimeInterval: 3)  // Orbit's next slow look; from then on it looks twice a second
    for file in files {
      try autoreleasepool {
        try twitch()
        let data = try Data(contentsOf: URL(fileURLWithPath: file))
        let item = NSPasteboardItem()
        guard item.setData(data, forType: .png) else { throw Failure.pasteboardWrite }

        let now = DispatchTime.now().uptimeNanoseconds
        if now < nextCopy {
          Thread.sleep(forTimeInterval: Double(nextCopy - now) / 1_000_000_000)
        }
        // What Orbit itself goes by (CaptureService.hidIdleSeconds).
        longestIdle = max(longestIdle, CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput))
        nextCopy = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        if firstCopy == nil { firstCopy = Date().timeIntervalSince1970 }
        noteOwnChange(pasteboard.clearContents())
        guard pasteboard.writeObjects([item]) else { throw Failure.pasteboardWrite }
        lastCopy = Date().timeIntervalSince1970
      }
    }
    guard let firstCopy else { throw Failure.invalidCommand }
    return CopyWindow(firstCopy: firstCopy, lastCopy: lastCopy, copies: files.count, longestIdle: longestIdle)
  }

  private static func safeNudgePoint() -> CGPoint? {
    guard let primary = NSScreen.screens.first else { return nil }
    let barHeight = max(primary.safeAreaInsets.top,
                        primary.frame.maxY - primary.visibleFrame.maxY,
                        NSStatusBar.system.thickness)
    let y = max(barHeight + 160, primary.frame.height * 0.6)
    return CGPoint(x: primary.frame.width * 0.5, y: min(y, primary.frame.height - 60))
  }
}
