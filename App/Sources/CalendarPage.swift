import AppKit
import EventKit

struct Appointment: Sendable {
  let title: String
  let startDate: Date
  let endDate: Date
  let isAllDay: Bool
  let color: NSColor
}

/// Reads events. The search is synchronous and can take long, so EventKit's header says to run it off the main
/// thread. The event store is made and used only in here, by one read at a time.
private actor EventReader {
  private var made: EKEventStore?
  private var store: EKEventStore {
    let store = made ?? EKEventStore()
    made = store
    return store
  }

  func events(_ span: DateInterval) -> [Appointment] {
    guard !Task.isCancelled else { return [] } // another month was picked while this one waited
    let store = store
    return store.events(matching: store.predicateForEvents(withStart: span.start, end: span.end, calendars: nil)).compactMap { event -> Appointment? in
      guard let start = event.startDate, let end = event.endDate else { return nil }
      return Appointment(title: event.title ?? "Event", startDate: start, endDate: end, isAllDay: event.isAllDay, color: event.calendar?.color ?? .systemBlue)
    }.sorted { $0.startDate < $1.startDate }
  }
  /// The same for checks, with made-up events.
  func events(_ span: DateInterval, from read: @Sendable (DateInterval) -> [Appointment]) -> [Appointment] {
    Task.isCancelled ? [] : read(span)
  }

  func askForAccess(_ done: @escaping @Sendable () -> Void) {
    store.requestFullAccessToEvents { _, _ in done() }
  }
}

/// The day a calendar shows: today, moving on at midnight, until the person picks another.
struct CalendarDay {
  /// Year, month and day. A moment would fall on another day after a time zone change.
  private var picked: DateComponents?
  /// In the zone the page draws in: `TimeZone.current` can lag behind it.
  private var calendar: Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = Calendar.autoupdatingCurrent.timeZone
    return c
  }
  var date: Date {
    get { picked.flatMap { calendar.date(from: $0) } ?? Date() }
    set { picked = calendar.isDateInToday(newValue) ? nil : calendar.dateComponents([.era, .year, .month, .day], from: newValue) }
  }
}

/// A Monday-first month beside the chosen day's agenda. The Library and the notch show the same
/// view; the notch's is on black. Calendar access is asked for only from its own button.
@MainActor
final class CalendarPage: NSView {
  let inNotch: Bool
  var palette = StudyPalette.night { didSet { rebuild() } }
  private var day = CalendarDay() { didSet { rebuild() } }
  var selectedDate: Date {
    get { day.date }
    set { day.date = newValue }
  }
  var onSelect: ((Date) -> Void)?
  var onConnectInLibrary: (() -> Void)?
  /// Synthetic events for checks. Never set in the app.
  var offscreenAgenda: [Appointment]? { didSet { rebuild() } }
  /// Stands in for EventKit in checks of when events are read. Never set in the app.
  var offscreenRead: (@Sendable (DateInterval) -> [Appointment])?
  /// The permission checks pretend to have. Read only offscreen.
  var offscreenAccess = EKAuthorizationStatus.notDetermined
  private let reader = EventReader()
  /// The month's events, kept until the day, the month or a calendar changes, or the page leaves the screen.
  private var answer: (month: DateInterval, found: [Appointment], isCurrent: Bool)?
  private var asking: (month: DateInterval, task: Task<Void, Never>)?
  private var connected = false
  private var agenda = NSScrollView.study(nil)
  private var lastSize = NSSize.zero
  /// Made on each use: a changed copy keeps the time zone it was made in.
  private var calendar: Calendar {
    var c = Calendar.autoupdatingCurrent
    c.firstWeekday = 2
    return c
  }

