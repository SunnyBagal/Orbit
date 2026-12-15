import AppKit
import ClipCore
import ClipCoreTestSupport

/// Component regression: delivery is suspended before quit, then another delete is admitted.
@main @MainActor
enum QuitLateUserDeletionAppProbe {
  struct Failure: Error {}
  final class Delivery: @unchecked Sendable {
    let lock = NSLock()
    var work: [@Sendable () -> Void] = []
    var count: Int { lock.withLock { work.count } }
    func append(_ action: @escaping @Sendable () -> Void) { lock.withLock { work.append(action) } }
    func release() {
      let due = lock.withLock { let due = work; work = []; return due }
      due.forEach { $0() }
    }
  }
  static func need(_ value: Bool) throws { if !value { throw Failure() } }
  static func turns() async { for _ in 0..<100 { await Task.yield() } }
  static func main() async {
    do {
      let directory = try makeTemporaryStoreDirectory()
      defer { try? FileManager.default.removeItem(at: directory) }
      let store = try ClipStore(directory: directory)
      let queue = DispatchQueue(label: "orbit.probe.late-delete"), delivery = Delivery()
      let dispatcher = ClearHistoryDispatcher(store: store, workQueue: queue,
        deliver: { delivery.append($0) }, confirm: { _ in true }, clearHistory: {})
      dispatcher.run(.clearHistory)
      await withCheckedContinuation { c in queue.async { c.resume() } }
      let tracker = PendingUserDeletes(), quit = NormalQuitCoordinator()
      let rebuilder = SearchIndexRebuilder(store: store, queue: queue, schedule: { _, _ in })
      store.setSingleDeleteHandler { [weak rebuilder] in rebuilder?.singleDeleteCommitted() }
      var replies = 0, notices = 0, errorUI = 0
      let suite = "orbit-t62-" + UUID().uuidString
      guard let defaults = UserDefaults(suiteName: suite) else { throw Failure() }
      tracker.deferFailure = { failure in
        notices += 1
        defaults.set(failure.rawValue, forKey: "OrbitQuitDeletionFailure")
        _ = defaults.synchronize()
        return true
      }
      let waiting = quit.request(isBench: false, clearOnQuit: false, confirmedDeletion: dispatcher,
        searchRebuild: rebuilder, userDeletes: tracker, stop: {}, drain: {}, clear: {},
        onClearFailure: { _ in errorUI += 1 }, reply: { replies += 1 })
      try need(waiting)
      // The tracker was empty at request(). Both tokens are accepted afterwards.
      let success = tracker.begin(), failed = tracker.begin()
      for _ in 0..<1000 { if delivery.count == 2 { break }; await Task.yield() }
      try need(delivery.count == 2)
      delivery.release()
      await turns()
      print("BOUNDARY replies=\(replies) pendingDeletes=\(!tracker.isEmpty)")
      try need(replies == 0 && !tracker.isEmpty)
      let result = try store.ingest(RecordingSnapshot(changeCount: 1,
        [(PasteboardTypes.plainText, .text("aaa"))]), context: CaptureContext(frontmostAppBundleID: nil))
      guard case .stored(let id) = result else { throw Failure() }
      try store.delete(id)
      _ = tracker.end(success, failure: nil)
      if !tracker.end(failed, failure: .noPermission) { errorUI += 1 }
      for _ in 0..<1000 { if replies > 0 { break }; await Task.yield() }
      try need(replies == 1 && tracker.isEmpty && notices == 1 && errorUI == 0)
      try need(defaults.string(forKey: "OrbitQuitDeletionFailure") == StorageFailure.noPermission.rawValue)
      try need(try !store.isSearchRebuildPending())
      try need(!quit.request(isBench: false, clearOnQuit: false, stop: {}, drain: {}, clear: {},
        onClearFailure: { _ in }, reply: { replies += 1 }))
      print("COMPLETE lateAccepted=2 replies=1 notices=1 errorUI=0 pending=false")
    } catch { print("FAIL late-delete-before-reply"); exit(1) }
  }
}
