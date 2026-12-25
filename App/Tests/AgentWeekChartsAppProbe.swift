import AppKit
import ClipCore

/// The charts of the usual week on Overview, Usage and Limits: what they count, what they say, where the pointer is, that nothing
/// moves unseen or with Reduce Motion, and pictures of the moments of the dust. Every number is made up.
@main
@MainActor
enum AgentWeekChartsAppProbe {
  static var passed = 0, missed = 0
  static func check(_ ok: Bool, _ what: String, _ seen: @autoclosure () -> Any = "") {
    if ok { passed += 1 } else { missed += 1; print("MISS \(what) \(seen())") }
  }

  private final class Live: AgentLiveSource {
    var requests: [AgentRequest] = [], usage: [AgentUsageDay] = [], hours: [AgentUsageHour] = [], limits: [AgentLimit] = []
    var updated: Date? = Date()
    func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool { false }
  }

  /// Four weeks of someone who works most on Thursday evenings.
  static func sample(_ now: Date) -> [AgentUsageHour] {
    let calendar = Calendar.current, this = calendar.dateInterval(of: .hour, for: now)!.start
    return (0..<(29 * 24)).compactMap { back in
      let hour = this.addingTimeInterval(Double(-back) * 3600), part = calendar.dateComponents([.weekday, .hour], from: hour)
      let h = Double(part.hour!), d = part.weekday!
      func hill(_ at: Double, _ wide: Double, _ high: Double) -> Double { high * exp(-pow((h - at) / wide, 2)) }
      let evening = hill(19, 1.9, d == 5 ? 1 : d == 4 ? 0.8 : d == 1 || d == 7 ? 0.5 : 0.55)
      let value = evening + hill(12, 1.6, d == 1 || d == 7 ? 0.42 : 0.2) + hill(8, 1.5, d == 1 ? 0.05 : 0.17) + 0.012
      let tokens = Int(value * 1_900_000 * Double(0.88 + 0.24 * AgentNoise.hash(Int32(h), Int32(d))))
      return AgentUsageHour(hour: hour, tokens: tokens)
    }
  }

