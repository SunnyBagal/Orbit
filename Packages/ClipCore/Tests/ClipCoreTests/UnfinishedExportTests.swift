import ClipCore
import ClipCoreTestSupport
import Darwin
import Foundation
import Testing

/// A save writes to a hidden file first. If Orbit is killed in between, that file stays in the person's
/// own folder. Orbit notes where it is, and its next start removes that file and nothing else. All
/// content is made up. Notes and names are written out here as they are on disk, so a change shows.
@Suite("Files of an export that was killed", .serialized)
struct UnfinishedExportTests {
  /// One folder of notes for the whole suite. Other suites export at the same time and note there too,
  /// so every check looks only at its own.
  private static let notes: URL = {
    let own = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-notes-\(UUID().uuidString)", isDirectory: true)
    UnfinishedExport.keepNotes(in: own)
    return own.appendingPathComponent("unfinished-exports", isDirectory: true)
  }()
  private let longAgo = 1_700_000_000_000_000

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

  private func exists(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0
  }

  /// A note as a process leaves it when it is killed, and the file it names.
  private func leave(
    _ pid: pid_t, _ start: Int, in folder: URL, partial: Bool = false, name: String? = nil, volume: String? = nil, file: Bool = true
  ) throws -> (file: URL, note: URL) {
    let id = UUID().uuidString
    let url = folder.appendingPathComponent(name ?? (partial ? ".\(id).orbit-partial" : ".orbit-export-\(id).tmp"))
    let note = Self.notes.appendingPathComponent("\(pid)-\(start)-\(id)")
    try FileManager.default.createDirectory(at: Self.notes, withIntermediateDirectories: true)
    var saved = ["path": url.path]
    saved["volume"] = volume
    try JSONEncoder().encode(saved).write(to: note)
    if file { try Data("synthetic leftover".utf8).write(to: url) }
    return (url, note)
  }

  private func withFolder(_ body: (URL) throws -> Void) throws {
    let folder = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try body(folder)
  }

  @Test("the noted files of ended processes go, and so do their notes")
  func removesLeftovers() throws {
    try withFolder { folder in
      let ended = try endedProcess(), running = try process("/bin/sleep", ["60"])
      defer { running.terminate() }
      let left = [
        try leave(ended, longAgo, in: folder), try leave(ended, longAgo, in: folder, partial: true),
        // A number that is used again, also by this process.
        try leave(running.processIdentifier, longAgo, in: folder), try leave(getpid(), longAgo, in: folder),
        // The file is gone already, or its folder is.
        try leave(ended, longAgo, in: folder, file: false),
        try leave(ended, longAgo, in: folder.appendingPathComponent("gone"), file: false),
      ]
      UnfinishedExport.removeLeftovers()
      for one in left { #expect(!exists(one.file) && !exists(one.note)) }
    }
  }

  @Test("files of running processes, of a disk that isn't there, and all that Orbit didn't make stay")
  func keepsTheRest() throws {
    try withFolder { folder in
      let ended = try endedProcess(), running = try process("/bin/sleep", ["60"])
      defer { running.terminate() }
      let waiting = [
        try leave(running.processIdentifier, try start(of: running.processIdentifier), in: folder),
        try leave(getpid(), try start(of: getpid()), in: folder),
        try leave(ended, longAgo, in: folder, volume: "/Volumes/orbit-test-not-there"),
      ]
      // Another name than Orbit gives, or another save's: the note goes, the file stays.
      let others = try ["Letter.txt", ".orbit-export-\(UUID().uuidString).tmp", ".orbit-export-.tmp"].map {
        try leave(ended, longAgo, in: folder, name: $0)
      }
      // Never noted.
      let unnoted = folder.appendingPathComponent(".orbit-export-\(UUID().uuidString).tmp")
      try Data("synthetic".utf8).write(to: unnoted)
      // The right name, but a folder or a link.
      let directory = try leave(ended, longAgo, in: folder, file: false), link = try leave(ended, longAgo, in: folder, file: false)
      try FileManager.default.createDirectory(at: directory.file, withIntermediateDirectories: false)
      try FileManager.default.createSymbolicLink(at: link.file, withDestinationURL: unnoted)

      UnfinishedExport.removeLeftovers()
      for one in waiting { #expect(exists(one.file) && exists(one.note)) }
      for one in others + [directory, link] { #expect(exists(one.file) && !exists(one.note)) }
      #expect(exists(unnoted))
    }
  }

  /// The notes that name a file in this folder.
  private func paths(in folder: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(at: Self.notes, includingPropertiesForKeys: nil)) ?? []).compactMap {
      guard let data = try? Data(contentsOf: $0), let saved = try? JSONDecoder().decode([String: String].self, from: data) else { return nil }
      return saved["path"].flatMap { $0.hasPrefix(folder.path + "/") ? $0 : nil }
    }
  }

  @Test("the note is there before the file, two saves have one each, and both go at the end")
  func notesWhileSaving() throws {
    try withFolder { folder in
      _ = Self.notes
      let one = UnfinishedExport(.export, in: folder), two = UnfinishedExport(.partial, in: folder)
      #expect(!exists(one.file) && !exists(two.file))
      #expect(Set(paths(in: folder)) == [one.file.path, two.file.path])
      try Data("synthetic".utf8).write(to: one.file)
      one.end()
      #expect(paths(in: folder).count == 2) // still there, so the next start has to know it
      try FileManager.default.removeItem(at: one.file)
      one.end()
      #expect(paths(in: folder) == [two.file.path])
      two.end()
      #expect(paths(in: folder).isEmpty)
    }
  }

  @Test("saves that work and saves that fail leave neither a note nor a hidden file")
  func nothingLeftAfterSaves() throws {
    try withFolder { folder in
      _ = Self.notes
      let image = ExportableImage(type: "public.png", fileExtension: "png", data: Data([1, 2, 3]))
      try ClipboardExporter.exportSecureText("synthetic", to: folder.appendingPathComponent("Saved.txt"))
      try ClipboardExporter.exportImage(image, into: folder)
      let taken = folder.appendingPathComponent("taken", isDirectory: true)
      try FileManager.default.createDirectory(at: taken.appendingPathComponent("full"), withIntermediateDirectories: true)
      #expect(throws: (any Error).self) { try ClipboardExporter.exportImage(image, to: taken) }
      #expect(paths(in: folder).isEmpty)
      #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".") }.isEmpty)
    }
  }
}
