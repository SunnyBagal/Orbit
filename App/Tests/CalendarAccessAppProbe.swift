import AppKit
import EventKit

/// What Calendar says when macOS won't let Orbit read events: why, and how to change it.
/// Pretend permissions and off-screen windows only. No calendar is read and nothing is asked for.
@main
@MainActor
enum CalendarAccessAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static func require(_ ok: Bool, _ what: String) throws { if !ok { throw Failure(description: what) } }

  static func main() {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      for inNotch in [false, true] { try run(inNotch: inNotch) }
      print("Calendar access: not asked, refused, add-only, managed and granted passed in the Library and the notch.")
    } catch {
      print("Calendar access probe failed: \(error)")
      exit(1)
    }
  }

  static func run(inNotch: Bool) throws {
    let place = inNotch ? "Notch" : "Library"
    let width: CGFloat = inNotch ? 618 : 560
    let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: width, height: 640), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let page = CalendarPage(inNotch: inNotch)
    page.frame = NSRect(x: 0, y: 0, width: width, height: inNotch ? page.naturalHeight : 640)
    window.contentView?.addSubview(page)

    /// Changes the pretend permission the way System Settings does: behind Orbit's back.
    func show(_ access: EKAuthorizationStatus) -> (words: String, buttons: [String]) {
      page.offscreenAccess = access
      NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
      let words = page.subviews.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
      return (words, page.subviews.compactMap { ($0 as? StudyButton)?.title }.filter { !$0.isEmpty && $0 != "Today" })
    }

    let fresh = show(.notDetermined)
    try require(fresh.words.contains("Calendar isn’t connected"), "\(place): the first visit doesn't say Calendar isn't connected")
    try require(fresh.buttons == [inNotch ? "Connect in Library" : "Connect Calendar…"], "\(place): the first visit offers \(fresh.buttons)")

    for (name, access) in [("refused", EKAuthorizationStatus.denied), ("add-only", .writeOnly)] {
      let page = show(access)
      try require(!page.words.contains("isn’t connected"), "\(place), \(name): reads as if Orbit had never asked")
      for part in ["System Settings", "Privacy & Security", "Calendars", "Full Access"] {
        try require(page.words.contains(part), "\(place), \(name): doesn't mention \(part)")
      }
      try require(page.buttons == [inNotch ? "Open in Library" : "Open Privacy Settings…"], "\(place), \(name): offers \(page.buttons)")
      try fits(name)
    }

    let managed = show(.restricted)
    try require(managed.words.contains("manages this Mac"), "\(place), managed: doesn't say who can change it")
    try require(managed.buttons.isEmpty, "\(place), managed: offers \(managed.buttons), which can't help")
    try fits("managed")

    page.offscreenAgenda = []
    try require(show(.denied).words.contains("Nothing planned"), "\(place): a connected calendar still shows the refusal")
    window.contentView = nil

    /// Every word is drawn whole, and nothing covers anything else.
    func fits(_ name: String) throws {
      let shown = page.subviews.filter { !($0 is DayButton) }
      for case let label as NSTextField in shown where label.stringValue.count > 2 {
        let need = label.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: label.frame.width, height: 10_000))
        try require(need.height <= label.frame.height + 1 && (label.maximumNumberOfLines != 1 || need.width <= label.frame.width + 1),
                    "\(place), \(name): text is cut off (\(label.stringValue.count) characters)")
      }
      for (i, a) in shown.enumerated() {
        // Labels start 2 pt early so that their text lines up with the buttons.
        try require(page.bounds.insetBy(dx: -2, dy: 0).contains(a.frame), "\(place), \(name): something hangs off the page")
        for b in shown[(i + 1)...] { try require(!a.frame.insetBy(dx: 1, dy: 1).intersects(b.frame), "\(place), \(name): two things overlap") }
      }
    }
  }
}
