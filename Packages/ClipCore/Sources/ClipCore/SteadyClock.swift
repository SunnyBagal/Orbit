import Foundation

/// Tells a clock that was set, or that is wrong, from time that went by. Clips must not expire because
/// the date is wrong for a moment.
///
/// The time has to agree with a clock that nobody sets and that runs on during sleep, and at the first
/// look with the last time Orbit knew, kept in a file beside the history. If it is more than a day ahead
/// it counts only once it has run on evenly for an hour. After months switched off that hour is all it costs.
final class SteadyClock: @unchecked Sendable {
  private typealias Reading = (time: Double, at: ContinuousClock.Instant)
  static let fileName = ".last-time"
  private static let jump = 86_400.0, wait = 3_600.0, saveEvery = 3_600.0

  /// Tests let hours go by with it.
  var ticks: @Sendable () -> ContinuousClock.Instant = { .now }
  private let file: String
  private let lock = NSLock()
  private var known: Reading?, ahead: Reading?, saved: Double?

  init(directory: URL) { file = directory.appendingPathComponent(Self.fileName).path }

  func isSteady(at date: Date) -> Bool {
    lock.withLock {
      let now: Reading = (date.timeIntervalSince1970, ticks())
      func passed(since old: Reading) -> Double { (now.at - old.at) / .seconds(1) }
      if known == nil, let text = try? String(contentsOfFile: file, encoding: .utf8), let last = Double(text) {
        known = (last, now.at)
        saved = last
      }
      if let known, now.time - known.time - passed(since: known) > Self.jump {
        guard let ahead, abs(now.time - ahead.time - passed(since: ahead)) < Self.jump else {
          self.ahead = now
          return false
        }
        guard passed(since: ahead) >= Self.wait else { return false }
      }
      known = now
      ahead = nil
      if abs(now.time - (saved ?? 0)) >= Self.saveEvery,
         FileManager.default.createFile(atPath: file, contents: Data(String(now.time).utf8), attributes: [.posixPermissions: 0o600]) {
        saved = now.time
      }
      return true
    }
  }
}