  init(inNotch: Bool) {
    self.inNotch = inNotch
    super.init(frame: .zero)
    wantsLayer = true
    NotificationCenter.default.addObserver(self, selector: #selector(changed), name: .EKEventStoreChanged, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(cameBack), name: NSApplication.didBecomeActiveNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(dayChanged), name: .NSCalendarDayChanged, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(dayChanged), name: .NSSystemTimeZoneDidChange, object: nil)
  }
  required init?(coder: NSCoder) { nil }
  override var isFlipped: Bool { true }
  /// EventKit doesn't say which thread this arrives on.
  @objc nonisolated private func changed() { Task { @MainActor [weak self] in self?.readAgain() } }
  /// Access may have just been turned on or off in System Settings.
  @objc private func cameBack() { if !connected || access != .fullAccess { rebuild() } }
  /// Foundation doesn't say which thread this arrives on.
  @objc nonisolated private func dayChanged() { Task { @MainActor [weak self] in self?.readAgain() } }

  /// Events are read only while the page is on screen, and none stay behind when it leaves.
  private var isShown: Bool { window != nil && !isHiddenOrHasHiddenAncestor }
  override func viewDidHide() { super.viewDidHide(); clear() }
  override func viewDidUnhide() { super.viewDidUnhide(); rebuild() }
  override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { clear() } else { rebuild() } }
  private func clear() {
    forget()
    subviews.forEach { $0.removeFromSuperview() }
    agenda = .study(nil)
    lastSize = .zero
  }

  private var ink: NSColor { inNotch ? .white : palette.ink }
  private var quiet: NSColor { inNotch ? .study(0xA5A5AC) : palette.dim }
  private var red: NSColor { inNotch ? .study(0xFF857B) : palette.dateRed }

  override func layout() {
    super.layout()
    if bounds.size != lastSize { rebuild() }
  }

  private var rows: Int {
    guard let month = calendar.dateInterval(of: .month, for: selectedDate), let days = calendar.range(of: .day, in: .month, for: selectedDate) else { return 5 }
    return (offset(month.start) + days.count + 6) / 7
  }
  private func offset(_ start: Date) -> Int { (calendar.component(.weekday, from: start) + 5) % 7 }
  /// The month grid decides the height, so the notch grows by exactly one row when a month needs it.
  var naturalHeight: CGFloat { max(inNotch ? 255 : 0, (inNotch ? 0 : 78) + 47 + 25 + CGFloat(rows) * 35 - 4) }

  private func selectDay(_ day: Date) {
    selectedDate = day
    onSelect?(day)
  }

  private var access: EKAuthorizationStatus {
    guard LibraryWindow.benchOffscreen else { return EKEventStore.authorizationStatus(for: .event) }
    return offscreenAgenda == nil && offscreenRead == nil ? offscreenAccess : .fullAccess
  }

  /// What is known of the month now. `found` is nil until its events were read once; the page is built again then.
  private func appointments(_ month: DateInterval) -> (access: EKAuthorizationStatus, found: [Appointment]?) {
    let access = access
    if LibraryWindow.benchOffscreen, offscreenRead == nil { return (access, offscreenAgenda ?? []) }
    guard access == .fullAccess else {
      forget()
      return (access, [])
    }
    let known = answer?.month == month ? answer : nil
    if asking?.month != month {
      asking?.task.cancel()
      asking = nil
      if known?.isCurrent != true { ask(month) }
    }
    return (access, known?.found)
  }

  private func ask(_ month: DateInterval) {
    let reader = reader, standIn = offscreenRead
    asking = (month, Task { [weak self] in
      let found = if let standIn { await reader.events(month, from: standIn) } else { await reader.events(month) }
      guard !Task.isCancelled, let self else { return }
      asking = nil
      answer = (month, found, true)
      rebuild()
    })
  }
  /// What is shown stays until the new answer is there. A read under way may have missed the change.
  private func readAgain() {
    answer?.isCurrent = false
    asking?.task.cancel()
    asking = nil
    rebuild()
  }
  private func forget() {
    asking?.task.cancel()
    asking = nil
    answer = nil
  }

