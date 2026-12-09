@testable import ClipCore
import ClipCoreTestSupport
import CryptoKit
import Foundation
import Testing

@Suite("Thumbnail queue bursts and failure caching", .serialized)
struct ThumbnailQueueAndFailureTests {
  /// Deadlock safety net for blocked test generators: long enough to survive heavy
  /// parallel CI waves (>15 s) while `defer` always signals promptly on test exit.
  private static let blockerSafetyTimeout: DispatchTimeInterval = .seconds(60)
  private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<T>(_ body: (inout Value) -> T) -> T {
      lock.withLock { body(&value) }
    }
  }

  /// One-shot async signal triggered from the synchronous thumbnail generator thread.
  private final class AsyncLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
      let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
        guard !fired else { return [] }
        fired = true
        let list = waiters
        waiters.removeAll()
        return list
      }
      pending.forEach { $0.resume() }
    }

    func wait() async {
      await withCheckedContinuation { continuation in
        let shouldResume = lock.withLock { () -> Bool in
          if fired { return true }
          waiters.append(continuation)
          return false
        }
        if shouldResume { continuation.resume() }
      }
    }
  }

  private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private func makeControlledStore(
    label: String = #function,
    thumbnailGenerator: @escaping @Sendable (URL) -> Data?
  ) throws -> (store: ClipStore, directory: URL) {
    let directory = try makeTemporaryStoreDirectory(label)
    let store = try ClipStore(directory: directory, thumbnailGenerator: thumbnailGenerator)
    return (store, directory)
  }

  @Test("M2: a failed thumbnail is attempted once and not retried across repeated lookups or waits")
  func failedThumbnailNotRetried() async throws {
    let attempts = LockedBox(0)
    let (store, directory) = try makeControlledStore { _ in
      attempts.withLock { $0 += 1 }
      return nil
    }
    defer { try? FileManager.default.removeItem(at: directory) }

    let clock = Clock()
    let png = Synthetic.image(width: 96, height: 64, format: .png, seed: 301)
    let id = try #require(store.copy([(T.png, .bytes(png))], clock: clock).0.itemID)
    try await store.drainBackgroundWork()

    #expect(attempts.withLock { $0 } == 1)
    #expect(try store.thumbnailLookup(id) == .unavailable)
    for _ in 0..<5 {
      #expect(try store.thumbnailURL(id) == nil)
      #expect(try store.thumbnailLookup(id) == .unavailable)
    }
    for _ in 0..<3 {
      #expect(try await store.waitForThumbnail(id) == nil)
    }
    try await store.drainBackgroundWork()
    #expect(attempts.withLock { $0 } == 1)
  }

  @Test("M2: real ImageIO failure on corrupt payload transitions from pending to unavailable")
  func realImageIOFailureBecomesUnavailable() async throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    let png = Synthetic.image(width: 80, height: 60, format: .png, seed: 302)
    let id = try #require(store.copy([(T.png, .bytes(png))], clock: clock).0.itemID)
    try await store.drainBackgroundWork()

    let thumbURL = try #require(try store.thumbnailURL(id))
    let hash = thumbURL.lastPathComponent
    let payloadURL = store.directory.appendingPathComponent("blobs").appendingPathComponent(hash)

    // Remove the thumbnail and corrupt the payload so ImageProcessor.thumbnail returns nil.
    try FileManager.default.removeItem(at: thumbURL)
    try Data("not-a-valid-image".utf8).write(to: payloadURL, options: .atomic)

    #expect(try store.thumbnailLookup(id) == .pending)
    try await store.drainBackgroundWork()
    #expect(try store.thumbnailLookup(id) == .unavailable)
    #expect(try store.thumbnailURL(id) == nil)
    #expect(try await store.waitForThumbnail(id) == nil)
  }

  @Test("M2: deleting an item before its thumbnail job runs does not poison its hash")
  func deletingBeforeThumbnailRunsDoesNotPoisonHash() async throws {
    let firstStarted = AsyncLatch()
    let releaseFirst = DispatchSemaphore(value: 0)
    let blockerPNG = Synthetic.image(width: 64, height: 64, format: .png, seed: 303)
    let reusablePNG = Synthetic.image(width: 64, height: 64, format: .png, seed: 304)
    let blockerHash = sha256Hex(blockerPNG)

    let (store, directory) = try makeControlledStore { url in
      if url.lastPathComponent == blockerHash {
        firstStarted.signal()
        _ = releaseFirst.wait(timeout: .now() + Self.blockerSafetyTimeout)
      }
      return ImageProcessor.thumbnail(from: url)
    }
    defer {
      releaseFirst.signal()
      try? FileManager.default.removeItem(at: directory)
    }

    let clock = Clock()
    _ = try store.copy([(T.png, .bytes(blockerPNG))], clock: clock)
    await firstStarted.wait()

    let deletedID = try #require(store.copy([(T.png, .bytes(reusablePNG))], clock: clock).0.itemID)
    try store.delete(deletedID)

    releaseFirst.signal()
    try await store.drainBackgroundWork()

    // Re-ingesting the same bytes must still produce a thumbnail.
    let freshID = try #require(store.copy([(T.png, .bytes(reusablePNG))], clock: clock).0.itemID)
    try await store.drainBackgroundWork()
    let freshThumb = try #require(try store.thumbnailURL(freshID))
    #expect(FileManager.default.fileExists(atPath: freshThumb.path))
  }

  @Test("M1: ready thumbnails stay immediate during a burst and waitForThumbnail prioritizes without draining the burst")
  func burstDoesNotStallReadyOrPrioritizedThumbnails() async throws {
    let olderPNG = Synthetic.image(width: 64, height: 64, format: .png, seed: 400)
    let blockerPNG = Synthetic.image(width: 64, height: 64, format: .png, seed: 401)
    let tailPNGs = (402...405).map { Synthetic.image(width: 64, height: 64, format: .png, seed: UInt64($0)) }
    let newestPNG = Synthetic.image(width: 64, height: 64, format: .png, seed: 406)

    let blockerHash = sha256Hex(blockerPNG)
    let tailHashes = Set(tailPNGs.map(sha256Hex))
    let newestHash = sha256Hex(newestPNG)

    let blockerStarted = AsyncLatch()
    let releaseBlocker = DispatchSemaphore(value: 0)
    let releaseTail = DispatchSemaphore(value: 0)
    let processedOrder = LockedBox<[String]>([])

    let (store, directory) = try makeControlledStore { url in
      let hash = url.lastPathComponent
      processedOrder.withLock { $0.append(hash) }
      if hash == blockerHash {
        blockerStarted.signal()
        _ = releaseBlocker.wait(timeout: .now() + Self.blockerSafetyTimeout)
      } else if tailHashes.contains(hash) {
        _ = releaseTail.wait(timeout: .now() + Self.blockerSafetyTimeout)
      }
      return ImageProcessor.thumbnail(from: url)
    }
    defer {
      releaseBlocker.signal()
      for _ in 0..<tailPNGs.count { releaseTail.signal() }
      try? FileManager.default.removeItem(at: directory)
    }

    let clock = Clock()

    // 1. Pre-populate an older image whose thumbnail is already on disk.
    let olderID = try #require(store.copy([(T.png, .bytes(olderPNG))], clock: clock).0.itemID)
    try await store.drainBackgroundWork()
    let olderThumb = try #require(try store.thumbnailURL(olderID))

    // 2. Capture a burst: blocker runs immediately and stalls; tail items + newest queue behind it.
    _ = try store.copy([(T.png, .bytes(blockerPNG))], clock: clock)
    await blockerStarted.wait()

    for png in tailPNGs {
      _ = try store.copy([(T.png, .bytes(png))], clock: clock)
    }
    let newestID = try #require(store.copy([(T.png, .bytes(newestPNG))], clock: clock).0.itemID)

    // 3. While the burst is stalled, on-disk thumbnails are immediately ready and pending ones don't block.
    #expect(try store.thumbnailLookup(olderID) == .ready(olderThumb))
    #expect(try store.thumbnailLookup(newestID) == .pending)

    // 4. Waiting on the newest item prioritizes it ahead of the blocked tail items.
    let waitTask = Task { try await store.waitForThumbnail(newestID) }
    try await Task.sleep(for: .milliseconds(25))
    releaseBlocker.signal()

    // waitForThumbnail must complete with newest's URL while all tail items remain blocked.
    let newestThumb = try #require(try await waitTask.value)
    #expect(FileManager.default.fileExists(atPath: newestThumb.path))

    let orderBeforeTailRelease = processedOrder.withLock { $0 }
    let newestPosition = try #require(orderBeforeTailRelease.firstIndex(of: newestHash))
    for tailHash in tailHashes {
      if let tailPosition = orderBeforeTailRelease.firstIndex(of: tailHash) {
        #expect(newestPosition < tailPosition)
      }
    }

    for _ in 0..<tailPNGs.count { releaseTail.signal() }
    try await store.drainBackgroundWork()
  }

  @Test("M1: cancelling waitForThumbnail returns promptly without waiting for a stalled burst")
  func cancellingWaitForThumbnailDoesNotWaitForBurst() async throws {
    let blockerPNG = Synthetic.image(width: 64, height: 64, format: .png, seed: 501)
    let queuedPNG = Synthetic.image(width: 64, height: 64, format: .png, seed: 502)
    let blockerHash = sha256Hex(blockerPNG)

    let blockerStarted = AsyncLatch()
    let releaseBlocker = DispatchSemaphore(value: 0)

    let (store, directory) = try makeControlledStore { url in
      if url.lastPathComponent == blockerHash {
        blockerStarted.signal()
        _ = releaseBlocker.wait(timeout: .now() + Self.blockerSafetyTimeout)
      }
      return ImageProcessor.thumbnail(from: url)
    }
    defer {
      releaseBlocker.signal()
      try? FileManager.default.removeItem(at: directory)
    }

    let clock = Clock()
    _ = try store.copy([(T.png, .bytes(blockerPNG))], clock: clock)
    await blockerStarted.wait()
    let queuedID = try #require(store.copy([(T.png, .bytes(queuedPNG))], clock: clock).0.itemID)

    let waitTask = Task { try await store.waitForThumbnail(queuedID) }
    try await Task.sleep(for: .milliseconds(25))

    let cancelStart = ContinuousClock.now
    waitTask.cancel()
    let cancelledResult = try await waitTask.value
    let elapsed = ContinuousClock.now - cancelStart

    #expect(cancelledResult == nil)
    #expect(elapsed < .seconds(1))

    releaseBlocker.signal()
    try await store.drainBackgroundWork()
    let generated = try #require(try store.thumbnailURL(queuedID))
    #expect(FileManager.default.fileExists(atPath: generated.path))
  }

  @Test("Repeated pending lookups deduplicate queued thumbnail generation")
  func repeatedPendingLookupsDeduplicateGeneration() async throws {
    let blockerPNG = Synthetic.image(width: 64, height: 64, format: .png, seed: 601)
    let targetPNG = Synthetic.image(width: 64, height: 64, format: .png, seed: 602)
    let blockerHash = sha256Hex(blockerPNG)
    let targetHash = sha256Hex(targetPNG)

    let blockerStarted = AsyncLatch()
    let releaseBlocker = DispatchSemaphore(value: 0)
    let targetRuns = LockedBox(0)

    let (store, directory) = try makeControlledStore { url in
      let hash = url.lastPathComponent
      if hash == blockerHash {
        blockerStarted.signal()
        _ = releaseBlocker.wait(timeout: .now() + Self.blockerSafetyTimeout)
      } else if hash == targetHash {
        targetRuns.withLock { $0 += 1 }
      }
      return ImageProcessor.thumbnail(from: url)
    }
    defer {
      releaseBlocker.signal()
      try? FileManager.default.removeItem(at: directory)
    }

    let clock = Clock()
    _ = try store.copy([(T.png, .bytes(blockerPNG))], clock: clock)
    await blockerStarted.wait()
    let targetID = try #require(store.copy([(T.png, .bytes(targetPNG))], clock: clock).0.itemID)

    for _ in 0..<5 {
      #expect(try store.thumbnailLookup(targetID) == .pending)
      #expect(try store.thumbnailURL(targetID) == nil)
    }

    releaseBlocker.signal()
    try await store.drainBackgroundWork()
    #expect(targetRuns.withLock { $0 } == 1)
    #expect(try store.thumbnailURL(targetID) != nil)
  }
}
