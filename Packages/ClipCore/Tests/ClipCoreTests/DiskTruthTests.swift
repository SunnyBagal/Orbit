@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// Trial only (T570), never merged: what a small disk says it has free, and what fits.
@Suite("T570 what a full disk says", .serialized)
struct DiskTruthTests {
  private func free(_ url: URL) -> Int {
    var disk = statfs()
    return statfs(url.path, &disk) == 0 ? Int(disk.f_bavail) * Int(disk.f_bsize) >> 10 : -1
  }
  /// The free K at once and for the next 1.5 seconds.
  private func watch(_ url: URL) -> [Int] { (0..<15).map { _ in defer { usleep(100_000) }; return free(url) } }

  /// Adds to the filler until `megabytes` are left (nil: until nothing fits). Says whether the disk refused.
  private func fill(_ url: URL, _ megabytes: Int?) -> Bool {
    let descriptor = open(url.appendingPathComponent("filler").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    defer { _ = close(descriptor) }
    for size in megabytes == nil ? [1 << 20, 1 << 16, 1 << 12] : [1 << 20] {
      let block = Data(repeating: 0x41, count: size)
      while megabytes.map({ free(url) > $0 << 10 }) ?? true {
        if block.withUnsafeBytes({ write(descriptor, $0.baseAddress!, size) }) <= 0 { if megabytes == nil { break } else { return true } }
        if megabytes != nil { _ = fsync(descriptor) }
      }
      _ = fsync(descriptor)
    }
    return megabytes == nil
  }

  @Test("free and full", arguments: 0..<4)
  func truth(_ round: Int) throws {
    for left in [24, 11, nil] {
      try FullDiskTests().withSmallDisk { url in
        let store = try ClipStore(directory: url.appendingPathComponent("Orbit", isDirectory: true)), clock = Clock()
        for n in 0..<50 { _ = try store.copyText("synthetic \(n)", clock: clock) }
        let refused = fill(url, left)
        print("T570 disk \(left.map { "leave \($0)" } ?? "full") | refused \(refused) | free K \(watch(url))")
        guard left == nil else { return }
        let start = Date(), loan = store.reserve.borrow()
        var fits: Double?
        while fits == nil, Date().timeIntervalSince(start) < 5 {
          let test = open(url.appendingPathComponent("test").path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
          let block = Data(repeating: 0x42, count: 8 << 20)
          if test >= 0, block.withUnsafeBytes({ write(test, $0.baseAddress!, block.count) }) == block.count, fsync(test) == 0 { fits = Date().timeIntervalSince(start) }
          if test >= 0 { _ = close(test) }
          unlink(url.appendingPathComponent("test").path)
          if fits == nil { usleep(20_000) }
        }
        print("T570 disk room given up | 8 MB fit after \(fits.map { "\(Int($0 * 1000)) ms" } ?? "NEVER in 5 s") | free K \(watch(url))")
        loan.end()
      }
    }
  }
}
