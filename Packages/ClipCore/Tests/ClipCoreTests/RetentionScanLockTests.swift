import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// Issue 198: a retention pass must not hold the store's queue for a whole blob scan.
/// The app reads panel rows through the same queue (often on the main thread), so a
/// scan held under one read or write stalls them for its full length.
@Suite("Retention scans and concurrent reads (issue 198)")
struct RetentionScanLockTests {
  /// Thread-safe flags shared by the scanning and reading threads.
  private final class Progress: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var completedDuringScan = 0

    var isFinished: Bool { lock.withLock { finished } }
    var readsDuringScan: Int { lock.withLock { completedDuringScan } }
    func finish() { lock.withLock { finished = true } }
    func recordRead() { lock.withLock { if !finished { completedDuringScan += 1 } } }
  }

  @Test("Reads complete while an eviction pass scans thousands of blob files; its counts stay exact")
  func readsInterleaveWithRetentionScan() throws {
    var settings = Settings()
    settings.historyLimit = 100_000
    let store = try freshStore(settings)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    _ = try store.copy([
      (T.plainText, .text("synthetic scan item")),
      ("com.example.blob", .bytes(Synthetic.bytes(count: 8_192, seed: 198))),
    ], clock: Clock())

    // Synthetic, unreferenced payload names: enough files that a scan takes far longer
    // than a read. They hold one byte each and no clipboard content.
    let planted = 4_000
    let blobs = store.directory.appendingPathComponent("blobs", isDirectory: true)
    for index in 1...planted {
      let name = String(format: "%064x", index)
      #expect(FileManager.default.createFile(atPath: blobs.appendingPathComponent(name).path, contents: Data([1])))
    }

    let progress = Progress()
    let readerStarted = DispatchSemaphore(value: 0)
    let readerDone = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
      readerStarted.signal()
      while !progress.isFinished {
        _ = try? store.initialSelection()
        progress.recordRead()
      }
      readerDone.signal()
    }
    readerStarted.wait()
    let report = try store.evict()
    progress.finish()
    readerDone.wait()

    // Holding the queue for the whole pass lets at most the read already in flight finish.
    #expect(progress.readsDuringScan >= 20, "reads waited for the whole scan: \(progress.readsDuringScan)")
    // Orphans are left to the launch sweep (SPEC capture pipeline 10); counts are exact.
    #expect(report.evictedItems.isEmpty)
    #expect(report.usageAfter.blobFileCount == planted + 1)
    #expect(report.usageAfter.orphanBlobCount == planted)
  }

  @Test("Disk usage counts every file across batches, including thumbnails")
  func batchedUsageIsExact() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    _ = try store.copy([
      (T.plainText, .text("synthetic usage item")),
      ("com.example.blob", .bytes(Synthetic.bytes(count: 8_192, seed: 199))),
    ], clock: Clock())
    let before = try store.diskUsage()

    let planted = 700  // more than two batches
    for folder in ["blobs", "thumbnails"] {
      let directory = store.directory.appendingPathComponent(folder, isDirectory: true)
      for index in 1...planted {
        let name = String(format: "%064x", index)
        FileManager.default.createFile(atPath: directory.appendingPathComponent(name).path, contents: Data([1, 2]))
      }
    }
    let after = try store.diskUsage()
    #expect(after.blobFileCount == before.blobFileCount + planted)
    #expect(after.orphanBlobCount == before.orphanBlobCount + planted)
    #expect(after.blobBytes == before.blobBytes + 2 * planted * 2)
  }
}
