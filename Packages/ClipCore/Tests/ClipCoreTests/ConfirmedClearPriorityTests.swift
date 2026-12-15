import ClipCore
import Foundation
import Testing

/// The app runs confirmed clears on its `.utility` capture queue. Only the confirmed work is
/// raised; what surrounds it on that queue keeps the queue's priority and place.
@Suite("Priority of confirmed clears on a shared queue")
struct ConfirmedClearPriorityTests {
  private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(String, qos_class_t)] = []
    func add(_ name: String) { lock.withLock { values.append((name, qos_class_self())) } }
    var names: [String] { lock.withLock { values.map(\.0) } }
    var classes: [qos_class_t] { lock.withLock { values.map(\.1) } }
  }

  @Test("A confirmed clear runs at user-initiated priority, in order, between utility work",
        arguments: ClearCommand.allCases)
  func confirmedClearIsRaised(_ command: ClearCommand) async throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let log = Log()
    let queue = DispatchQueue(label: "com.sunnybagal.orbit.tests.shared", qos: .utility)
    let delivery = DispatchQueue(label: "com.sunnybagal.orbit.tests.shared.deliver")
    let dispatcher = ClearHistoryDispatcher(
      store: store, workQueue: queue, deliver: { work in delivery.async(execute: work) }, confirm: { _ in true },
      clearHistory: { log.add("clear") }, clearAll: { log.add("clear") }, deleteLastHour: { _ in log.add("clear") })
    queue.suspend()
    queue.async { log.add("before") }
    #expect(dispatcher.run(command) == .started(command))
    queue.async { log.add("after") }
    queue.resume()
    await dispatcher.drain()
    #expect(log.names == ["before", "clear", "after"])
    #expect(log.classes == [QOS_CLASS_UTILITY, QOS_CLASS_USER_INITIATED, QOS_CLASS_UTILITY])
  }
}
