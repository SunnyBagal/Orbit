@testable import ClipCore
import ClipCoreTestSupport
import Darwin
import Foundation
import Testing

/// A copy is written to a hidden file and renamed once it is whole. If Orbit is killed in between, the
/// file stays with readable text in it. All text here is made up.
@Suite("Files of a save that was killed", .serialized)
struct UnfinishedFilesTests {
  private let oldName = ".pending-AbC123"

  private func unfinished(_ directory: URL) -> [URL] {
    ["blobs", "thumbnails"].flatMap { folder in
      let url = directory.appendingPathComponent(folder)
      return ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
        .filter { $0.hasPrefix(".pending") }.map { url.appendingPathComponent($0) }
    }
  }

  private func closedStore() throws -> URL {
    let directory = try makeTemporaryStoreDirectory()
    do { _ = try ClipStore(directory: directory) }
    return directory
  }

  @discardableResult
  private func leave(_ name: String, in directory: URL, folder: String = "blobs") throws -> URL {
    let url = directory.appendingPathComponent(folder).appendingPathComponent(name)
    try Data("synthetic leftover".utf8).write(to: url)
    return url
  }

  /// The fixture tool, stopped in the middle of writing a large copy.
  private func stoppedSave(in directory: URL) throws -> Process {
    // Beside the bundle this code is in. `Bundle.allBundles` doesn't list it in every test runner.
    var image = Dl_info()
    try #require(dladdr(#dsohandle, &image) != 0)
    var folder = URL(fileURLWithPath: String(cString: try #require(image.dli_fname)))
    while folder.pathExtension != "xctest", folder.path != "/" { folder.deleteLastPathComponent() }
    let tool = folder.deletingLastPathComponent().appendingPathComponent("clipcore-ingest")
    try #require(FileManager.default.isExecutableFile(atPath: tool.path))
    let fixture = directory.deletingLastPathComponent()
      .appendingPathComponent("unfinished-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: fixture) }
    let text = String(repeating: "synthetic large copy. ", count: 1_000_000)
    let type: [String: Any] = ["type": "public.utf8-plain-text", "text": text]
    let event: [String: Any] = ["frontmostApp": "com.example.app", "items": [["types": [type]]]]
    try JSONSerialization.data(withJSONObject: ["version": 1, "events": [event]]).write(to: fixture)

    // The tool can finish the file between the look and the stop, so that is tried again.
    for _ in 0..<8 {
      let process = Process()
      process.executableURL = tool
      process.arguments = [fixture.path, "--db", directory.path, "--json"]
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()
      let end = Date() + 60
      while process.isRunning, Date() < end {
        if unfinished(directory).isEmpty { usleep(200); continue }
        kill(process.processIdentifier, SIGSTOP)
        usleep(20_000)
        if !unfinished(directory).isEmpty { return process }
        kill(process.processIdentifier, SIGCONT)
        break
      }
      if process.isRunning { kill(process.processIdentifier, SIGKILL) }
      process.waitUntilExit()
      do {
        let store = try ClipStore(directory: directory)
        try store.clearAll()
      }
    }
    throw CocoaError(.executableRuntimeMismatch)
  }

  @Test("a save killed before the rename: the next start removes its file")
  func killedSave() throws {
    let directory = try closedStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    let process = try stoppedSave(in: directory)
    kill(process.processIdentifier, SIGKILL)
    process.waitUntilExit()
    try #require(!unfinished(directory).isEmpty)

    let store = try ClipStore(directory: directory)
    #expect(unfinished(directory).isEmpty)
    #expect(try store.allItems(.text).isEmpty)
  }

  @Test("another process saves: neither a start nor Clear All takes its file, and the clip arrives")
  func otherProcessSaves() throws {
    let directory = try closedStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    let process = try stoppedSave(in: directory)
    defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
    let files = unfinished(directory)

    do {
      let store = try ClipStore(directory: directory)
      #expect(unfinished(directory) == files)
      try store.clearAll()
      #expect(unfinished(directory) == files)
    }
    kill(process.processIdentifier, SIGCONT)
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    #expect(unfinished(directory).isEmpty)
    #expect(try ClipStore(directory: directory).allItems(.text).count == 1)
  }

  @Test("a second store in the same process leaves the first one's save alone")
  func secondStore() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = try ClipStore(directory: directory)
    let data = Data(repeating: 7, count: 10_000)
    let staged = try first.blobs.stage(data)
    let second = try ClipStore(directory: directory)
    try second.clearAll()
    #expect(unfinished(directory) == [try #require(staged.temporary)].map { URL(fileURLWithPath: $0.path) })
    try first.blobs.publish(staged, data: data)
    #expect(try first.blobs.read(staged.hash) == data)
  }

  @Test("files of earlier versions, which don't name their process, go at the next start",
        arguments: ["blobs", "thumbnails"])
  func oldNameAtStart(folder: String) throws {
    let directory = try closedStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    try leave(oldName, in: directory, folder: folder)
    _ = try ClipStore(directory: directory)
    #expect(unfinished(directory).isEmpty)
  }

  @Test("a file of an earlier version stays while another process has the store open")
  func oldNameWhileOpenElsewhere() throws {
    let directory = try closedStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    let process = try stoppedSave(in: directory)
    defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
    let old = try leave(oldName, in: directory)
    do { _ = try ClipStore(directory: directory) }
    #expect(FileManager.default.fileExists(atPath: old.path))
    kill(process.processIdentifier, SIGKILL)
    process.waitUntilExit()
    _ = try ClipStore(directory: directory)
    #expect(unfinished(directory).isEmpty)
  }

  @Test("Clear All removes a leftover that came after the start")
  func clearAll() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    try leave(oldName, in: directory)
    try leave(oldName, in: directory, folder: "thumbnails")
    try store.clearAll()
    #expect(unfinished(directory).isEmpty)
  }

  @Test("a new process with the number of the killed one doesn't keep its file")
  func reusedProcessNumber() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    let staged = try store.blobs.stage(Data(repeating: 7, count: 10_000))
    defer { store.blobs.discard(staged) }
    // .pending-<process>-<its start>-<six letters>
    var parts = try #require(staged.temporary).lastPathComponent.split(separator: "-").map(String.init)
    try #require(parts.count == 4 && parts[1] == String(getpid()))
    parts[2] = String(try #require(Int(parts[2])) - 1)
    let earlier = try leave(parts.joined(separator: "-"), in: directory)
    _ = try ClipStore(directory: directory)
    #expect(!FileManager.default.fileExists(atPath: earlier.path))
    #expect(unfinished(directory).count == 1)
  }

  @Test("a leftover that can't be removed: Orbit starts, Clear All says so, a later start removes it")
  func failedRemoval() throws {
    let directory = try closedStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = try leave(oldName, in: directory)
    try #require(chflags(file.path, UInt32(UF_IMMUTABLE)) == 0)
    defer { _ = chflags(file.path, 0) }
    do {
      let store = try ClipStore(directory: directory)
      try store.copyText("synthetic", clock: Clock())
      #expect(throws: (any Error).self) { try store.clearAll() }
      #expect(try store.allItems(.text).isEmpty)
    }
    try #require(chflags(file.path, 0) == 0)
    _ = try ClipStore(directory: directory)
    #expect(unfinished(directory).isEmpty)
  }

  @Test("who else has the store open, a slow question, is asked once and only for a file without an owner")
  func slowQuestion() throws {
    let directory = try closedStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    let blobs = try BlobStore(directory: directory)
    var asked = 0
    func look() throws { try blobs.removeLeftovers { _ in asked += 1; return false } }

    try look()
    let staged = try blobs.stage(Data(repeating: 7, count: 10_000))
    try leave(".pending-\(getpid())-1-AbC123", in: directory) // an earlier process with this number
    try look()
    #expect(asked == 0)
    #expect(unfinished(directory).map(\.lastPathComponent) == [try #require(staged.temporary).lastPathComponent])
    blobs.discard(staged)

    try leave(oldName, in: directory)
    try leave(".pending-XyZ789", in: directory)
    try leave(oldName, in: directory, folder: "thumbnails")
    try look()
    #expect(asked == 1)
    #expect(unfinished(directory).isEmpty)
  }

  @Test("the file of a save is readable by its owner only")
  func rights() throws {
    let store = try freshStore()
    let staged = try store.blobs.stage(Data(repeating: 7, count: 10_000))
    defer { store.blobs.discard(staged) }
    var info = stat()
    try #require(lstat(try #require(staged.temporary).path, &info) == 0)
    #expect(info.st_mode & 0o777 == 0o600)
  }
}