  static func world() -> (hub: OrbitWorkspace, live: AnyObject) {
    let live = Live(), now = Date()
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [] }, usage: nil)
    hub.connect(defaults: UserDefaults(suiteName: "orbit-agent-week-" + UUID().uuidString)!)
    live.hours = sample(now)
    let today = Calendar.current.startOfDay(for: now)
    live.usage = (0..<29).flatMap { back -> [AgentUsageDay] in
      let day = Calendar.current.date(byAdding: .day, value: -back, to: today)!, n = 3_000_000 + Int(AgentNoise.hash(Int32(back), 3) * 9_000_000)
      return [AgentUsageDay(day: day, provider: "Claude", tokens: n), AgentUsageDay(day: day, provider: "Codex", tokens: n / 3)]
    }
    live.limits = [AgentLimit(provider: "Claude", window: "5 hours", used: 64, resets: now.addingTimeInterval(7_500), at: now),
                   AgentLimit(provider: "Claude", window: "7 days", used: 93, resets: now.addingTimeInterval(200_000), at: now),
                   AgentLimit(provider: "Codex", window: "5 hours", used: 31, resets: now.addingTimeInterval(9_000), at: now)]
    hub.live = live
    OrbitWorkspace.shared = hub
    return (hub, live)
  }

  // MARK: Pictures

  static func layers(_ layer: CALayer) { layer.displayIfNeeded(); layer.sublayers?.forEach(layers) }
  static func redraw(_ view: NSView) { view.needsDisplay = true; view.subviews.forEach(redraw) }
  /// Through the layers, so that the silk and the dust are on it.
  static func save(_ view: NSView, _ name: String, scale: CGFloat = 2) throws {
    let folder = FileManager.default.currentDirectoryPath + "/pictures", w = Int(view.bounds.width * scale), h = Int(view.bounds.height * scale)
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    view.layoutSubtreeIfNeeded()
    redraw(view)
    view.window?.displayIfNeeded()
    guard let layer = view.layer, let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CocoaError(.fileWriteUnknown) }
    layers(layer)
    c.setFillColor(CGColor(gray: 0, alpha: 1))
    c.fill(CGRect(x: 0, y: 0, width: w, height: h))
    if view.isFlipped { c.translateBy(x: 0, y: CGFloat(h)); c.scaleBy(x: scale, y: -scale) } else { c.scaleBy(x: scale, y: scale) }
    layer.render(in: c)
    guard let image = c.makeImage(), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try png.write(to: URL(fileURLWithPath: folder + "/" + name + ".png"))
  }
  static func host(_ view: NSView) -> NSWindow {
    let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    return window
  }
  static func words(_ view: NSView) -> String {
    ([view] + view.subviews.flatMap { all($0) }).filter { !$0.isHiddenOrHasHiddenAncestor }.flatMap { [$0.accessibilityLabel(), $0.accessibilityValue() as? String].compactMap { $0 } }.joined(separator: " ")
  }
  static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }

  // MARK: Checks

  static func counts() {
    var india = Calendar(identifier: .gregorian)
    india.timeZone = TimeZone(identifier: "Asia/Kolkata")!
    india.firstWeekday = 2
    india.locale = Locale(identifier: "en_US")
    let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/usage-" + UUID().uuidString), days = folder.appendingPathComponent("usage.json")
    let file = folder.appendingPathComponent("usage-hours.json")
    func at(_ day: Int, _ hour: Int, _ minute: Int) -> Date { india.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))! }
    var log = AgentHourLog(beside: days, calendar: india)
    log.add(100, at: at(24, 19, 5)) // a Thursday; 13:35 in Greenwich
    log.add(20, at: at(24, 19, 55))
    log.add(7, at: at(24, 20, 0))
    log.save(at: at(24, 20, 1))
    check(log.usage(at: at(24, 20, 1)).map(\.tokens) == [120, 7], "an hour is the clock's hour, in a zone with a half too", log.usage(at: at(24, 20, 1)))
    let saved = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]]) ?? []
    check(saved.count == 2 && saved.allSatisfy { Set($0.keys) == ["hour", "tokens"] }, "an hour and a count, nothing else", saved)
    var info = stat()
    check(stat(file.path, &info) == 0 && info.st_mode & 0o777 == 0o600, "the file is this person's only")
    check(AgentHourLog(beside: days, calendar: india).usage(at: at(24, 20, 1)) == log.usage(at: at(24, 20, 1)), "the same after a restart")
    let later = at(24, 19, 0).addingTimeInterval(720 * 3600)
    check(log.usage(at: later).map(\.tokens) == [7], "gone after 30 days", log.usage(at: later))
    try? Data("[{\"hour\":-4,\"tokens\":1}]".utf8).write(to: file)
    check(AgentHourLog(beside: days, calendar: india).usage(at: later).isEmpty, "a broken file counts nothing")

    guard let week = AgentWeek(log.usage(at: at(24, 21, 10)), now: at(24, 21, 10), calendar: india) else { return check(false, "a week") }
    check(week.best == .init(day: 3, hour: 19) && week.peak == 120, "Thursday 19:00, Monday first", week.best)
    check(week.ranked.count == 3 && week.values[3][21] == 0 && week.values[3][18] == nil && week.values[4][19] == nil, "what hasn't come by is unknown, not zero")
    check(week.average == 127.0 / 3 && week.mean(day: 3)?.rank == 1 && week.mean(day: 3)?.of == 1, "the average is of the known hours")
    check(AgentWeek([], now: Date()) == nil, "nothing counted, no week")
    let twice = [AgentUsageHour(hour: at(17, 19, 0), tokens: 100), AgentUsageHour(hour: at(24, 19, 0), tokens: 50)]
    check(AgentWeek(twice, now: at(24, 19, 30), calendar: india)?.values[3][19] == 100, "an hour still running doesn't pull the average down")
    check(AgentWeek(twice, now: at(24, 20, 0), calendar: india)?.values[3][19] == 75, "two Thursdays are averaged")
    // The first count was made in Greenwich's hours, 15:30 here, before the Mac came to a zone with a half.
    let moved = [AgentUsageHour(hour: at(17, 15, 30), tokens: 40), AgentUsageHour(hour: at(17, 16, 0), tokens: 100), AgentUsageHour(hour: at(24, 16, 0), tokens: 900)]
    check(AgentWeek(moved, now: at(24, 16, 45), calendar: india)?.values[3][16] == 100, "after a journey, too, the hour still running isn't counted as a whole one", AgentWeek(moved, now: at(24, 16, 45), calendar: india)?.values[3][16] as Any)
    check(AgentWeek(Array(moved.prefix(2)), now: at(17, 16, 15), calendar: india)?.values[3][16] == 100, "and shows where no other is known", AgentWeek(Array(moved.prefix(2)), now: at(17, 16, 15), calendar: india)?.values[3][16] as Any)
    check(week.spoken.contains("Thursday most at 19:00, 120.") && week.spoken.contains("no count as 0"), "VoiceOver hears each day and what the average means", week.spoken)
    check(week.spoken(.init(day: 3, hour: 19)) == "Thursday 19:00, 120 tokens" && week.spoken(.init(day: 0, hour: 1)) == "Monday 01:00, not counted yet", "and a single hour")
  }

  /// Old counts leave the files without a new one: at a start, and when the page reads them.
  static func old() throws {
    let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/usage-" + UUID().uuidString), days = folder.appendingPathComponent("usage.json"), hours = folder.appendingPathComponent("usage-hours.json")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let now = Date(), past = now.addingTimeInterval(-40 * 86_400)
    func counts(_ file: URL) -> [Int] { ((try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? [[String: Any]] ?? []).compactMap { $0["tokens"] as? Int }.sorted() }
    // Written by hand, so that nothing but the reading can cut them.
    func write() throws {
      let name = DateFormatter()
      name.locale = Locale(identifier: "en_US_POSIX")
      name.dateFormat = "yyyy-MM-dd"
      func hour(_ date: Date) -> Int { Int(date.timeIntervalSince1970) / 3600 * 3600 }
      try JSONSerialization.data(withJSONObject: [["day": name.string(from: past), "provider": "Claude", "tokens": 11], ["day": name.string(from: now), "provider": "Claude", "tokens": 22]]).write(to: days)
      try JSONSerialization.data(withJSONObject: [["hour": hour(past), "tokens": 11], ["hour": hour(now), "tokens": 22]]).write(to: hours)
    }
    try write()
    check(counts(days) == [11, 22] && counts(hours) == [11, 22], "the files begin with an old count")
    let store = AgentLiveStore(days), end = Date(timeIntervalSinceNow: 5)
    while counts(days) != [22] || counts(hours) != [22], Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    check(counts(days) == [22] && counts(hours) == [22], "a start takes the old counts out of both files", (counts(days), counts(hours)))
    // Both were read at the start, and once is enough: nobody else writes them.
    try Data("[]".utf8).write(to: days)
    try Data("[]".utf8).write(to: hours)
    check(store.usage.map(\.tokens) == [22] && store.hours.map(\.tokens) == [22], "the files are read once", (store.usage.map(\.tokens), store.hours.map(\.tokens)))
    // At quit, everything counted is in the files before Orbit is gone.
    var news = AgentNews()
    news.spent = 5
    store.take(news, from: Teller())
    news.spent = 3 // within the same minute, so not written yet
    store.take(news, from: Teller())
    store.clear()
    check(counts(days) == [30] || counts(days) == [8, 22], "the days are saved whole when the sources close", counts(days))
    check(counts(hours) == [30] || counts(hours) == [8, 22], "and the hours", counts(hours))
    // A Mac that stays on for weeks: the page takes old ones out as well.
    try write()
    var log = AgentUsageLog(days), hourLog = AgentHourLog(beside: days)
    log.trim(at: now)
    hourLog.trim(at: now)
    check(counts(days) == [22] && counts(hours) == [22] && log.usage(at: now).map(\.tokens) == [22] && hourLog.usage(at: now).map(\.tokens) == [22], "a trim takes the old ones out too", (counts(days), counts(hours)))
  }
  private struct Teller: AgentNewsAdapter {
    let source = AgentSource.claude, provider = "Claude"
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] { [] }
    func close() async {}
    func news() async -> AgentNews? { nil }
    func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool { false }
  }

  /// Arrow keys, Increase Contrast, and hours nobody counted.
  /// The notch neither hides its page nor keeps it without a window: it drops the page, and the chart has to go with it.
  static func notch() throws {
    let notch = WorkspaceNotch(), place = NotchGeometry(screenFrame: NSRect(x: -5000, y: 0, width: 1440, height: 960), menuBarHeight: 32, notchWidth: 204)
    let clips = try ClipStore(directory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/clips-" + UUID().uuidString))
    weak var page: AgentDashboard?
    weak var chart: AgentWeekCard?
    AgentMotionView.reduceMotion = { true }
    defer { AgentMotionView.reduceMotion = { false } }
    autoreleasepool {
      _ = notch.showDestination(.tool(.agents), in: place, store: clips)
      page = notch.page as? AgentDashboard
      page?.tabs.picked?(0)
      page?.layer.map(layers)
      chart = page?.pages.week
      check(chart != nil, "notch: there is a chart")
      notch.hide()
    }
    let end = Date(timeIntervalSinceNow: 2)
    while page != nil || chart != nil, Date() < end { autoreleasepool { _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02)) } }
    check(page == nil && chart == nil, "notch: closed, the page and its chart are gone", (page == nil, chart == nil))
  }
  static func reach(_ week: AgentWeek) throws {
    for (shape, name) in [(AgentWeekShape.grid, "grid"), (.ridge, "ridge"), (.wheel, "wheel")] {
      let card = AgentWeekCard(week, shape, title: "", spoken: ""), few = AgentWeekCard(AgentWeek(Array(sample(Date()).prefix(6)), now: Date())!, shape, title: "", spoken: "")
      card.frame = NSRect(x: 0, y: 0, width: 700, height: 278)
      few.frame = card.frame
      let window = host(card)
      card.onHover = { _ in }
      check(window.makeFirstResponder(card), "\(name): the keyboard reaches it")
      func press(_ code: UInt16) {
        if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code) { card.keyDown(with: event) }
      }
      if shape != .wheel {
        card.time = 0.1
        check(card.reading.now == week.best, "\(name): the busiest hour is the final one from the start")
        card.time = AgentDust.end
      }
      press(124)
      check(card.hovered == week.best, "\(name): the first key goes to the busiest hour")
      press(123)
      check(card.hovered == .init(day: week.best.day, hour: week.best.hour - 1), "\(name): left is an hour earlier")
      press(shape == .wheel ? 125 : 126)
      check(card.hovered == .init(day: max(0, week.best.day - 1), hour: week.best.hour - 1), "\(name): and a day earlier")
      press(53)
      check(card.hovered == nil, "\(name): Escape lets go")
      try save(few, "\(name)-few-hours")
      AgentHeat.strong = { true }
      try save(card, "\(name)-contrast")
      try save(few, "\(name)-few-hours-contrast")
      AgentHeat.strong = { false }
      window.contentView = nil
    }
  }

  /// The gold arc along the wheel's rim stands for three hours in a row that are known, as the sentence does.
  static func arc() {
    var calendar = Calendar.current
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 23, minute: 59))!, late = calendar.dateInterval(of: .hour, for: now)!.start
    func gold(_ hours: [AgentUsageHour], at hour: Double) -> Double {
      guard let week = AgentWeek(hours, now: now, calendar: calendar) else { return -1 }
      let card = AgentWeekCard(week, .wheel, title: "", spoken: "")
      card.frame = NSRect(x: 0, y: 0, width: 700, height: 278)
      let window = host(card)
      defer { window.contentView = nil }
      guard let rep = card.bitmapImageRepForCachingDisplay(in: card.bounds) else { return -1 }
      card.cacheDisplay(in: card.bounds, to: rep)
      let turn = .pi / 12 + hour * (2 * .pi - .pi / 6) / 24, r = Double(card.plot.width) / 2 + 3.5, scale = Double(rep.pixelsWide) / 700
      let color = rep.colorAt(x: Int((Double(card.plot.midX) + sin(turn) * r) * scale), y: Int((Double(card.plot.midY) - cos(turn) * r) * scale))?.usingColorSpace(.sRGB)
      return Double(color?.redComponent ?? -1)
    }
    let three = (0..<4).map { AgentUsageHour(hour: late.addingTimeInterval(Double(-$0) * 3600), tokens: 9_000) }
    check(gold(three, at: 21.4) > 0.5, "three known hours have their arc", gold(three, at: 21.4))
    check((0..<0.3).contains(gold([three[0]], at: 21.4)), "one hour alone has none", gold([three[0]], at: 21.4))
  }

  /// A code font is kept for good, so a wheel that is dragged through every height may ask for a few only.
  static func letters(_ week: AgentWeek) {
    let card = AgentWeekCard(week, .wheel, title: "", spoken: ""), window = host(card), before = NSFont.codesKept
    for height in stride(from: CGFloat(140), to: 300, by: 2) {
      card.frame = NSRect(x: 0, y: 0, width: 700, height: height)
      if let rep = card.bitmapImageRepForCachingDisplay(in: card.bounds) { card.cacheDisplay(in: card.bounds, to: rep) }
    }
    let new = NSFont.codesKept - before
    check((1...60).contains(new),"eighty heights of the wheel need few fonts", new)
    window.contentView = nil
  }

  static func dust(_ week: AgentWeek) {
    for (shape, name) in [(AgentWeekShape.grid, "grid"), (.ridge, "ridge"), (.wheel, "wheel")] {
      let card = AgentWeekCard(week, shape, title: "", spoken: "")
      card.frame = NSRect(x: 0, y: 0, width: 700, height: 278)
      let began = Date(), dust = card.dust(floor: 305), took = Date().timeIntervalSince(began)
      let homes = dust.grains.map(\.home), end = dust.places(AgentDust.settled + 0.1)
      check(dust.grains.count > 3000 && dust.grains.count < 60000, "\(name): a cloud, not a flood", dust.grains.count)
      check(zip(homes, end).allSatisfy { abs($0.x - $1.x) < 0.01 && abs($0.y - $1.y) < 0.01 }, "\(name): every grain comes home")
      check(dust.grains.allSatisfy { Double($0.due + AgentDust.over) <= AgentDust.settled + Double(AgentDust.spread) + 0.01 }, "\(name): none stays")
      check((0...20).allSatisfy { AgentDust.solid(CGFloat($0) / 20, AgentDust.settled) == 1 && AgentDust.solid(CGFloat($0) / 20, 0.5) == 0 }, "\(name): the chart is whole when the dust ends")
      check(dust.loosened(2.2).grains.count > 0 && card.dust(floor: 305, leaves: true).grains.count == dust.grains.count, "\(name): it can be blown away")
      print("INFO \(name) grains \(dust.grains.count), made in \(Int(took * 1000)) ms in this unoptimised build")
      for d in 0..<7 { for h in 0..<24 where card.slot(at: card.center(.init(day: d, hour: h))) != .init(day: d, hour: h) {
        check(false, "\(name): the pointer finds each hour", (d, h))
      } }
    }
  }

  private static func pages(_ hub: OrbitWorkspace, _ live: Live) throws {
    AgentMotionView.reduceMotion = { false }
    AgentMotionView.isSeen = { _ in false }
    let full = AgentDashboard(hub: hub)
    full.frame = NSRect(x: 0, y: 0, width: 760, height: full.height(for: 760))
    let window = host(full)
    full.refresh()
    full.layoutSubtreeIfNeeded()
    for (tab, name) in [(0, "overview"), (2, "usage"), (3, "limits")] {
      full.tabs.picked?(tab)
      full.layoutSubtreeIfNeeded()
      guard let card = full.pages.week else { check(false, "\(name): its chart"); continue }
      check(card.time == AgentDust.end && !full.pages.moves, "\(name): unseen, it is finished and still")
      let said = words(full.pages)
      check(said.contains("Busiest hour Thursday 19:00"), "\(name): VoiceOver hears the busiest hour", said)
      if tab != 2 { check(said.contains("64 percent") && said.contains("93 percent"), "\(name): and the limits") }
      try save(full, "notch-\(name)")
      card.hover(.init(day: card.week.best.day, hour: 12))
      check(card.dim == 1, "\(name): the hour under the pointer is lit at once when nothing may move")
      try save(full, "notch-\(name)-hover")
      card.hover(nil)
      check(card.dim == 0, "\(name): and let go")
    }
    // A number that changes keeps the page as it is.
    full.tabs.picked?(3)
    full.pages.week?.hover(.init(day: 2, hour: 9))
    live.hours[0].tokens += 40_000
    full.tick()
    check(full.pages.week?.hovered == .init(day: 2, hour: 9) && full.pages.week?.time == AgentDust.end, "new numbers don't let go of the pointer or start the dust again")

    // A minute later the cards are the same ones. When a limit has run out, its number goes.
    let kept = full.pages.week, start = Calendar.current.dateInterval(of: .hour, for: Date())!.start, limits = live.limits
    live.limits = [AgentLimit(provider: "Claude", window: "5 hours", used: 64, resets: start.addingTimeInterval(1_800), at: start)]
    full.pages.time = { start.addingTimeInterval(60) }
    full.tick()
    let first = full.pages.week, said = words(full.pages)
    check(first !== kept && said.contains("64 percent") && said.contains("resets in 29m"), "a new limit is shown", said)
    full.pages.time = { start.addingTimeInterval(125) }
    full.tick()
    check(full.pages.week === first && words(full.pages).contains("resets in 28m"), "another minute changes the words and keeps the cards", words(full.pages))
    full.pages.time = { start.addingTimeInterval(1_801) }
    full.tick()
    check(!words(full.pages).contains("64 percent") && words(full.pages).contains("Reset since"), "a limit that ran out shows no old number", words(full.pages))
    full.pages.time = { Date() }
    live.limits = limits
    full.tick()

    // Seen: it moves until it is done, and stops when it can't be seen.
    AgentMotionView.isSeen = { _ in true }
    full.tabs.picked?(0)
    check(full.pages.moves && full.pages.week?.time == 0, "seen, the dust flies", full.pages.week?.time ?? -1)
    AgentMotionView.isSeen = { _ in false }
    NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    check(!full.pages.moves && full.pages.week?.time == AgentDust.end && !full.pages.silk.isMoving, "covered, all of it stops")
    AgentMotionView.isSeen = { _ in true }
    AgentMotionView.reduceMotion = { true }
    full.tabs.picked?(2)
    check(!full.pages.moves && !full.pages.silk.isMoving && full.pages.week?.time == AgentDust.end, "with Reduce Motion it is a still picture")
    AgentMotionView.reduceMotion = { false }
    full.tabs.picked?(1)
    check(!full.pages.moves && !full.pages.silk.isMoving, "on Sessions nothing of it moves")

    // The dust comes once a day for each chart. After that the chart is there at once, in the Library too.
    full.tabs.picked?(0)
    check(full.pages.week?.time == AgentDust.end && full.pages.silk.isMoving, "opened again, the chart is there at once", full.pages.week?.time ?? -1)
    full.tabs.picked?(2)
    check(full.pages.week?.time == 0, "a chart that only stood still under Reduce Motion still has its dust", full.pages.week?.time ?? -1)
    let library = SessionsPage(frame: NSRect(x: 0, y: 0, width: 900, height: 620)), second = host(library)
    library.show(agents: true)
    library.tabs.buttons[0].run?()
    library.layoutSubtreeIfNeeded()
    check(library.board.week?.time == AgentDust.end && library.board.silk.isMoving, "the Library shows it at once when the notch had its dust that day", library.board.week?.time ?? -1)
    library.tabs.buttons[3].run?()
    check(library.board.week?.time == 0, "and brings the dust of a chart that is new that day", library.board.week?.time ?? -1)
    library.stop()
    second.contentView = nil
    full.pages.time = { Calendar.current.date(byAdding: .day, value: 1, to: Date())! }
    full.tabs.picked?(0)
    check(full.pages.week?.time == 0, "the next day it comes again", full.pages.week?.time ?? -1)
    full.pages.time = { Date() }
    full.tabs.picked?(1)
    AgentPages.forgetFlown()

    // On Sessions, or with the page closed, the chart and the silk are let go. Back again, both are there, also with Reduce Motion.
    weak var chart: AgentWeekCard?
    func silk(_ pages: AgentPages) -> Bool { pages.silk.layer?.sublayers?.first?.contents != nil }
    AgentMotionView.reduceMotion = { true }
    for how in ["Sessions", "closed"] {
      autoreleasepool {
        full.tabs.picked?(0)
        full.layoutSubtreeIfNeeded()
        full.layer.map(layers)
        chart = full.pages.week
        check(chart != nil && silk(full.pages), "\(how): there is a chart")
        if how == "Sessions" { full.tabs.picked?(1) } else { full.isHidden = true }
      }
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
      check(chart == nil && full.pages.cards.isEmpty && !silk(full.pages), "\(how): its pictures are let go", (chart == nil, full.pages.cards.count, silk(full.pages)))
      // Shown again by its parent, nobody calls the page before the next tick: it has to be whole by itself.
      // In a pool of its own, as each event has in the app: the one of this whole run would keep the chart to the end.
      autoreleasepool {
        if how == "closed" { full.isHidden = false } else { full.tabs.picked?(0) }
        check(full.pages.week?.time == AgentDust.end && silk(full.pages), "\(how): and back again", full.pages.week?.time ?? -1)
      }
    }
    // A tick while the parent is hidden makes nothing.
    full.isHidden = true
    full.refresh()
    check(full.pages.week == nil && full.pages.cards.isEmpty, "hidden: a tick makes no chart", full.pages.cards.count)
    full.isHidden = false
    AgentMotionView.reduceMotion = { false }
    full.tabs.picked?(1)

    // The moments of the dust, one tab after another as a person presses them.
    let film = ProcessInfo.processInfo.environment["ORBIT_FILM"] != nil
    for (tab, name) in [(0, "overview"), (2, "usage"), (3, "limits")] {
      full.tabs.picked?(tab)
      full.layoutSubtreeIfNeeded()
      full.pages.freeze()
      let times = film ? stride(from: 0, to: AgentDust.end, by: 1.0 / 60).map { $0 } : [0.5, 1.2, 1.8, 2.6, 3.4, 4.3]
      for (i, time) in times.enumerated() {
        full.pages.pose(time)
        try save(full, "dust-\(name)-\(String(format: "%03d", i))")
      }
      let began = Date()
      for i in 0..<20 { full.pages.pose(1 + Double(i) * 0.05) }
      print("INFO \(name): a frame of dust takes \(Int(Date().timeIntervalSince(began) * 50)) ms in this unoptimised build")
      full.pages.pose(AgentDust.end)
    }
    AgentMotionView.isSeen = { _ in false }
    live.limits = []
    full.tick()
    check(words(full.pages).contains("No limits yet"), "without limits it says so")
    try save(full, "notch-limits-none")
    // The first day: most of the week is unknown.
    live.hours = Array(sample(Date()).prefix(6))
    full.tabs.picked?(0)
    try save(full, "notch-overview-first-day")
    // Increase Contrast, switched while the page is open: every card follows, not the chart alone.
    let parts = all(full.pages).compactMap { $0 as? AgentUsageCanvas }, before = AgentHeat.strong
    full.layer.map(layers)
    var drawn = Set<ObjectIdentifier>()
    for part in parts { let paint = part.paint, id = ObjectIdentifier(part); part.paint = { drawn.insert(id); paint?($0) } }
    full.layer.map(layers)
    check(drawn.isEmpty, "the cards stand drawn", drawn.count)
    AgentHeat.strong = { !before() }
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: NSWorkspace.shared)
    full.layer.map(layers)
    check(parts.count > 4 && drawn.count == parts.count, "Increase Contrast redraws the whole page", (drawn.count, parts.count))
    AgentHeat.strong = before
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: NSWorkspace.shared)
    live.hours = []
    full.tick()
    check(full.pages.week == nil, "no hours, no chart of them")
    live.hours = sample(Date())
    window.contentView = nil
  }

  private static func library(_ hub: OrbitWorkspace, _ live: Live) throws {
    AgentMotionView.isSeen = { _ in false }
    for (palette, look) in [(StudyPalette.light, "light"), (.night, "dark")] {
      for (width, height) in [(900.0, 620.0), (860, 560), (690, 500)] {
        let page = SessionsPage(frame: NSRect(x: 0, y: 0, width: width, height: height)), window = host(page)
        page.palette = palette
        page.show(agents: false)
        page.stop()
        check(!page.hasBoard, "Live Activity alone never builds the charts")
        page.show(agents: true)
        page.layoutSubtreeIfNeeded()
        check(page.tabs.selected == 1 && !page.tabs.isHidden, "the Library opens on Sessions")
        for (tab, name) in [(1, "sessions"), (0, "overview"), (2, "usage"), (3, "limits")] {
          page.tabs.buttons[tab].run?()
          page.layoutSubtreeIfNeeded()
          if tab != 1 { check(page.board.week != nil && !page.board.isHidden, "\(look) \(name) in the Library") }
          try save(page, "library-\(look)-\(Int(width))-\(name)")
          if tab != 1 { check(page.board.week?.footnote.contains("o count is 0") == true, "\(name) \(Int(width)) wide says what no count means", page.board.week?.footnote ?? "-") }
        }
        // With no agent at all the limits still run out by themselves.
        let (see, sleep) = (PageClock.canBeSeen, PageClock.sleep)
        PageClock.canBeSeen = { _ in true }
        PageClock.sleep = { _ in try await Task.sleep(for: .milliseconds(20)) }
        live.limits = [AgentLimit(provider: "Claude", window: "5 hours", used: 64, resets: Date(timeIntervalSinceNow: 7_500), at: Date())]
        page.tabs.buttons[3].run?()
        check(hub.data.sessions.isEmpty && words(page.board).contains("64 percent"), "limits without an agent", words(page.board))
        page.board.time = { Date(timeIntervalSinceNow: 8_000) }
        let end = Date(timeIntervalSinceNow: 5)
        while words(page.board).contains("64 percent"), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        check(!words(page.board).contains("64 percent"), "they run out while the page is only looked at")
        (PageClock.canBeSeen, PageClock.sleep) = (see, sleep)
        live.limits = []
        page.show(agents: false)
        check(page.tabs.isHidden, "Live Activity has no such tabs")
        page.stop()
        window.contentView = nil
      }
    }
  }

  static func main() throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    counts()
    arc()
    try old()
    try reach(AgentWeek(sample(Date()), now: Date())!)
    let (hub, live) = world()
    dust(AgentWeek(sample(Date()), now: Date())!)
    letters(AgentWeek(sample(Date()), now: Date())!)
    try pages(hub, live as! Live)
    try notch()
    try library(hub, live as! Live)
    print("RESULT passed \(passed), missed \(missed)")
    if missed > 0 { print("FAIL"); exit(1) }
    print("PASS")
  }
}