  private func rebuild() {
    guard isShown else { return }
    lastSize = bounds.size
    let focused = (window?.firstResponder as? DayButton)?.day
    // The arrows, Today and Connect are made again too, and keep the keyboard.
    let held = (subviews.first { $0 is StudyButton && $0 === window?.firstResponder } as? StudyButton)?.accessibilityLabel()
    defer {
      if let held, let button = subviews.first(where: { ($0 as? StudyButton)?.accessibilityLabel() == held }) { window?.makeFirstResponder(button) }
    }
    subviews.forEach { $0.removeFromSuperview() }
    guard bounds.width > 0, let month = calendar.dateInterval(of: .month, for: selectedDate), let day = calendar.dateInterval(of: .day, for: selectedDate),
          let days = calendar.range(of: .day, in: .month, for: selectedDate) else { return }
    let w = bounds.width, narrow = w < 560
    var top: CGFloat = 0
    func add(_ text: String, _ size: CGFloat, _ weight: CGFloat, _ color: NSColor, x: CGFloat, mid: CGFloat, width: CGFloat, centred: Bool = false, kern: CGFloat = -0.16) {
      let label = NSTextField(labelWithString: "")
      label.usesSingleLineMode = true
      label.lineBreakMode = .byTruncatingTail
      label.alignment = centred ? .center : .natural
      Study.set(label, text, size, weight, color, kern: kern)
      addSubview(label)
      Study.place(label, x: centred ? x : x - 2, midY: mid, width: width)
    }
    func button(_ title: String, glyph: StudyIcon? = nil, _ run: @escaping () -> Void) -> StudyButton {
      let b = StudyButton(title, glyph: glyph, look: inNotch && glyph == nil ? .notch : glyph == nil ? .pill : .plain, palette: inNotch ? .night : palette, run: run)
      b.glyphSide = 15
      if glyph != nil { b.glyphColor = ink; b.textColor = ink }
      addSubview(b)
      return b
    }
    if !inNotch {
      add("Calendar", LibraryFrame.headingSize, 660, palette.ink, x: 0, mid: LibraryFrame.headingY, width: w, kern: -0.75)
      top = 78
    }
    let gap: CGFloat = narrow ? 18 : 32, left = ((w - gap) * 0.92 / 1.92).rounded(), gridX = left + gap, gridW = w - gridX
    add(selectedDate.formatted(.dateTime.weekday(.wide)) + ", " + selectedDate.formatted(.dateTime.month(.abbreviated).day()), 17, 600, red, x: 0, mid: top + 15.5, width: left, kern: -0.45)
    add(selectedDate.formatted(.dateTime.month(.wide).year()), 17, 600, ink, x: gridX, mid: top + 15.5, width: gridW - 76, kern: -0.45)
    for (i, glyph) in [StudyIcon.left, .right].enumerated() {
      let arrow = button("", glyph: glyph) { [weak self] in
        guard let self, let date = calendar.date(byAdding: .month, value: i == 0 ? -1 : 1, to: selectedDate) else { return }
        selectDay(date)
      }
      arrow.look = inNotch ? .notchCircle : .plain
      arrow.setAccessibilityLabel(i == 0 ? "Previous month" : "Next month")
      arrow.toolTip = i == 0 ? "Previous month" : "Next month"
      arrow.frame = NSRect(x: w - (i == 0 ? 66 : 28), y: top + 1.5, width: 28, height: 28)
    }
    let gridTop = top + 47, cell = (gridW - 24) / 7
    let names = calendar.veryShortStandaloneWeekdaySymbols
    for i in 0..<7 { add(names[(i + 1) % 7], 12, 400, inNotch ? .study(0x9999A0) : .study(palette.isLight ? 0x70707A : 0x9999A0), x: gridX + CGFloat(i) * (cell + 4), mid: gridTop + 10, width: cell, centred: true) }
    let (access, found) = appointments(month), first = offset(month.start)
    connected = access == .fullAccess
    func touches(_ e: Appointment, _ range: DateInterval) -> Bool { e.startDate < range.end && (e.endDate > range.start || e.startDate >= range.start) }
    for number in days {
      guard let value = calendar.date(byAdding: .day, value: number - 1, to: month.start), let range = calendar.dateInterval(of: .day, for: value) else { continue }
      let at = first + number - 1, today = calendar.isDateInToday(value), marked = found?.contains { touches($0, range) } == true
      let b = DayButton(value, number: number, chosen: calendar.isDate(value, inSameDayAs: selectedDate), today: today, marked: marked, ink: ink, red: red,
                        hover: inNotch ? .white.withAlphaComponent(0.09) : palette.hover)
      b.run = { [weak self] in self?.selectDay(value) }
      b.onStep = { [weak self] step in
        guard let self, let next = calendar.date(byAdding: step.0, value: step.1, to: selectedDate) else { return }
        selectDay(next)
      }
      b.frame = NSRect(x: (gridX + CGFloat(at % 7) * (cell + 4) + (cell - 31) / 2).rounded(), y: gridTop + 25 + CGFloat(at / 7) * 35, width: 31, height: 31)
      addSubview(b)
      if focused != nil, b.isChosen { window?.makeFirstResponder(b) }
    }
    let bottom = max(gridTop + 25 + CGFloat(rows) * 35 - 4, inNotch ? 255 : top + 47 + 25 + 5 * 35 - 4)
    let todayButton = button("Today") { [weak self] in self?.selectDay(Date()) }
    todayButton.setAccessibilityLabel("Go to today")
    if inNotch { todayButton.padding = 14; todayButton.fontSize = 13 }
    let todayH: CGFloat = inNotch ? 32 : 28, agendaTop = top + 47

    guard connected else {
      todayButton.frame = NSRect(x: 0, y: bottom - todayH, width: todayButton.naturalWidth, height: todayH)
      let fresh = access == .notDetermined
      let (title, why) = switch access {
      case .notDetermined: ("Calendar isn’t connected", "Connect it to see each day’s events.")
      case .restricted: ("Calendar is blocked", "Whoever manages this Mac has turned off calendar access for apps like Soltro.")
      case .writeOnly: ("Soltro can’t see your events", "It may only add them. In System Settings, open Privacy & Security, then Calendars, and give Soltro Full Access.")
      default: ("Calendar access is off", "In System Settings, open Privacy & Security, then Calendars, and give Soltro Full Access.")
      }
      add(title, 14, 600, ink, x: 0, mid: agendaTop + 10, width: left)
      let reason = NSTextField(wrappingLabelWithString: "")
      reason.isSelectable = false
      Study.set(reason, why, 12, 400, quiet)
      addSubview(reason)
      reason.frame = NSRect(x: -2, y: agendaTop + 23, width: left + 2, height: ceil(reason.sizeThatFits(NSSize(width: left + 2, height: 1_000)).height))
      if access == .restricted { return }
      let connect = button(inNotch ? (fresh ? "Connect in Library" : "Open in Library") : fresh ? "Connect Calendar…" : "Open Privacy Settings…") { [weak self] in self?.connect() }
      if inNotch { connect.padding = 14; connect.fontSize = 13 }
      connect.frame = NSRect(x: 0, y: reason.frame.maxY + 9, width: min(left, connect.naturalWidth), height: todayH)
      return
    }
    let mine = (found ?? []).filter { touches($0, day) }
    let natural = mine.isEmpty ? 24 : CGFloat(mine.count) * 66 - 8
    // The notch keeps the month's height; the Library gives the agenda the rest of the page.
    let limit = inNotch ? bottom - todayH - 12 - agendaTop : max(120, bounds.height - agendaTop - todayH - 44)
    let shown = min(natural, limit)
    if mine.isEmpty {
      if found != nil { add("Nothing planned", 14, 400, quiet, x: 0, mid: agendaTop + 12, width: left) }
    } else {
      let doc = StudyBox()
      doc.frame = NSRect(x: 0, y: 0, width: left, height: natural)
      for (i, event) in mine.enumerated() {
        let row = EventBlock(event, dark: inNotch || !palette.isLight)
        row.frame = NSRect(x: 0, y: CGFloat(i) * 66, width: left, height: 58)
        doc.addSubview(row)
      }
      agenda = .study(doc)
      agenda.frame = NSRect(x: 0, y: agendaTop, width: left, height: shown)
      addSubview(agenda)
      // Today opens on what is next, not on the morning that has passed.
      if calendar.isDateInToday(selectedDate), natural > limit, let next = mine.firstIndex(where: { $0.endDate > Date() && !$0.isAllDay }) {
        agenda.contentView.scroll(to: NSPoint(x: 0, y: min(CGFloat(next) * 66, natural - shown)))
      }
    }
    todayButton.frame = NSRect(x: 0, y: max(bottom - todayH, agendaTop + shown + 16), width: todayButton.naturalWidth, height: todayH)
    if inNotch { todayButton.frame.origin.y = bottom - todayH }
  }

