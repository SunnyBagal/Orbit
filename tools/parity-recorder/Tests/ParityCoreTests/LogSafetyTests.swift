import Foundation
import Testing
import ParityCore

@Suite("Log file boundaries")
struct LogSafetyTests {
  let fm = FileManager.default
  let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)

  @Test("A bad generation beyond retention prevents even the initial chmod")
  func refusesSiblings() throws {
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let live = root.appendingPathComponent("log")
    try Data().write(to: live)
    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: live.path)
    let other = root.appendingPathComponent("log.99")
    try fm.createSymbolicLink(at: other, withDestinationURL: live)
    #expect(throws: ParityLog.Failure.self) { try ParityLog(path: live) }
    #expect(try fm.attributesOfItem(atPath: live.path)[.posixPermissions] as? Int == 0o644)
    try fm.removeItem(at: other)
    try fm.linkItem(at: live, to: other)
    #expect(throws: ParityLog.Failure.self) { try ParityLog(path: live) }
  }

  @Test("Summary refuses a linked live file or generation without changing any files")
  func summary() throws {
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let log = root.appendingPathComponent("log")
    let target = root.appendingPathComponent("other")
    try Data().write(to: target)
    try fm.createSymbolicLink(at: log, withDestinationURL: target)
    #expect(throws: LogSummary.Failure.self) { try LogSummary(log: log) }
    try fm.removeItem(at: log)
    try Data().write(to: log)
    let rotated = root.appendingPathComponent("log.7")
    try fm.createSymbolicLink(at: rotated, withDestinationURL: target)
    #expect(throws: LogSummary.Failure.self) { try LogSummary(log: log) }
    try fm.removeItem(at: rotated)
    try fm.linkItem(at: target, to: rotated)
    #expect(throws: LogSummary.Failure.self) { try LogSummary(log: log) }
    #expect(try fm.contentsOfDirectory(atPath: root.path).sorted() == ["log", "log.7", "other"])
  }

  @Test("A competing writer fails before and after rotation, then succeeds after release")
  func singleWriter() throws {
    defer { try? fm.removeItem(at: root) }
    let path = root.appendingPathComponent("log")
    do {
      let first = try ParityLog(path: path, maxBytes: 1)
      defer { withExtendedLifetime(first) {} }
      #expect(throws: ParityLog.Failure.self) { try ParityLog(path: path) }
      let record = DiffRecord(eventID: "1000-1", stage: .keep, ours: .kept, theirs: .skipped)
      try first.append(record)
      try first.append(record)
      #expect(throws: ParityLog.Failure.self) { try ParityLog(path: path) }
      _ = try ParityLog(path: root.appendingPathComponent("independent"))
    }
    _ = try ParityLog(path: path)
  }

  @Test("Rotation leaves an unexpected directory and its contents untouched")
  func nonRecursive() throws {
    defer { try? fm.removeItem(at: root) }
    let log = try ParityLog(path: root.appendingPathComponent("log"), maxBytes: 1, keep: 1)
    let record = DiffRecord(eventID: "1000-1", stage: .keep, ours: .kept, theirs: .skipped)
    try log.append(record)
    try fm.createDirectory(at: log.file(1), withIntermediateDirectories: false)
    let sentinel = log.file(1).appendingPathComponent("keep")
    try Data().write(to: sentinel)
    #expect(throws: ParityLog.Failure.self) { try log.append(record) }
    #expect(fm.fileExists(atPath: sentinel.path))
  }

  @Test("Store roots, their descendants, writable folders and redirected ancestors are refused")
  func directories() throws {
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let stores = ["one", "two"].map { root.appendingPathComponent($0) }
    for store in stores {
      let alias = URL(fileURLWithPath: "/System/Volumes/Data" + store.path + "/nested/file", isDirectory: false)
      for path in [store, store.appendingPathComponent("nested/file"), alias] {
        #expect(throws: ParityLog.Failure.self) { try LogDestination(path, excluding: stores) }
      }
    }
    let link = root.appendingPathComponent("link")
    try fm.createSymbolicLink(at: link, withDestinationURL: root)
    #expect(throws: ParityLog.Failure.self) { try ParityLog(path: link.appendingPathComponent("new/log")) }
    #expect(!fm.fileExists(atPath: root.appendingPathComponent("new").path))
    try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: root.path)
    #expect(throws: ParityLog.Failure.self) { try ParityLog(path: root.appendingPathComponent("log")) }
    #expect(try fm.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int == 0o777)
  }
}
