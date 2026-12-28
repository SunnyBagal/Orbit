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
/// A second file keeps how much of it is over. Only time that Orbit was running counts, and only while the date has
/// gone on since the first look of the wait as much as the clock that nobody sets. That one begins again when the Mac
/// restarts, so the hour does too.
final class SteadyClock: @unchecked Sendable {
  private typealias Reading = (time: Double, at: ContinuousClock.Instant)
  static let fileName = ".last-time", aheadFileName = ".last-time-ahead"
  private static let jump = 86_400.0, wait = 3_600.0, saveEvery = 3_600.0
  /// How far the two clocks may drift apart during the whole wait: the system corrects the date a little.
  private static let correction = 300.0
  /// What the second file holds: the seconds waited, and both clocks at the first look of the wait. Those never
  /// move, or many small changes of the date would add up unseen.
  private struct Wait: Codable { var waited, time: Double, at: ContinuousClock.Instant }

  /// Tests let hours go by with it.
  var ticks: @Sendable () -> ContinuousClock.Instant = { .now }
  private let file: String, aheadFile: String
  private let lock = NSLock()
  /// `ahead`: this session's first look at the date it waits for. `first`: the first of all sessions.
  private var known: Reading?, ahead: Reading?, first: Reading?, saved: Double?
  /// Seconds of the hour that earlier sessions waited. Their file may be there until it was looked for.
  private var waitedBefore = 0.0, mayHaveAheadFile = true

  init(directory: URL) {
    file = directory.appendingPathComponent(Self.fileName).path
    aheadFile = directory.appendingPathComponent(Self.aheadFileName).path
  }

  /// `accepts`: false only notes the time. An hour that is over is then left for the next look, which can use it.
  func isSteady(at date: Date, accepts: Bool = true) -> Bool {
    lock.withLock {
      let now: Reading = (date.timeIntervalSince1970, ticks())
      func passed(since old: Reading) -> Double { (now.at - old.at) / .seconds(1) }
      if known == nil, let text = try? String(contentsOfFile: file, encoding: .utf8), let last = Double(text) {
        known = (last, now.at)
        saved = last
      }
      if let known, now.time - known.time - passed(since: known) > Self.jump {
        if ahead == nil, let old = earlierWait() {
          (first, waitedBefore) = ((old.time, old.at), old.waited)
          ahead = now
        }
        if let first, first.at <= now.at, abs(now.time - first.time - passed(since: first)) <= Self.correction {} else {
          (first, ahead, waitedBefore) = (now, now, 0)
        }
        let waited = waitedBefore + passed(since: ahead ?? now)
        guard waited >= Self.wait, accepts else {
          saveWait(waited, since: first ?? now) // each time: a session can end after seconds
          return false
        }
      }
      known = now
      (ahead, first) = (nil, nil)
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

  private func earlierWait() -> Wait? {
    guard mayHaveAheadFile, let data = FileManager.default.contents(atPath: aheadFile),
          let old = try? JSONDecoder().decode(Wait.self, from: data), old.waited >= 0 else { return nil }
    return old
  }

  private func saveWait(_ waited: Double, since first: Reading) {
    mayHaveAheadFile = true
    let data = try? JSONEncoder().encode(Wait(waited: waited, time: first.time, at: first.at))
    _ = FileManager.default.createFile(atPath: aheadFile, contents: data, attributes: [.posixPermissions: 0o600])
  }
}
