import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// Another connection may still be finishing with the history when it is opened, such as the last
/// Orbit on its way out. Opening waits for it a moment; nothing after that ever waits.
@Suite("Opening a history that is still in use")
struct OpenWhileLockedTests {
  @Test("Opening waits for another connection's last write")
  func waits() throws {
    let first = try freshStore()
    let directory = first.directory
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try first.copyText("synthetic kept clip", clock: Clock())
    let locked = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
      try? first.db.write { _ in
        locked.signal()
        Thread.sleep(forTimeInterval: 0.3)
      }
      done.signal()
    }
    locked.wait()
    defer { done.wait() }
    let second = try ClipStore(directory: directory)
    #expect(try second.page(.text, limit: 5).items.count == 1)
    #expect(try second.db.read { try Int.fetchOne($0, sql: "PRAGMA busy_timeout") } == 0, "an open history never waits")
  }

  @Test("Opening gives up on a connection that doesn't finish")
  func givesUp() throws {
    let first = try freshStore()
    defer { try? FileManager.default.removeItem(at: first.directory) }
    try first.db.write { _ in
      #expect(throws: DatabaseError.self) { _ = try ClipStore(directory: first.directory) }
    }
  }
}
