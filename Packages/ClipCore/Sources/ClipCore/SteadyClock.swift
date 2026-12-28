import Darwin
import Foundation

/// Tells a clock that was set, or that is wrong, from time that went by. Clips must not expire because
/// the date is wrong for a moment.
///
/// The time has to agree with a clock that nobody sets and that runs on during sleep, and at the first
/// look with the last time Orbit knew, kept in a file beside the history. If it is more than a day ahead
/// it counts only once it has run on evenly for an hour. After months switched off that hour is all it costs.
///
/// The hour may lie in several sessions, or someone who quits Orbit after twenty minutes each time never has one.
/// A second file keeps how much of it is over. Only time that Orbit was running counts, and only for the same
/// date line: a clock that went back since then, or on by more than from one day to the next, starts anew.
final class SteadyClock: @unchecked Sendable {
  private typealias Reading = (time: Double, at: ContinuousClock.Instant)
  static let fileName = ".last-time", aheadFileName = ".last-time-ahead"
  private static let jump = 86_400.0, wait = 3_600.0, saveEvery = 3_600.0
  /// Between two sessions. Someone who uses Orbit once a day can be more than 24 hours apart.
  private static let longestPause = 2 * 86_400.0

  /// Tests let hours go by with it.
  var ticks: @Sendable () -> ContinuousClock.Instant = { .now }
  private let file: String, aheadFile: String
  private let lock = NSLock()
  private var known: Reading?, ahead: Reading?, saved: Double?
  /// Seconds of the hour that earlier sessions waited. Their file may be there until it was looked for.
  private var waitedBefore = 0.0, mayHaveAheadFile = true

  init(directory: URL) {
    file = directory.appendingPathComponent(Self.fileName).path
    aheadFile = directory.appendingPathComponent(Self.aheadFileName).path
  }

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
          waitedBefore = self.ahead == nil ? waitedInEarlierSessions(until: now.time) : 0
          self.ahead = now
          saveWait(waitedBefore, at: now.time)
          return false
        }
        let waited = waitedBefore + passed(since: ahead)
        guard waited >= Self.wait else {
          saveWait(waited, at: now.time) // each time: a session can end after seconds
          return false
        }
      }
      known = now
      ahead = nil
      if abs(now.time - (saved ?? 0)) >= Self.saveEvery,
         FileManager.default.createFile(atPath: file, contents: Data(String(now.time).utf8), attributes: [.posixPermissions: 0o600]) {
        saved = now.time
      }
      if mayHaveAheadFile {
        unlink(aheadFile)
        mayHaveAheadFile = false
      }
      return true
    }
  }

  /// The file holds the seconds waited and the time then.
  private func waitedInEarlierSessions(until time: Double) -> Double {
    guard mayHaveAheadFile, let text = try? String(contentsOfFile: aheadFile, encoding: .utf8) else { return 0 }
    let parts = text.split(separator: " ").compactMap { Double($0) }
    guard parts.count == 2, parts[0] >= 0, (0...Self.longestPause).contains(time - parts[1]) else { return 0 }
    return parts[0]
  }

  private func saveWait(_ waited: Double, at time: Double) {
    mayHaveAheadFile = true
    _ = FileManager.default.createFile(atPath: aheadFile, contents: Data("\(waited) \(time)".utf8), attributes: [.posixPermissions: 0o600])
  }
}
