import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// The confirmed Delete Last Hour command: prompt, when the hour is fixed, routing and failures.
/// `DeleteLastHourTests` covers which items the store removes. Everything copied is synthetic.
@Suite("Confirmed Delete Last Hour command")
struct DeleteLastHourCommandTests {
  private let start = Date(timeIntervalSince1970: 1_800_000_000)

  private enum Event: Equatable {
    case confirm(ClearCommand), clock, delete(Date), clearHistory, clearAll
    case refresh(ClearCommand), error(ClearCommand, String), completed(ClearHistoryDispatcher.Outcome)
  }

  /// Ordered events plus a clock the test moves by hand.
  private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [Event] = []
    private var _now: Date
    init(now: Date) { _now = now }
    var events: [Event] { lock.withLock { _events } }
    func add(_ event: Event) { lock.withLock { _events.append(event) } }
    func advance(_ seconds: TimeInterval) { lock.withLock { _now += seconds } }
    func readClock() -> Date { lock.withLock { _events.append(.clock); return _now } }
  }

  private struct SyntheticFailure: Error, CustomStringConvertible {
    var description: String { "synthetic private detail" }
  }

  private func delivery() -> @Sendable (@escaping @Sendable () -> Void) -> Void {
    let queue = DispatchQueue(label: "com.sunnybagal.orbit.tests.hour.deliver")
    return { work in queue.async(execute: work) }
  }

  private func put(_ store: ClipStore, _ text: String, at date: Date, changeCount: Int,
                   extra: [(String, Provider)] = []) throws -> ItemID {
    let snapshot = RecordingSnapshot(changeCount: changeCount, [(T.plainText, .text(text))] + extra)
    return try #require(store.ingest(
      snapshot, context: CaptureContext(frontmostAppBundleID: "com.example.app", now: date)).itemID)
  }

  @Test("The prompt is distinct and says what goes and what stays")
  func confirmationCopy() {
    let hour = ClearCommand.deleteLastHour
    let others = ClearCommand.allCases.filter { $0 != hour }
    #expect(others.count == 2)
    #expect(hour.menuTitle == "Delete Last Hour…")
    #expect(hour.confirmation.command == hour)
    #expect(hour.confirmation.preservesPins)
    #expect(hour.confirmation.confirmButtonTitle == "Delete Last Hour")
    #expect(hour.confirmation.cancelButtonTitle == "Cancel")
    for phrase in ["permanently", "unpinned items last copied in the past hour", "Older items copied again",
                   "deleted entirely", "Pinned items stay"] {
      #expect(hour.confirmation.message.contains(phrase))
    }
    for other in others {
      #expect(hour.menuTitle != other.menuTitle)
      #expect(hour.failureTitle != other.failureTitle)
      #expect(hour.confirmation.title != other.confirmation.title)
      #expect(hour.confirmation.message != other.confirmation.message)
      #expect(hour.confirmation.confirmButtonTitle != other.confirmation.confirmButtonTitle)
    }
  }

  @Test("Cancel reads no clock, deletes nothing and reports nothing")
  func cancel() async throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let recent = try put(store, "synthetic recent", at: start - 60, changeCount: 1)
    let log = Log(now: start)
    let dispatcher = ClearHistoryDispatcher(
      store: store, deliver: delivery(),
      confirm: { log.add(.confirm($0.command)); return false },
      onRefresh: { log.add(.refresh($0)) }, onError: { log.add(.error($0, $1)) },
      onCompleted: { log.add(.completed($0)) },
      now: { log.readClock() }
    )
    #expect(dispatcher.run(.deleteLastHour) == .cancelled(.deleteLastHour))
    #expect(!dispatcher.isClearing)
    await dispatcher.drain()
    #expect(log.events == [.confirm(.deleteLastHour)])
    #expect(try store.page(.text).items.map(\.id) == [recent])
  }

  @Test("The hour ends when the user confirms, not when the prompt opens or the queue gets to it")
  func hourIsFixedAtConfirmation() async throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let log = Log(now: start)
    let queue = DispatchQueue(label: "com.sunnybagal.orbit.tests.hour.work")
    let dispatcher = ClearHistoryDispatcher(
      store: store, workQueue: queue, deliver: delivery(),
      confirm: { prompt in
        log.advance(600)  // The prompt stays open for ten minutes.
        log.add(.confirm(prompt.command))
        return true
      },
      onRefresh: { log.add(.refresh($0)) }, onError: { log.add(.error($0, $1)) },
      onCompleted: { log.add(.completed($0)) },
      now: { log.readClock() },
      deleteLastHour: { log.add(.delete($0)) }
    )
    queue.suspend()  // Earlier work still holds the queue.
    #expect(dispatcher.run(.deleteLastHour) == .started(.deleteLastHour))
    #expect(log.events == [.confirm(.deleteLastHour), .clock])
    #expect(dispatcher.isClearing)
    log.advance(7_200)
    queue.resume()
    await dispatcher.drain()
    #expect(log.events == [
      .confirm(.deleteLastHour), .clock, .delete(start + 600), .refresh(.deleteLastHour),
      .completed(.cleared(command: .deleteLastHour, ranOffMainThread: true)),
    ])
    #expect(!dispatcher.isClearing)
  }

  @Test("With nothing injected, it deletes the real last hour from the store")
  func defaultRouteAndClock() async throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let now = Date()
    let old = try put(store, "synthetic old", at: now - 7_200, changeCount: 1)
    let pinned = try put(store, "synthetic pinned", at: now - 60, changeCount: 2)
    try store.pin(pinned)
    _ = try put(store, "synthetic recent", at: now - 60, changeCount: 3)
    _ = try put(store, "synthetic recopied", at: now - 9_000, changeCount: 4)
    _ = try put(store, "synthetic recopied", at: now - 30, changeCount: 5)
    let future = try put(store, "synthetic future", at: now + 7_200, changeCount: 6)
    #expect(try store.page(.text).items.count == 5)

    let log = Log(now: start)
    let dispatcher = ClearHistoryDispatcher(
      store: store, deliver: delivery(), confirm: { _ in true },
      onRefresh: { log.add(.refresh($0)) }, onError: { log.add(.error($0, $1)) },
      onCompleted: { log.add(.completed($0)) }
    )
    #expect(dispatcher.run(.deleteLastHour) == .started(.deleteLastHour))
    await dispatcher.drain()
    #expect(try Set(store.page(.text).items.map(\.id)) == [old, pinned, future])
    #expect(try store.pins(.text).map(\.id) == [pinned])
    #expect(log.events == [
      .refresh(.deleteLastHour), .completed(.cleared(command: .deleteLastHour, ranOffMainThread: true)),
    ])
  }

  @Test("An error after the items are gone refreshes first, then reports only its type")
  func failureAfterCommit() async throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let old = try put(store, "synthetic old", at: start - 7_200, changeCount: 1)
    _ = try put(store, "synthetic recent", at: start - 60, changeCount: 2)
    let log = Log(now: start)
    let dispatcher = ClearHistoryDispatcher(
      store: store, deliver: delivery(), confirm: { _ in true },
      onRefresh: { command in
        // The refresh must already see the committed deletion.
        let remaining = try? store.page(.text).items.map(\.id)
        #expect(remaining == [old])
        log.add(.refresh(command))
      },
      onError: { log.add(.error($0, $1)) }, onCompleted: { log.add(.completed($0)) },
      now: { log.readClock() },
      deleteLastHour: { instant in
        log.add(.delete(instant))
        try store.deleteLastHour(endingAt: instant)
        throw SyntheticFailure()
      }
    )
    #expect(dispatcher.run(.deleteLastHour) == .started(.deleteLastHour))
    await dispatcher.drain()
    #expect(log.events == [
      .clock, .delete(start), .refresh(.deleteLastHour), .error(.deleteLastHour, "SyntheticFailure"),
      .completed(.failed(command: .deleteLastHour, errorType: "SyntheticFailure", ranOffMainThread: true)),
    ])
    #expect(!dispatcher.isClearing)
  }

  @Test("The store's own file error takes the same path, and running it again finishes the cleanup")
  func storeFailureThenRetry() async throws {
    try #require(geteuid() != 0, "root ignores the folder permission this fault relies on")
    let store = try freshStore()
    let blobs = store.directory.appendingPathComponent("blobs")
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blobs.path)
      try? FileManager.default.removeItem(at: store.directory)
    }
    _ = try put(store, "synthetic payload", at: start - 60, changeCount: 1,
                extra: [("com.example.blob", .bytes(Synthetic.bytes(count: 8_192, seed: 391)))])
    try #require(try store.diskUsage().blobFileCount == 1)
    let start = start
    let log = Log(now: start)
    let dispatcher = ClearHistoryDispatcher(
      store: store, deliver: delivery(), confirm: { _ in true },
      onRefresh: { log.add(.refresh($0)) }, onError: { command, _ in log.add(.error(command, "any")) },
      now: { start }
    )
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: blobs.path)
    dispatcher.run(.deleteLastHour)
    await dispatcher.drain()
    #expect(log.events == [.refresh(.deleteLastHour), .error(.deleteLastHour, "any")])
    #expect(try store.page(.text).items.isEmpty)
    #expect(try store.diskUsage().orphanBlobCount == 1)

    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blobs.path)
    dispatcher.run(.deleteLastHour)
    await dispatcher.drain()
    #expect(log.events.count == 3 && log.events.last == .refresh(.deleteLastHour))
    #expect(try store.diskUsage().blobFileCount == 0)
  }

  @Test("Clear History and Clear All keep their own routes and never read the clock",
        arguments: [ClearCommand.clearHistory, .clearAll])
  func otherCommandsUnchanged(_ command: ClearCommand) async throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let log = Log(now: start)
    let dispatcher = ClearHistoryDispatcher(
      store: store, deliver: delivery(), confirm: { _ in true },
      onCompleted: { log.add(.completed($0)) },
      clearHistory: { log.add(.clearHistory) }, clearAll: { log.add(.clearAll) },
      now: { log.readClock() }, deleteLastHour: { log.add(.delete($0)) }
    )
    dispatcher.run(command)
    await dispatcher.drain()
    #expect(log.events == [
      command == .clearHistory ? .clearHistory : .clearAll,
      .completed(.cleared(command: command, ranOffMainThread: true)),
    ])
  }
}
