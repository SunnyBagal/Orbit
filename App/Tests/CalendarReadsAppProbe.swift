import AppKit
import EventKit

/// How often Calendar reads a month's events, and on which thread. EventKit answers only when it is done, so a
/// read on the main thread holds up the window for as long as it takes.
/// Made-up events and a made-up wait, offscreen. No calendar is read and nothing is asked for.
final class MadeUpCalendar: @unchecked Sendable {
  static let wait: TimeInterval = 0.04
  private let lock = NSLock()
  private var all = 0, main = 0, titles = "first"
  var title: String { get { lock.withLock { titles } } set { lock.withLock { titles = newValue } } }
  /// The reads since the last time this was asked.
  func seen() -> (all: Int, main: Int) { lock.withLock { defer { (all, main) = (0, 0) }; return (all, main) } }
  /// Ten events on each day of the month.
  func read(_ month: DateInterval) -> [Appointment] {
    let isMain = Thread.isMainThread, title = lock.withLock { all += 1; main += isMain ? 1 : 0; return titles }
    Thread.sleep(forTimeInterval: Self.wait)
    return stride(from: month.start, to: month.end, by: 8_640).map {
      Appointment(title: title, startDate: $0, endDate: $0.addingTimeInterval(1_800), isAllDay: false, color: .systemBlue)
    }
  }
}

@main @MainActor
enum CalendarReadsAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static let calendar = MadeUpCalendar()

  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func held(_ body: () -> Void) -> Double {
    let clock = ContinuousClock(), took = clock.measure(body)
    return Double(took.components.attoseconds) / 1e15 + Double(took.components.seconds) * 1_000
  }
  static func pause(_ ms: Int = 250) async { try? await Task.sleep(for: .milliseconds(ms)) }

  static func run(inNotch: Bool) async {
    let place = inNotch ? "Notch" : "Library", width: CGFloat = inNotch ? 618 : 760
    let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: width, height: 640), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let page = CalendarPage(inNotch: inNotch), calendar = calendar
    calendar.title = "first"
    page.offscreenRead = { calendar.read($0) }
    page.selectedDate = Calendar.current.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 12))!
    page.frame = NSRect(x: 0, y: 0, width: width, height: 640)
    var marked: Int { page.subviews.filter { ($0 as? DayButton)?.accessibilityLabel()?.hasSuffix(", events") == true }.count }
    var words: [String] { page.subviews.compactMap { ($0 as? NSTextField)?.stringValue } }
    func events(_ title: String) -> Int {
      func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
      return all(page).filter { $0.accessibilityLabel()?.hasPrefix(title + ", ") == true }.count
    }
    /// One thing a person or the Mac does: how long the main thread is held, and the reads it takes until all is quiet.
    func step(_ name: String, reads wanted: Int, _ body: () -> Void) async {
      _ = calendar.seen()
      let ms = held { body(); page.layoutSubtreeIfNeeded() }
      await pause()
      let seen = calendar.seen()
      print("     \(place), \(name): main thread held \(String(format: "%.1f", ms)) ms, \(seen.all) reads, \(seen.main) on the main thread")
      check(seen.all == wanted, "\(place), \(name): \(wanted) reads", "\(seen.all)")
      check(seen.main == 0, "\(place), \(name): none on the main thread", "\(seen.main)")
    }

    await step("open", reads: 1) {
      window.contentView!.addSubview(page)
      check(!words.contains("Nothing planned"), "\(place): it doesn't say Nothing planned before it knows")
    }
    check(marked == 31 && events("first") == 10, "\(place): then every day has its mark, and the day its ten events", "\(marked) days, \(events("first")) events")
    await step("ten sizes", reads: 0) {
      for i in 1...10 { page.frame.size.width = width - CGFloat(i); page.layoutSubtreeIfNeeded() }
    }
    await step("three other days", reads: 0) {
      for day in [11, 12, 13] { (page.subviews.first { ($0 as? DayButton)?.title == "\(day)" } as? DayButton)?.run?() }
    }
    check(events("first") == 10, "\(place): another day has its events", "\(events("first"))")
    await step("next month", reads: 1) { page.selectedDate = Calendar.current.date(from: DateComponents(year: 2026, month: 4, day: 10, hour: 12))! }
    check(marked == 30, "\(place): the next month has its marks", "\(marked) of 30 days")

    calendar.title = "second"
    await step("a changed calendar", reads: 1) { NotificationCenter.default.post(name: .EKEventStoreChanged, object: nil) }
    check(events("second") == 10 && events("first") == 0, "\(place): the changed events are shown", "\(events("second"))")
    calendar.title = "third"
    await step("midnight", reads: 1) { NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil) }
    check(events("third") == 10, "\(place): …and those of the new day")

    // A change while a read is under way: what it brings is old already.
    NotificationCenter.default.post(name: .EKEventStoreChanged, object: nil)
    await pause(15)
    calendar.title = "fourth"
    NotificationCenter.default.post(name: .EKEventStoreChanged, object: nil)
    await pause()
    check(events("fourth") == 10 && events("third") == 0, "\(place): a change during a read is read again", "\(events("fourth")) new, \(events("third")) old")

    // Through five months and back, faster than they can be read.
    for month in [5, 6, 7, 8, 9, 4] { page.selectedDate = Calendar.current.date(from: DateComponents(year: 2026, month: month, day: 10, hour: 12))! }
    await pause(450)
    check(marked == 30 && events("fourth") == 10, "\(place): after quick steps the month shown has its own events", "\(marked) of 30 days")

    page.isHidden = true
    check(page.subviews.isEmpty, "\(place): nothing stays when the page leaves")
    await step("open again", reads: 1) { page.isHidden = false }
    page.isHidden = true
    page.isHidden = false
    page.isHidden = true
    await pause()
    check(page.subviews.isEmpty, "\(place): an answer that comes after the page left isn't shown")

    // Access is taken away in System Settings while the page is open.
    page.isHidden = false
    await pause()
    check(events("fourth") == 10, "\(place): control: the events are back")
    page.offscreenRead = nil
    page.offscreenAccess = .denied
    NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
    check(events("fourth") == 0 && words.contains("Calendar access is off"), "\(place): without access the events go as soon as Soltro is active", "\(events("fourth")) events left")
    page.removeFromSuperview()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do { try requireOrbitGuard(); for inNotch in [false, true] { await run(inNotch: inNotch) } } catch { check(false, "stopped", "\(error)") }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
