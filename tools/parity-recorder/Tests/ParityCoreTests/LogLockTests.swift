import Darwin
import Foundation
import Testing
@testable import ParityCore

@Suite("Parity log folder contention")
struct LogLockTests {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  let record = DiffRecord(eventID: "1000-1", stage: .keep, ours: .kept, theirs: .skipped)

  private func holdingReader(_ wait: Duration, _ body: (ParityLog, Int32) throws -> Void) throws {
    let path = folder.appendingPathComponent("log")
    defer { try? FileManager.default.removeItem(at: folder) }
    let writer = try ParityLog(path: path, lockWait: wait)
    let reader = try LogDirectory(LogDestination(path, excluding: []), create: false)
    defer { withExtendedLifetime(reader) {} }
    try #require(flock(reader.fd, LOCK_SH | LOCK_NB) == 0)
    try body(writer, reader.fd)
  }

  @Test("An append waits for a short summary and writes exactly once")
  func shortReader() throws {
    try holdingReader(.seconds(1)) { writer, fd in
      let released = DispatchSemaphore(value: 0)
      DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) {
        _ = flock(fd, LOCK_UN)
        released.signal()
      }
      defer { released.wait() }
      try writer.append(record)
      #expect(try LogSummary(log: writer.path).recordCount == 1)
    }
  }

  @Test("A folder held by another log also bounds startup and summary waits")
  func busyDirectory() throws {
    let path = folder.appendingPathComponent("log")
    defer { try? FileManager.default.removeItem(at: folder) }
    let other = try LogDirectory(LogDestination(path, excluding: []), create: true)
    try Data().write(to: path)
    try other.locked(LOCK_EX) {
      #expect(throws: ParityLog.Failure.self) { try ParityLog(path: path, lockWait: .milliseconds(20)) }
      #expect(throws: LogSummary.Failure.self) { try LogSummary(log: path, lockWait: .milliseconds(20)) }
    }
    let writer = try ParityLog(path: path)
    try writer.append(record)
    #expect(try LogSummary(log: path).recordCount == 1)
  }

  @Test("A sustained reader gives a bounded error without writing or losing the writer lock")
  func sustainedReader() throws {
    try holdingReader(.milliseconds(30)) { writer, fd in
      do {
        try writer.append(record)
        Issue.record("append ignored the directory lock")
      } catch let failure as ParityLog.Failure {
        #expect(failure.reason == "parity log folder busy")
      }
      do {
        _ = try ParityLog(path: writer.path, lockWait: .zero)
        Issue.record("second writer acquired the live log")
      } catch let failure as ParityLog.Failure {
        #expect(failure.reason == "parity log already in use")
      }
      try #require(flock(fd, LOCK_UN) == 0)
      try writer.append(record)
      #expect(try LogSummary(log: writer.path).recordCount == 1)
    }
  }
}
