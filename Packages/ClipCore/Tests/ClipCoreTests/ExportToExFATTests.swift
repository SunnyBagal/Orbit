import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// Quick save onto a disk that can't rename exclusively, such as a USB stick. The disk is a real exFAT
/// image, mounted in a temporary folder and never shown in Finder.
struct ExportToExFATTests {
  private struct DiskFailure: Error { let status: Int32 }

  private func hdiutil(_ arguments: String...) throws {
    let run = Process()
    run.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    run.arguments = arguments
    run.standardOutput = FileHandle.nullDevice
    run.standardError = FileHandle.nullDevice
    try run.run()
    run.waitUntilExit()
    guard run.terminationStatus == 0 else { throw DiskFailure(status: run.terminationStatus) }
  }

  private func withExFATDisk(_ body: (URL) throws -> Void) throws {
    let folder = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let image = folder.appendingPathComponent("disk.dmg"), disk = folder.appendingPathComponent("disk", isDirectory: true)
    try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
    try hdiutil("create", "-size", "20m", "-fs", "ExFAT", "-volname", "ORBITTEST", image.path)
    try hdiutil("attach", "-nobrowse", "-noautoopen", "-mountpoint", disk.path, image.path)
    defer { try? hdiutil("detach", "-force", disk.path) }
    try body(disk)
  }

  private func names(in folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix("._") }.sorted()
  }

  private let day = Date(timeIntervalSince1970: 1_800_000_000)

  @Test("texts and pictures save onto an exFAT disk, and a file that is there keeps its content")
  func savesBesideWhatIsThere() throws {
    try withExFATDisk { disk in
      let picture = ExportableImage(
        type: PasteboardTypes.png, fileExtension: "png", data: Synthetic.image(width: 8, height: 8, format: .png, seed: 1))
      let first = try ClipboardExporter.exportImage(picture, into: disk, itemDate: day)
      try Data("theirs".utf8).write(to: first)
      let second = try ClipboardExporter.exportImage(picture, into: disk, itemDate: day)
      #expect(second != first)
      #expect(try Data(contentsOf: first) == Data("theirs".utf8))
      #expect(try Data(contentsOf: second) == picture.data)

      let text = try ClipboardExporter.exportSecureText("synthetic one", into: disk, itemDate: day)
      let other = try ClipboardExporter.exportSecureText("synthetic two", into: disk, itemDate: day)
      #expect(try String(contentsOf: text, encoding: .utf8) == "synthetic one")
      #expect(try String(contentsOf: other, encoding: .utf8) == "synthetic two")
      #expect(try names(in: disk).filter { $0.hasSuffix(".tmp") }.isEmpty)
      #expect(try names(in: text.deletingLastPathComponent()).filter { $0.hasSuffix(".tmp") }.isEmpty)
    }
  }

  @Test("saves that meet on an exFAT disk each get a file of their own")
  func savesThatMeet() throws {
    try withExFATDisk { disk in
      let count = 24, day = day
      let results = LockedResults()
      DispatchQueue.concurrentPerform(iterations: count) { n in
        results.add(Result { try ClipboardExporter.exportSecureText("synthetic \(n)", into: disk, itemDate: day) })
      }
      let files = try results.all.map { try $0.get() }
      #expect(Set(files).count == count)
      let texts = try files.map { try String(contentsOf: $0, encoding: .utf8) }
      #expect(Set(texts) == Set((0..<count).map { "synthetic \($0)" }))
    }
  }

  private final class LockedResults: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [Result<URL, any Error>] = []
    func add(_ result: Result<URL, any Error>) { lock.withLock { results.append(result) } }
    var all: [Result<URL, any Error>] { lock.withLock { results } }
  }
}