  private func connect() {
    if inNotch { onConnectInLibrary?(); return }
    guard !LibraryWindow.benchOffscreen else { return }
    if EKEventStore.authorizationStatus(for: .event) == .notDetermined {
      let reader = reader
      Task { [weak self] in await reader.askForAccess { Task { @MainActor in self?.rebuild() } } }
    } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
      NSWorkspace.shared.open(url)
    }
  }
}

final class DayButton: NSButton {
  let day: Date
  let isChosen: Bool
  var run: (() -> Void)?
  var onStep: (((Calendar.Component, Int)) -> Void)?
  private let number: Int, today: Bool, marked: Bool, ink: NSColor, red: NSColor, hover: NSColor
  private var hovering = false

  init(_ day: Date, number: Int, chosen: Bool, today: Bool, marked: Bool, ink: NSColor, red: NSColor, hover: NSColor) {
    (self.day, self.number, isChosen, self.today, self.marked, self.ink, self.red, self.hover) = (day, number, chosen, today, marked, ink, red, hover)
    super.init(frame: .zero)
    title = String(number)
    isBordered = false
    setButtonType(.momentaryChange)
    target = self
    action = #selector(press)
    wantsLayer = true
    setAccessibilityLabel(day.formatted(date: .complete, time: .omitted) + (today ? ", Today" : "") + (marked ? ", events" : ""))
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self, userInfo: nil))
  }
  required init?(coder: NSCoder) { nil }
  @objc private func press() { run?() }
  override var isFlipped: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
  override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
  override func isAccessibilitySelected() -> Bool { isChosen }
  override func drawFocusRingMask() { NSBezierPath(ovalIn: bounds).fill() }
  override var focusRingMaskBounds: NSRect { bounds }
  override func keyDown(with event: NSEvent) {
    switch event.keyCode {
    case 123: onStep?((.day, -1))
    case 124: onStep?((.day, 1))
    case 125: onStep?((.day, 7))
    case 126: onStep?((.day, -7))
    case 116: onStep?((.month, -1))
    case 121: onStep?((.month, 1))
    default: super.keyDown(with: event)
    }
  }
  override func draw(_ dirtyRect: NSRect) {
    let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
    if isChosen { red.setFill(); circle.fill() }
    else {
      if hovering { hover.setFill(); circle.fill() }
      if today { red.setStroke(); circle.stroke() }
    }
    let color = isChosen ? NSColor.black : ink
    let text = NSAttributedString(string: String(number), attributes: [.font: NSFont.study(14, isChosen ? 600 : 400, tabular: true), .foregroundColor: color])
    let s = text.size()
    text.draw(at: NSPoint(x: (bounds.width - s.width) / 2, y: ((bounds.height - s.height) / 2).rounded()))
    if marked {
      (isChosen ? NSColor.black.withAlphaComponent(0.7) : red).setFill()
      NSBezierPath(ovalIn: NSRect(x: bounds.midX - 1.5, y: 25, width: 3, height: 3)).fill()
    }
  }
}

