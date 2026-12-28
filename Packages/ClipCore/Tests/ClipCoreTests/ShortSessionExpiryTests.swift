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
    private var seconds = 0.0, date = ShortSessionExpiryTests.start
    func pass(_ more: Double) { lock.withLock { seconds += more; date += more } }
    /// The date moves on to `next`. That took as long as it says, unless the clock was set or the Mac restarted.
    func go(to next: Date, really: Double?) { lock.withLock { seconds += really ?? next.timeIntervalSince(date); date = next } }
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
  /// `really`: the seconds that went by since the last one, if the date says something else.
  private func session(at date: Date, really: Double? = nil, minutes: [Double] = [10, 10]) throws -> Int {
    ticks.go(to: date, really: really)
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
    #expect(try session(at: wrong, really: 60, minutes: [10, 40]) == 0)
    #expect(try session(at: Self.start + 3_600, really: 60) == 0, "right again")
    #expect(try session(at: wrong + Self.day, really: 60, minutes: [10, 40]) == 0, "the 50 minutes before don't count")
  }

  @Test("a clock that goes back between two sessions, and is still ahead, starts anew")
  func goesBack() throws {
    let wrong = Self.start + 5 * 365 * Self.day
    #expect(try session(at: wrong, really: 60, minutes: [10, 40]) == 0)
    #expect(try session(at: Self.start + 14 * Self.day, really: 60, minutes: [10, 40]) == 0)
    #expect(try session(at: Self.start + 15 * Self.day, minutes: [15]) == 5)
  }

  @Test("a second jump forward starts anew: another date was never looked at for an hour")
  func jumpsAgain() throws {
    #expect(try session(at: Self.start + 2 * Self.day + 3_600, minutes: [10, 49]) == 0)
    #expect(try session(at: Self.start + 5 * 365 * Self.day, really: 60, minutes: [1, 40]) == 0)
  }

  /// 59 minutes at a date at which nothing has expired yet, and then one more at a date at which all of it has.
  @Test("a clock that is set 36 hours ahead between two sessions starts anew")
  func jumpsByLessThanTwoDays() throws {
    let back = Self.start + 6.5 * Self.day
    #expect(try session(at: back, minutes: [1, 58]) == 0)
    #expect(try session(at: back + 59 * 60 + 1.5 * Self.day, really: 60, minutes: [1]) == 0)
  }

  /// 58 minutes, the date 18 hours ahead, quit, and the same again: each time less than a day.
  @Test("a clock that is set ahead in two steps, each inside a session, starts anew")
  func jumpsInsideSessions() throws {
    let back = Self.start + 6 * Self.day
    ticks.go(to: back, really: nil)
    for (minutes, from) in [(58.0, back), (1.0, back + 59 * 60 + 18 * 3_600)] {
      let store = try open()
      #expect(try store.enforceLimits(now: from).isEmpty)
      ticks.pass(minutes * 60)
      #expect(try store.enforceLimits(now: from + minutes * 60).isEmpty)
      ticks.go(to: from + (minutes + 1) * 60 + 18 * 3_600, really: 60)
      #expect(try store.enforceLimits(now: from + (minutes + 1) * 60 + 18 * 3_600).isEmpty)
      store.noteTime(now: from + (minutes + 1) * 60 + 18 * 3_600)
    }
  }

  @Test("a clock that is set four minutes ahead after each of 360 short sessions doesn't add up to a day")
  func manySmallJumps() throws {
    var date = Self.start + 6.1 * Self.day, gone = 0
    for n in 0..<360 {
      gone += try session(at: date, really: n == 0 ? nil : 1, minutes: [1.0 / 6])
      date += 10 + 240
    }
    #expect(gone == 0)
  }

  @Test("a night between two sessions adds up")
  func overNight() throws {
    let evening = Self.start + 14 * Self.day
    #expect(try session(at: evening, minutes: [1, 58]) == 0)
    #expect(try session(at: evening + 10 * 3_600, minutes: [1]) == 5)
  }

  /// The clock that runs through sleep begins again then, so nobody knows how long the pause was.
  @Test("after a restart of the Mac the hour starts anew")
  func restart() throws {
    let back = Self.start + 14 * Self.day
    #expect(try session(at: back, minutes: [1, 58]) == 0)
    #expect(try session(at: back + Self.day, really: -14 * Self.day, minutes: [1, 58]) == 0)
    #expect(try session(at: back + Self.day + 2 * 3_600, minutes: [1]) == 5, "and adds up from there")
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
    ticks.go(to: back + Self.day, really: nil)
    let store = try open()
    #expect(try store.enforceLimits(now: back + Self.day).isEmpty)
    ticks.pass(50 * 60)
    store.noteTime(now: back + Self.day + 50 * 60)
    #expect(try session(at: back + 2 * Self.day, minutes: [15]) == 5)
  }

  @Test("a quit doesn't use the hour up: 21 minutes a week, and the last of them end at a quit")
  func hourEndsAtQuit() throws {
    let back = Self.start + 14 * Self.day
    for week in 0..<3 {
      let date = back + Double(week) * 7 * Self.day
      #expect(try session(at: date, minutes: [5]) == 0)
      let store = try open()
      #expect(try store.enforceLimits(now: date + 5 * 60).isEmpty)
      ticks.pass(16 * 60)
      store.noteTime(now: date + 21 * 60)
    }
    #expect(try session(at: back + 21 * Self.day, minutes: []) == 5)
  }

  @Test("time that Soltro wasn't running doesn't count")
  func betweenSessions() throws {
    let back = Self.start + 14 * Self.day
    for n in 0..<20 { #expect(try session(at: back + Double(n) * Self.day, minutes: []) == 0) }
  }
}
