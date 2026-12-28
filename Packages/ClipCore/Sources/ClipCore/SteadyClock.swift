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
/// A second file keeps how much of it is over. Only time that Orbit was running counts, and only if the date went
/// on between the sessions as much as the clock that nobody sets. That one begins again when the Mac restarts, so
/// the hour does too.
final class SteadyClock: @unchecked Sendable {
  private typealias Reading = (time: Double, at: ContinuousClock.Instant)
  static let fileName = ".last-time", aheadFileName = ".last-time-ahead"
  private static let jump = 86_400.0, wait = 3_600.0, saveEvery = 3_600.0
  /// How far the two clocks may be apart after the time between two sessions: the system corrects the date a little.
  private static let correction = 300.0
  /// What the second file holds: the seconds waited, and both clocks then.
  private struct Wait: Codable { var waited, time: Double, at: ContinuousClock.Instant }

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
          waitedBefore = self.ahead == nil ? waitedInEarlierSessions(until: now) : 0
          self.ahead = now
          saveWait(waitedBefore, now)
          return false
        }
        let waited = waitedBefore + passed(since: ahead)
        guard waited >= Self.wait else {
          saveWait(waited, now) // each time: a session can end after seconds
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

  private func waitedInEarlierSessions(until now: Reading) -> Double {
    guard mayHaveAheadFile, let data = FileManager.default.contents(atPath: aheadFile),
          let old = try? JSONDecoder().decode(Wait.self, from: data), old.waited >= 0, old.at <= now.at,
          abs(now.time - old.time - (now.at - old.at) / .seconds(1)) <= Self.correction else { return 0 }
    return old.waited
  }

  private func saveWait(_ waited: Double, _ now: Reading) {
    mayHaveAheadFile = true
    let data = try? JSONEncoder().encode(Wait(waited: waited, time: now.time, at: now.at))
    _ = FileManager.default.createFile(atPath: aheadFile, contents: data, attributes: [.posixPermissions: 0o600])
  }
}