/// A slim bar and a wash, both in the calendar's own colour.
private final class EventBlock: NSView {
  private let event: Appointment, dark: Bool
  init(_ event: Appointment, dark: Bool) {
    self.event = event
    self.dark = dark
    super.init(frame: .zero)
    wantsLayer = true
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
    setAccessibilityLabel(event.title + ", " + time)
  }
  required init?(coder: NSCoder) { nil }
  override var isFlipped: Bool { true }
  private var time: String {
    event.isAllDay ? "All day" : (event.startDate..<max(event.startDate, event.endDate)).formatted(.interval.hour().minute())
  }
  override func draw(_ dirtyRect: NSRect) {
    let ink = event.color.mixed(dark ? 0.3 : 0.42, with: dark ? .white : .study(0x101C3C))
    ink.withAlphaComponent(0.15).setFill()
    NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
    ink.setFill()
    NSBezierPath(roundedRect: NSRect(x: 4, y: 7, width: 3, height: bounds.height - 14), xRadius: 1.5, yRadius: 1.5).fill()
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byTruncatingTail
    for (text, size, weight, y) in [(event.title, 14.0, 600.0, 10.0), (time, 12.0, 400.0, 32.0)] as [(String, CGFloat, CGFloat, CGFloat)] {
      (text as NSString).draw(in: NSRect(x: 13, y: y, width: bounds.width - 26, height: 18), withAttributes: [
        .font: NSFont.study(size, weight), .foregroundColor: ink, .kern: -0.16, .paragraphStyle: style])
    }
  }
}
