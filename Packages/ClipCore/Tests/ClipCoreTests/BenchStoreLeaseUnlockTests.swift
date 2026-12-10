import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Benchmark lease unlock under concurrent subprocess spawn")
struct BenchStoreLeaseUnlockTests {
  private final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func stop() { lock.lock(); stopped = true; lock.unlock() }
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
  }

  @Test("Releasing a lease unlocks immediately even while another thread spawns child processes")
  func leaseReleasesDuringConcurrentSubprocessSpawn() throws {
    let root = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let protected = root.appendingPathComponent("ordinary")
    let bench = root.appendingPathComponent("bench")
    try FileManager.default.createDirectory(at: protected, withIntermediateDirectories: true)

    let flag = StopFlag()
    let started = DispatchSemaphore(value: 0)
    let group = DispatchGroup()
    let queue = DispatchQueue(label: "orbit.test.bench-lease-spawner", attributes: .concurrent)
    for _ in 0..<4 {
      group.enter()
      queue.async {
        started.signal()
        while !flag.isStopped {
          let process = Process()
          process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
          try? process.run()
          process.waitUntilExit()
        }
        group.leave()
      }
    }
    for _ in 0..<4 { started.wait() }
    defer {
      flag.stop()
      group.wait()
    }

    // Seed once, then rapidly cycle open/release (and occasional reseed) so the lock
    // transition overlaps sibling threads calling posix_spawn. Without an explicit
    // flock(fd, LOCK_UN) in BenchStoreLease.deinit, Darwin.close(fd) leaves the lock
    // held during the fdcopy..O_CLOEXEC window and immediate re-acquisition throws .inUse.
    do {
      let seeding = try BenchStoreLease.seed(at: bench, protecting: protected)
      try seeding.markReady(itemCount: 42)
    }
    for iteration in 0..<400 {
      if iteration.isMultiple(of: 20) {
        do {
          let reseeding = try BenchStoreLease.seed(at: bench, protecting: protected)
          try reseeding.markReady(itemCount: iteration)
        }
      }
      do {
        let opened = try BenchStoreLease.open(at: bench, protecting: protected)
        #expect(opened.seededItemCount == (iteration / 20) * 20)
        withExtendedLifetime(opened) {}
      }
    }
  }
}
