import AppKit
import ClipCore
import ClipCoreTestSupport

/// Calendar follows today until the person picks a date, and that date carries over to the Library.
/// A date that follows today moves with the clock, so a short wait stands in for midnight.
/// No calendar access: benchOffscreen never reads or asks.
@main @MainActor
enum CalendarDayAppProbe {
  static var failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if !ok { failures += 1 }
    print((ok ? "ok " : "FAIL ") + what)
  }

  static func main() {
    var finished = false
    Task { @MainActor in
      do {
        try await verify()
      } catch {
        print("FAIL setup")
        exit(1)
      }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
    if failures > 0 { exit(1) }
    print("Calendar follows today, keeps a picked date and carries it to the Library")
  }

  static func descendants(_ view: NSView) -> [NSView] {
    guard !view.isHidden else { return [] }
    return [view] + view.subviews.flatMap { descendants($0) }
  }

  static func verify() async throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("calendar-day"))
    let suite = "orbit-calendar-day-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    var environment = LaunchEnvironment()
    environment.makeSettings = { settings }
    environment.dismissAccessibilityWelcome = {}
    let app = OrbitApp(environment: environment) { _, _, _, _ in preconditionFailure("Unexpected paste") }
    let geometry = NotchGeometry(screenFrame: NSRect(x: -5000, y: 0, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200)
    app.pointerLocation = { NSPoint(x: geometry.notchRect.midX, y: 884) }
    app.configureHistoryPanels(store: store, geometry: geometry)
    let notch = app.workspaceNotch

    func openNotch() async throws -> CalendarPage {
      notch.navigate?(.tool(.calendar), geometry)
      try await Task.sleep(for: .milliseconds(100))
      guard let page = notch.page as? NotchCalendarPage else { throw CocoaError(.fileNoSuchFile) }
      return page.calendar
    }
    func library() async throws -> CalendarPage {
      try await Task.sleep(for: .milliseconds(200))
      let pages = NSApp.windows.compactMap(\.contentView).flatMap { descendants($0) }.compactMap { $0 as? CalendarPage }
      guard let page = pages.first(where: { !$0.inNotch }) else { throw CocoaError(.fileNoSuchFile) }
      return page
    }
    func click(_ label: String, in view: NSView?) throws {
      guard let view, let button = descendants(view).compactMap({ $0 as? NSButton }).first(where: {
        $0.accessibilityLabel() == label || $0.title == label
      }) else { throw CocoaError(.fileNoSuchFile) }
      button.performClick(nil)
    }
    func follows(_ date: () -> Date) async throws -> Bool {
      let before = date()
      try await Task.sleep(for: .milliseconds(30))
      return date() > before && Calendar.current.isDateInToday(date())
    }

    var page = try await openNotch()
    check(try await follows { notch.selectedDate }, "C1 the notch follows today")
    check(try await follows { page.selectedDate }, "C1 the notch page follows today")
    try click("Connect in Library", in: page)
    var shown = try await library()
    check(notch.surface == nil, "C1 the notch gave way to the Library")
    check(try await follows { shown.selectedDate }, "C1 the Library follows today")
    let old = shown.subviews.first
    NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
    try await Task.sleep(for: .milliseconds(100))
    check(old != nil && shown.subviews.first !== old, "C1 an open Calendar is drawn again at midnight")

    page = try await openNotch()
    let before = notch.selectedDate
    try click("Next month", in: page)
    let picked = notch.selectedDate
    check(Calendar.current.isDate(picked, inSameDayAs: Calendar.current.date(byAdding: .month, value: 1, to: before)!), "C1 the notch took the picked date")
    try await Task.sleep(for: .milliseconds(30))
    check(notch.selectedDate == picked, "C1 a picked date stays")
    try click("Connect in Library", in: page)
    shown = try await library()
    check(shown.selectedDate == picked, "C1 the picked date carries over to the Library")
    let title = picked.formatted(.dateTime.month(.wide).year())
    check(shown.subviews.contains { ($0 as? NSTextField)?.stringValue == title }, "C1 the Library shows the picked month")
    page = try await openNotch()
    check(page.selectedDate == picked, "C1 the notch opens on the picked date again")

    try click("Previous month", in: shown)
    guard let menu = descendants(notch.rail!.contentView!).first(where: { $0.identifier?.rawValue == "Calendar" })?.menu,
          let item = menu.items.first, let action = item.action else { throw CocoaError(.fileNoSuchFile) }
    NSApp.sendAction(action, to: item.target, from: item)
    shown = try await library()
    check(shown.selectedDate == picked, "C1 Open in Library carries the picked date too")

    page = try await openNotch()
    try click("Go to today", in: page)
    check(try await follows { notch.selectedDate }, "C1 Today follows today again")
    try click("Connect in Library", in: page)
    shown = try await library()
    check(try await follows { shown.selectedDate }, "C1 and so does the Library")
    withExtendedLifetime(app) {}
  }
}
