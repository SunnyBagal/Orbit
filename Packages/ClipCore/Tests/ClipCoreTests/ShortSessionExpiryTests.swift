import ClipCoreTestSupport
import Foundation
import Testing
@testable import ClipCore

/// After weeks away the clock has to run evenly for an hour before clips expire by it. That hour may lie in
/// several short sessions. All content is made up.
@Suite("Expiry over short sessions")
struct ShortSessionExpiryTests {
  private static let start = Date(timeIntervalSince1970: 1_900_000_000), day = 86_400.0
  private final class Ticks: @unchecked Sendable {
    private let lock = NSLock(), start = ContinuousClock.now
    private var seconds = 0.0
    func pass(_ more: Double) { lock.withLock { seconds += more } }
    var now: ContinuousClock.Instant { lock.withLock { start + .seconds(seconds) } }
  }

  private let ticks = Ticks(), directory: URL
  private var settings = Settings()

  /// Five clips and Expire at seven days, last seen at `start`.
  init() throws {
    settings.ageLimit = 7 * Self.day
    directory = try makeTemporaryStoreDirectory()
    let store = try open()
    for n in 0..<5 {
      _ = try store.ingest(RecordingSnapshot(changeCount: n, [(T.plainText, .text("synthetic \(n)"))]),
                           context: CaptureContext(now: Self.start - Double(n)))
    }
    #expect(try store.enforceLimits(now: Self.start).isEmpty)
  }

  private func open() throws -> ClipStore {
    let store = try ClipStore(directory: directory, settings: settings)
    store.steadyClock.ticks = { [ticks] in ticks.now }
    return store
  }

  /// One session: a pass at its start, and one after each of `minutes`. Returns how many clips expired.
  private func session(at date: Date, minutes: [Double] = [10, 10]) throws -> Int {
    let store = try open()
    var now = date, gone = try store.enforceLimits(now: now).count
    for minute in minutes {
      ticks.pass(minute * 60)
      now += minute * 60
      gone += try store.enforceLimits(now: now).count
    }
    return gone
  }

  @Test("twenty minutes a day after two weeks away: they go in the third session")
  func shortSessions() throws {
    let back = Self.start + 14 * Self.day
    #expect(try session(at: back) == 0)
    #expect(try session(at: back + Self.day) == 0, "40 minutes in all")
    #expect(try session(at: back + 2 * Self.day) == 5)
    #expect(try session(at: back + 3 * Self.day) == 0)
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(".last-time-ahead").path))
  }

  @Test("a clock that was wrong and is right again starts anew, also over sessions")
  func wrongClock() throws {
    let wrong = Self.start + 5 * 365 * Self.day
    #expect(try session(at: wrong, minutes: [10, 40]) == 0)
    #expect(try session(at: Self.start + 3_600) == 0, "right again")
    #expect(try session(at: wrong + Self.day, minutes: [10, 40]) == 0, "the 50 minutes before don't count")
  }

  @Test("a clock that goes back between two sessions, and is still ahead, starts anew")
  func goesBack() throws {
    let wrong = Self.start + 5 * 365 * Self.day
    #expect(try session(at: wrong, minutes: [10, 40]) == 0)
    #expect(try session(at: Self.start + 14 * Self.day, minutes: [10, 40]) == 0)
    #expect(try session(at: Self.start + 15 * Self.day, minutes: [15]) == 5)
  }

  @Test("a second jump forward starts anew: another date was never looked at for an hour")
  func jumpsAgain() throws {
    #expect(try session(at: Self.start + 2 * Self.day + 3_600, minutes: [10, 49]) == 0)
    #expect(try session(at: Self.start + 5 * 365 * Self.day, minutes: [1, 40]) == 0)
  }

  @Test("a copy after 45 seconds a day: they go in the end")
  func veryShortSessions() throws {
    var sessions = 0
    while sessions < 100, try session(at: Self.start + Double(14 + sessions) * Self.day, minutes: [0.75]) == 0 { sessions += 1 }
    #expect(sessions < 100)
  }

  @Test("the minutes between the last copy and the quit count too")
  func untilQuit() throws {
    let back = Self.start + 14 * Self.day
    #expect(try session(at: back, minutes: []) == 0)
    let store = try open()
    #expect(try store.enforceLimits(now: back + Self.day).isEmpty)
    ticks.pass(50 * 60)
    store.noteTime(now: back + Self.day + 50 * 60)
    #expect(try session(at: back + 2 * Self.day, minutes: [15]) == 5)
  }

  @Test("time that Soltro wasn't running doesn't count")
  func betweenSessions() throws {
    let back = Self.start + 14 * Self.day
    for n in 0..<20 { #expect(try session(at: back + Double(n) * Self.day, minutes: []) == 0) }
  }
}
