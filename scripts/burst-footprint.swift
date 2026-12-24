import AppKit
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
  }

  private enum Failure: String, Error {
    case invalidCommand, invalidWorkload, pasteboardWrite
  }

  static func main() {
    let args = Array(CommandLine.arguments.dropFirst())
    do {
      switch args.first {
      case "generate" where args.count == 3:
        try generate(workload: URL(fileURLWithPath: args[1]), directory: URL(fileURLWithPath: args[2]))
      case "copy" where args.count > 2 && args[1] == "--owner-run":
        FileHandle.standardError.write(Data("B03 replaces the live clipboard with synthetic PNGs and leaves the last one. Orbit must already run on a seeded store.\n".utf8))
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
    for file in files {
      try autoreleasepool {
        let data = try Data(contentsOf: URL(fileURLWithPath: file))
        let item = NSPasteboardItem()
        guard item.setData(data, forType: .png) else { throw Failure.pasteboardWrite }

        let now = DispatchTime.now().uptimeNanoseconds
        if now < nextCopy {
          Thread.sleep(forTimeInterval: Double(nextCopy - now) / 1_000_000_000)
        }
        nextCopy = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        if firstCopy == nil { firstCopy = Date().timeIntervalSince1970 }
        noteOwnChange(pasteboard.clearContents())
        guard pasteboard.writeObjects([item]) else { throw Failure.pasteboardWrite }
        lastCopy = Date().timeIntervalSince1970
      }
    }
    guard let firstCopy else { throw Failure.invalidCommand }
    return CopyWindow(firstCopy: firstCopy, lastCopy: lastCopy, copies: files.count)
  }
}
