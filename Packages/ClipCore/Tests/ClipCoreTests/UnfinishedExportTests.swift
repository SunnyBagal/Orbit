import ClipCore
import ClipCoreTestSupport
import CryptoKit
import Darwin
import Foundation
import Testing

/// A save writes to a hidden file first. If Orbit is killed in between, that file stays in the person's
/// own folder. The next save into the same folder removes it, and nothing else. All content is made up.
/// The names are written out here as they are on disk, so a change of them shows.
@Suite("Files of an export that was killed", .serialized)
struct UnfinishedExportTests {
  /// This Mac, as the names carry it: a folder can be shared with another one, whose processes nobody here knows.
  private static let mac: String = {
    var id = [UInt8](repeating: 0, count: 16), wait = timespec(tv_sec: 5, tv_nsec: 0)
    _ = gethostuuid(&id, &wait)
    return SHA256.hash(data: Data(id)).prefix(4).map { String(format: "%02x", $0) }.joined()
  }()

  private func start(of pid: pid_t) throws -> Int {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid], info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
    try #require(sysctl(&mib, 4, &info, &size, nil, 0) == 0 && size > 0)
    return Int(info.kp_proc.p_starttime.tv_sec) * 1_000_000 + Int(info.kp_proc.p_starttime.tv_usec)
  }

  private func process(_ path: String, _ arguments: [String] = []) throws -> Process {
    let run = Process()
    run.executableURL = URL(fileURLWithPath: path)
    run.arguments = arguments
    try run.run()
    return run
  }

  private func endedProcess() throws -> pid_t {
    let run = try process("/usr/bin/true")
    run.waitUntilExit()
    return run.processIdentifier
  }

  private func names(_ pid: pid_t, _ start: Int, mac: String = Self.mac) -> [String] {
    let owner = "\(mac)-\(pid)-\(start)-\(UUID().uuidString)"
    return [".orbit-export-\(owner).tmp", ".\(owner).orbit-partial"]
  }

  private func leave(_ names: [String], in folder: URL) throws {
    for name in names { try Data("synthetic leftover".utf8).write(to: folder.appendingPathComponent(name)) }
  }

  private func left(in folder: URL) throws -> Set<String> {
    Set(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasSuffix(".txt") && !$0.hasSuffix(".png") })
  }

  private func withFolder(_ body: (URL) throws -> Void) throws {
    let folder = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try body(folder)
  }

  @Test("both kinds of save remove what an ended process left in that folder")
  func removesLeftovers() throws {
    for picked in [true, false] {
      try withFolder { folder in
        try leave(names(try endedProcess(), 1_700_000_000_000_000), in: folder)
        if picked {
          try ClipboardExporter.exportSecureText("synthetic", to: folder.appendingPathComponent("Saved.txt"))
        } else {
          let image = ExportableImage(type: "public.png", fileExtension: "png", data: Data([1, 2, 3]))
          try ClipboardExporter.exportImage(image, into: folder)
        }
        #expect(try left(in: folder).isEmpty)
      }
    }
  }

  @Test("a number that is used again doesn't keep the file of the process that had it before")
  func reusedNumber() throws {
    try withFolder { folder in
      let running = try process("/bin/sleep", ["60"])
      defer { running.terminate() }
      try leave(names(running.processIdentifier, 1_700_000_000_000_000) + names(getpid(), 1_700_000_000_000_000), in: folder)
      try ClipboardExporter.exportSecureText("synthetic", to: folder.appendingPathComponent("Saved.txt"))
      #expect(try left(in: folder).isEmpty)
    }
  }

  @Test("files of running processes, of another Mac, with any other name, and other folders stay")
  func keepsTheRest() throws {
    try withFolder { folder in
      let running = try process("/bin/sleep", ["60"]), ended = try endedProcess()
      defer { running.terminate() }
      var kept = names(running.processIdentifier, try start(of: running.processIdentifier))
      kept += names(getpid(), try start(of: getpid()))
      kept += names(ended, 1_700_000_000_000_000, mac: "00000000")
      kept += names(ended, 0)
      // As earlier versions named them: whose they are can't be told.
      kept += [".orbit-export-\(UUID().uuidString).tmp", ".\(UUID().uuidString).orbit-partial"]
      for name in names(ended, 1_700_000_000_000_000) {
        kept += [name + "x", "x" + name, String(name.dropFirst()), name.replacingOccurrences(of: "-\(ended)-", with: "-0\(ended)-"),
                 name.replacingOccurrences(of: "-\(ended)-", with: "-\(ended)-1-")]
      }
      try leave(kept, in: folder)

      // The exact name, but not a file that Orbit wrote.
      let odd = names(ended, 1_700_000_000_000_000)
      try FileManager.default.createDirectory(at: folder.appendingPathComponent(odd[0]), withIntermediateDirectories: false)
      try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent(odd[1]), withDestinationURL: folder)

      // Below, and beside.
      let below = folder.appendingPathComponent("below", isDirectory: true)
      try FileManager.default.createDirectory(at: below, withIntermediateDirectories: false)
      let elsewhere = names(ended, 1_700_000_000_000_000)
      try leave(elsewhere, in: below)

      try ClipboardExporter.exportSecureText("synthetic", to: folder.appendingPathComponent("Saved.txt"))
      #expect(try left(in: folder) == Set(kept + odd + ["below"]))
      #expect(try left(in: below) == Set(elsewhere))
    }
  }

  @Test("while a save runs, its file carries this process and its start")
  func nameOfARunningSave() throws {
    try withFolder { folder in
      let done = DispatchSemaphore(value: 0)
      nonisolated(unsafe) var stopped = false
      let lock = NSLock()
      DispatchQueue.global().async {
        while !lock.withLock({ stopped }) {
          let image = ExportableImage(type: "public.png", fileExtension: "png", data: Data(count: 32_000_000))
          _ = try? ClipboardExporter.exportImage(image, to: folder.appendingPathComponent("Saved.png"))
        }
        done.signal()
      }
      var seen: String?
      let end = Date() + 20
      while seen == nil, Date() < end { seen = try left(in: folder).first { $0.hasPrefix(".orbit-export-") } }
      lock.withLock { stopped = true }
      done.wait()
      let name = try #require(seen)
      #expect(name.hasPrefix(".orbit-export-\(Self.mac)-\(getpid())-\(try start(of: getpid()))-"))
      #expect(try left(in: folder).isEmpty)
    }
  }
}
