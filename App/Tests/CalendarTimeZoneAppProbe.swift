import AppKit

/// A picked date is a day, not a moment: it stays the same day in another time zone.
/// The zone changes for this process only. No calendar access.
@main @MainActor
enum CalendarTimeZoneAppProbe {
  static var failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if !ok { failures += 1 }
    print((ok ? "ok " : "FAIL ") + what)
  }

  static func main() async {
    do {
      try requireOrbitGuard()
      _ = NSApplication.shared
      NSApp.setActivationPolicy(.prohibited)
      LibraryWindow.benchOffscreen = true
      try await verify()
    } catch {
      print("FAIL setup: \(error)")
      exit(1)
    }
    if failures > 0 { exit(1) }
    print("A picked calendar date keeps its day across time zones")
  }

  /// Waits up to five seconds. Only a failure uses all of it.
  static func wait(_ done: () -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while !done() {
      guard ContinuousClock.now < deadline else { return false }
      try await Task.sleep(for: .milliseconds(10))
    }
    return true
  }

  static func verify() async throws {
    let home = NSTimeZone.default
    defer { NSTimeZone.default = home }
    func move(_ zone: String) {
      NSTimeZone.default = TimeZone(identifier: zone)!
      NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
    }
    func parts(_ date: Date) -> [Int] {
      var calendar = Calendar(identifier: .gregorian)
      calendar.timeZone = Calendar.autoupdatingCurrent.timeZone
      let c = calendar.dateComponents([.year, .month, .day], from: date)
      return [c.year!, c.month!, c.day!]
    }
    NSTimeZone.default = TimeZone(identifier: "Asia/Tokyo")!
    let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 700, height: 500),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let page = CalendarPage(inNotch: false)
    page.frame = NSRect(x: 0, y: 0, width: 700, height: 500)  // It draws only once it has a size.
    window.contentView = page
    defer { window.close() }
    page.layoutSubtreeIfNeeded()
    func days() -> [DayButton] { page.subviews.compactMap { $0 as? DayButton } }
    func click(_ label: String) throws {
      guard let button = page.subviews.compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityLabel() == label || $0.title == label }) else {
        print("FAIL no button to click: \(label)")
        throw CocoaError(.fileNoSuchFile)
      }
      button.performClick(nil)
    }
    let notch = WorkspaceNotch()

    try click("Next month")
    try click("15")
    let picked = parts(page.selectedDate)
    var next = Calendar(identifier: .gregorian)
    next.timeZone = Calendar.autoupdatingCurrent.timeZone
    let month = next.dateComponents([.year, .month], from: next.date(byAdding: .month, value: 1, to: Date())!)
    notch.selectedDate = page.selectedDate
    check(picked == [month.year!, month.month!, 15] && days().first(where: \.isChosen)?.title == "15", "the 15th is picked in Tokyo")

    // West, where Tokyo's midnight is the day before, then far east.
    for zone in ["America/Los_Angeles", "Pacific/Kiritimati", "Asia/Tokyo"] {
      move(zone)
      check(parts(page.selectedDate) == picked, "\(zone): the page keeps the day")
      check(parts(notch.selectedDate) == picked, "\(zone): so does the notch")
      check(try await wait { days().first.map { parts($0.day) == [picked[0], picked[1], 1] } == true },
            "\(zone): the month is drawn again for the zone")
      check(days().first(where: \.isChosen)?.title == "15", "\(zone): the same day is marked")
    }
    move("America/Los_Angeles")
    _ = try await wait { days().first.map { parts($0.day)[2] == 1 } == true }
    try click("20")
    check(parts(page.selectedDate) == [picked[0], picked[1], 20], "a click picks the day it shows")

    try click("Go to today")
    for zone in ["Asia/Tokyo", "America/Los_Angeles"] {
      move(zone)
      check(parts(page.selectedDate) == parts(Date()), "\(zone): today is still today")
    }
  }
}
