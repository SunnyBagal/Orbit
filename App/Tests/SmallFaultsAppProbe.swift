import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts

@_silgen_name("orbit_guard_complete") private func orbitProbeFinished()

/// Six small faults from the third search: names without an ending, numbers in Settings, a quit while typing,
/// a watch over a crash, Reduce Motion for a floating card, a text that starts with many blanks.
/// Each case has a control. Synthetic text, own stores and defaults. Nothing is shown.
@main @MainActor
enum SmallFaultsAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  static func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }

  // MARK: W. A watch and a crash

  static func watch(quits: Bool) async throws {
    let suite = "orbit-small-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = OrbitWorkspace(adapters: { _ in [] }, usage: nil)
    first.connect(defaults: defaults)
    let now = Date()
    first.update(activity: true) { $0.sessions = [WatchSession(app: "Editor", bundle: "example.editor", agent: nil, started: now, resumed: now)] }
    await pause(300)
    if quits { first.stopAll() } // as applicationWillTerminate does
    await pause(4_000) // Orbit isn't running
    let second = OrbitWorkspace(adapters: { _ in [] }, usage: nil)
    second.connect(defaults: defaults)
    guard let session = second.data.sessions.first else { throw Failure(what: "no session") }
    check(session.finished != nil && session.accumulated < 2,
          "\(quits ? "control: a quit" : "a crash"), then 4 s without Orbit: the watch doesn't count them", String(format: "%.1f s, %@", session.accumulated, session.state.rawValue))
  }

  /// How the last time seen is kept: once a minute while a watch is open, on the clipboard check's wake.
  static func lastSeen() throws {
    let suite = "orbit-small-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!, key = "OrbitWatchesSeen"
    defer { defaults.removePersistentDomain(forName: suite) }
    func kept() -> Date? { defaults.object(forKey: key) as? Date }
    func open() -> OrbitWorkspace {
      let hub = OrbitWorkspace(adapters: { _ in [] }, usage: nil)
      hub.connect(defaults: defaults)
      return hub
    }
    let first = open(), now = Date(), start = now.addingTimeInterval(-7_200)
    first.update { $0.queue = [] }
    first.pollDiscovery(idle: false, at: now + 600)
    check(kept() == nil, "without a watch no time is written")
    var paused = WatchSession(app: "Editor", bundle: "example.editor", agent: nil, started: start, resumed: start)
    paused.change(to: .paused, at: start + 60)
    first.update(activity: true) { $0.sessions = [WatchSession(app: "Editor", bundle: "example.editor", agent: nil, started: start, resumed: start), paused] }
    let begun = kept() ?? .distantPast
    first.pollDiscovery(idle: false, at: begun + 59)
    check(begun != .distantPast && kept() == begun, "a wake within the minute writes nothing")
    first.pollDiscovery(idle: false, at: begun + 61)
    check(kept() == begun + 61, "a wake after a minute writes the time")
    first.pollDiscovery(idle: false, at: now - 3_600) // the clock went back: that counts at once
    check(kept() == now - 3_600, "a clock that went back is followed")
    let again = open().data.sessions
    check(again.count == 2 && abs(again[0].accumulated - 3_600) < 1 && abs((again[0].finished ?? now).timeIntervalSince(now) + 3_600) < 1,
          "a watch of two hours, last seen an hour ago: it ends there, with one hour", String(format: "%.0f s", again.first?.accumulated ?? -1))
    check(again.last?.accumulated == 60 && again.last?.finished != nil, "a paused watch keeps its minute")
    let bytes = try JSONEncoder().encode(first.data)
    defaults.set(bytes, forKey: "OrbitWorkspace.v1")
    defaults.removeObject(forKey: key)
    check(abs((open().data.sessions.first?.accumulated ?? 0) - 7_200) < 5, "a record from an older Orbit has no such time: it ends now, as before")
  }

  // MARK: N. Saving files with long and strange names

  static func names() throws {
    let root = try makeTemporaryStoreDirectory("small-names"), files = FileManager.default
    let store = try ClipStore(directory: root.appendingPathComponent("store"))
    let list = [("control: a short name", "short.txt"), ("control: two endings", "photo.tar.gz"), ("control: a leading dot", ".hidden"),
                ("a name of 255 letters", String(repeating: "a", count: 251) + ".txt"),
                ("a name of 255 letters without an ending", String(repeating: "c", count: 255)),
                ("126 emoji", String(repeating: "👩", count: 126) + ".md"),
                ("a direction mark in the ending", "x.\u{202E}txt"), ("a trailing dot", "end."),
                ("a blank in the ending", "Dr. Smith letter"), ("a number with a dot", "Meeting 12.5 notes")]
    for (n, (what, name)) in list.enumerated() {
      let from = root.appendingPathComponent("from\(n)"), out = root.appendingPathComponent("out\(n)"), url = from.appendingPathComponent(name)
      try files.createDirectory(at: from, withIntermediateDirectories: true)
      try Data("synthetic".utf8).write(to: url)
      guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: n + 1, [(PasteboardTypes.fileURL, .bytes(url.dataRepresentation))]),
        context: CaptureContext(frontmostAppBundleID: nil, now: Date())) else { throw Failure(what: "file clip") }
      func save() -> String { do { return try ClipBundle.save([id], from: store, images: out, texts: out).lastPathComponent } catch { return "error \((error as NSError).domain) \((error as NSError).code)" } }
      let first = save(), second = save(), third = save()
      check(first == name, "\(what): saved under its own name", first == name ? "" : "saved as \(first.debugDescription)")
      let ending = name.split(separator: ".").last.map { "." + $0 } ?? ""
      let keeps = !["control: a short name", "control: two endings", "a name of 255 letters", "126 emoji"].contains(what) || second.hasSuffix(" 2" + ending)
      check(!second.hasPrefix("error") && !third.hasPrefix("error") && Set([first, second, third]).count == 3 && keeps && !second.contains("\u{FFFD}"),
            "\(what): saved a second and a third time beside it", second.hasPrefix("error") ? second : "\(second.utf16.count) letters")
    }
  }

  static func archiveNames() throws {
    let file = try makeTemporaryStoreDirectory("small-zip").appendingPathComponent("a.zip")
    try Data().write(to: file)
    let handle = try FileHandle(forWritingTo: file)
    var zip = ZipWriter(handle)
    let long = String(repeating: "a", count: 251) + ".txt"
    for name in ["Dr. Smith letter", "Dr. Smith letter", "note.txt", "note.txt", long, long] { try zip.add(name, Data()) }
    try zip.finish()
    try handle.close()
    let bytes = try Data(contentsOf: file)
    func has(_ name: String) -> Bool { bytes.range(of: Data(name.utf8)) != nil }
    check(has("note 2.txt"), "control: a second note.txt in an archive is note 2.txt")
    check(has("Dr. Smith letter 2"), "a second name without an ending in an archive keeps all of it")
    check(has(String(repeating: "a", count: 249) + " 2.txt") && !has(String(repeating: "a", count: 250) + " 2.txt"), "a second name of 255 letters in an archive still fits on a disk")
  }

  // MARK: T. A text that starts with many blanks

  static func blankTitle() throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("small-blank"))
    func title(_ n: Int, _ text: String) throws -> String {
      guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text(text))]),
        context: CaptureContext(frontmostAppBundleID: nil, now: Date())), let clip = try store.summary(id) as ItemSummary? else { throw Failure(what: "clip") }
      return clip.title
    }
    func row(_ title: String) -> Int { PanelPresentationHelpers.singleLineRowTitle(title).trimmingCharacters(in: .whitespacesAndNewlines).count }
    let few = try title(1, String(repeating: " ", count: 10) + "synthetic")
    check(few == String(repeating: " ", count: 10) + "synthetic", "control: a text after 10 blanks keeps its title as it was", "\(few.count) letters")
    check(row(try title(2, String(repeating: " ", count: 1_100) + "synthetic")) == 9, "a text after 1,100 blanks: its row says something")
    check(row(try title(3, String(repeating: "\n", count: 1_100) + "synthetic")) == 9, "a text after 1,100 empty lines: its row says something")
  }

  // MARK: R. A floating card

  static var lessMotion = false
  static func floating() throws {
    guard let getter = class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.accessibilityDisplayShouldReduceMotion)) else { throw Failure(what: "swizzle") }
    let block: @convention(block) (AnyObject) -> Bool = { _ in MainActor.assumeIsolated { lessMotion } }
    let old = method_setImplementation(getter, imp_implementationWithBlock(block))
    defer { method_setImplementation(getter, old) }
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("small-float")), shelf = OrbitWorkspace.shared.data.shelves[0]
    for less in [false, true] {
      lessMotion = less
      let cards = FloatingShelf()
      cards.show(shelf, store: store, near: .zero)
      let parts = cards.probeCards[shelf.id]?.contentView?.subviews ?? []
      let moves = parts.contains { $0.layer?.animation(forKey: "notch-enter-transform") != nil }
      check(!parts.isEmpty && moves != less, less ? "Reduce Motion: a floating card appears without moving or zooming" : "control: a floating card moves in", "moves \(moves)")
      cards.close(shelf.id)
    }
  }

  // MARK: D, Q. Numbers in Settings

  static let label = "Clips to keep, without pinned (100 to 100,000)"

  static func field(_ label: String, of window: NSWindow) throws -> NSTextField {
    guard let field = window.contentView.map(views)?.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == label && $0.isEditable })
    else { throw Failure(what: "no field") }
    return field
  }

  static func typed(_ text: String, in label: String, of window: NSWindow) throws {
    let field = try field(label, of: window)
    guard window.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else { throw Failure(what: "no editor") }
    editor.selectAll(nil)
    editor.insertText(text, replacementRange: editor.selectedRange())
  }

  static func historyPage(_ settings: AppSettings, tab: OrbitSettingsViewController.Tab = .history) throws -> (SettingsWindow, NSWindow) {
    OrbitSettingsViewController.lastSelectedTab = tab
    let owner = SettingsWindow()
    owner.prepareWindow(settings: settings)
    guard let window = owner.window else { throw Failure(what: "no Settings window") }
    window.layoutIfNeeded()
    return (owner, window)
  }

  static func reason(in window: NSWindow) -> NSTextField? {
    window.contentView.map(views)?.compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("Can’t read that") && !$0.isHiddenOrHasHiddenAncestor }
  }

  /// In a process of its own: a Mac's region is read once. Nil: not a number there.
  static let regions: [String: [(String, Int?)]] = [
    "en_US": [("4000", 4_000), ("5,000", 5_000), ("٦٠٠٠", 6_000), ("7000 ", 7_000), ("5.000", nil), ("many", nil), ("", nil), ("5,00", nil), ("5,", nil)],
    "de_DE": [("4000", 4_000), ("5.000", 5_000), ("٦٠٠٠", 6_000), ("5,000", nil), ("5.00", nil)],
    "ar_EG": [("4000", 4_000), ("٥٬٠٠٠", 5_000)],
  ]

  static func numbers(_ region: String) throws {
    let suite = "orbit-small-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    check(Locale.current.identifier == region, "control: this process is in \(region)", Locale.current.identifier)
    for (text, wanted) in regions[region] ?? [] {
      let old = settings.values.historyLimit
      let (owner, window) = try historyPage(settings)
      try typed(text, in: label, of: window)
      window.makeFirstResponder(nil)
      let now = settings.values.historyLimit, shown = try field(label, of: window).stringValue, said = reason(in: window)
      if let wanted {
        check(now == wanted && said == nil, "\(region), \(text.debugDescription) typed: taken", "\(now)")
      } else {
        check(now == old && shown == "\(old)", "control: \(region), \(text.debugDescription) typed: the old number is back", "\(now)")
        check(said?.stringValue.contains("\(old)") == true, "\(region), \(text.debugDescription) typed: a short reason is shown", said?.stringValue ?? "none")
        if let said {
          for width in [window.contentView!.frame.width, 340] {
            window.setContentSize(NSSize(width: width, height: 640))
            window.layoutIfNeeded()
            try typed(text, in: label, of: window)
            window.makeFirstResponder(nil)
            guard let note = reason(in: window), let row = note.superview, let title = row.subviews.compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == label }),
                  let box = row.subviews.last(where: { !($0 is NSTextField) }) else { check(false, "the reason has its row"); continue }
            let clear = title.isHidden || title.frame.minX + title.intrinsicContentSize.width <= note.frame.minX
            check(note.frame.minX >= 0 && note.frame.maxX <= box.frame.minX && clear && note.intrinsicContentSize.width <= note.frame.width + 0.5,
                  "\(region), window \(Int(window.contentView!.frame.width)) wide: the reason fits beside the number", "title hidden \(title.isHidden)")
          }
          _ = said
          try typed("4", in: label, of: window)
          check(reason(in: window) == nil, "\(region): the reason goes at the next typing")
        }
      }
      window.close()
      withExtendedLifetime(owner) {}
    }
  }

  static func grouped() throws {
    for region in regions.keys.sorted(by: >) {
      let child = Process(), output = Pipe()
      child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
      child.arguments = ["-AppleLocale", region]
      child.standardOutput = output
      try child.run()
      let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      child.waitUntilExit()
      let lines = text.split(separator: "\n").filter { $0.hasPrefix("ok  ") || $0.hasPrefix("BAD ") }
      lines.forEach { print($0) }
      good += lines.filter { $0.hasPrefix("ok") }.count
      bad += lines.filter { $0.hasPrefix("BAD") }.count
      check(child.terminationStatus == 0 && text.contains("REGION DONE"), "control: the process for \(region) came to its end")
    }
  }

  /// What a half typed number does at Quit: a limit only goes up there, because the next start deletes by it.
  static func quitLimits() async throws {
    let days = "Keep items for (days)", megabytes = "Space on disk in MB (100 or more)", dwell = "Hover dwell (ms)"
    func quit(_ text: String, in label: String, tab: OrbitSettingsViewController.Tab = .history,
              prepare: (AppSettings) -> Void = { _ in }, behind: (AppSettings, NSWindow) async throws -> Void = { _, _ in }) async throws -> AppSettings.Values {
      let suite = "orbit-small-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
      defer { defaults.removePersistentDomain(forName: suite) }
      let settings = AppSettings(defaults: defaults)
      prepare(settings)
      let (owner, window) = try historyPage(settings, tab: tab)
      defer { window.close(); withExtendedLifetime(owner) {} }
      try await behind(settings, window)
      try typed(text, in: label, of: window)
      if label == days, text == "45" { settings.values.expireAfterDays = nil } // switched off elsewhere meanwhile
      OrbitSettingsViewController.takeTypedNumber()
      return AppSettings(defaults: defaults).values
    }
    /// The switch asks for the days on a sheet, kept off screen here. Turn On takes its 30.
    func expire(_ settings: AppSettings, _ window: NSWindow) async throws {
      guard let toggle = window.contentView.map(views)?.compactMap({ $0 as? NSSwitch }).first(where: { $0.accessibilityLabel() == "Expire older unpinned items" }) else { throw Failure(what: "no switch") }
      let (begin, finish) = (ExpirySheet.begin, ExpirySheet.finish)
      defer { (ExpirySheet.begin, ExpirySheet.finish) = (begin, finish) }
      var sheet: NSPanel?, ended: (() -> Void)?
      ExpirySheet.begin = { _, panel, done in (sheet, ended) = (panel, done) }
      ExpirySheet.finish = { _, _ in ended?() }
      toggle.performClick(nil)
      guard let turnOn = sheet?.contentView.map(views)?.compactMap({ $0 as? OrbitPillButton }).first(where: { $0.accessibilityLabel() == "Turn On" }) else { throw Failure(what: "no sheet") }
      for _ in 0..<100 where !turnOn.isEnabled { await pause(20) }
      turnOn.onPress?()
      window.layoutIfNeeded()
      guard settings.values.expireAfterDays == 30 else { throw Failure(what: "not switched on") }
    }
    let five = try await quit("5", in: label, prepare: { $0.values.historyLimit = 4_000 }).historyLimit
    check(five == 4_000, "Quit at 5 of 5000: the saved limit stays", "\(five)")
    let raised = try await quit("5000", in: label, prepare: { $0.values.historyLimit = 4_000 }).historyLimit
    check(raised == 5_000, "Quit with a raised limit typed: kept", "\(raised)")
    let budget = try await quit("200", in: megabytes).diskBudgetMB
    check(budget == 1_000, "Quit with a lower disk budget typed: the saved one stays", "\(budget)")
    let age = try await quit("3", in: days, behind: expire).expireAfterDays
    check(age == 30, "the age limit switched on, then Quit at 3: its 30 days stay", "\(age ?? -1)")
    let longer = try await quit("90", in: days, behind: expire).expireAfterDays
    check(longer == 90, "the age limit switched on, then Quit at 90: kept", "\(longer ?? -1)")
    let none = try await quit("45", in: days, prepare: { $0.values.expireAfterDays = 30 }).expireAfterDays
    check(none == nil, "no age limit any more, Quit at 45 days: still none", "\(none ?? -1)")
    let hover = try await quit("150", in: dwell, tab: .general).hoverDwellMilliseconds
    check(hover == 150, "Quit with a lower number that deletes nothing: kept", "\(hover)")
  }

  @MainActor final class AtQuit: NSObject {
    private let work: () -> Void
    init(_ work: @escaping () -> Void) { self.work = work }
    @objc func run() { work() }
  }

  /// The real app's delegate and the real `terminate`, so this is the last case: it ends the process.
  static func quitWhileTyping() async throws {
    let suite = "orbit-small-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!, board = NSPasteboard.withUniqueName()
    let settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name(suite))
    var environment = LaunchEnvironment()
    environment.makeStatusItem = { nil }; environment.makeSettings = { settings }
    environment.ordinaryStore = try makeTemporaryStoreDirectory("small-quit"); environment.openBenchStore = { nil }
    environment.isBenchLaunch = { true }
    environment.makeCapture = { store, _ in CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board) }
    environment.makeDrops = { store in
      DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil },
                            isMouseButtonDown: { false }, frontmostAppBundleID: { nil })
    }
    environment.startDrops = { _ in }; environment.registerHotkey = { _ in }
    environment.requestAccessibility = {}; environment.dismissAccessibilityWelcome = {}
    environment.explainUnavailable = { _ in false }
    let app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
    app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    NSApp.delegate = app
    await pause(300)
    let (owner, window) = try historyPage(settings)
    let budget = settings.values.diskBudgetMB
    try typed("777", in: "Space on disk in MB (100 or more)", of: window)
    window.makeFirstResponder(nil)
    await pause(100)
    guard let again = owner.window else { throw Failure(what: "window") }
    try typed("2500", in: label, of: again)
    // Registered after the delegate, so it runs after the delegate's own applicationWillTerminate.
    let last = AtQuit {
      let kept = AppSettings(defaults: defaults).values
      check(budget != 777 && kept.diskBudgetMB == 777, "control: a number typed and the field left, then Quit: kept", "\(kept.diskBudgetMB)")
      check(kept.historyLimit == 2_500, "a number typed, then Quit: kept", "\(kept.historyLimit)")
      defaults.removePersistentDomain(forName: suite); board.releaseGlobally()
      withExtendedLifetime((owner, app)) {}
      print("\(good) of \(good + bad) ok")
      fflush(stdout)
      if bad > 0 { exit(1) }
      orbitProbeFinished()
    }
    NotificationCenter.default.addObserver(last, selector: #selector(AtQuit.run), name: NSApplication.willTerminateNotification, object: nil)
    NSApp.terminate(nil)
    await pause(4_000)
    withExtendedLifetime(last) {}
    throw Failure(what: "still running after Quit")
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    if let i = CommandLine.arguments.firstIndex(of: "-AppleLocale") {
      do { try numbers(CommandLine.arguments[i + 1]) } catch { check(false, "stopped", "\(error)") }
      print("REGION DONE")
      fflush(stdout)
      orbitProbeFinished()
      exit(0)
    }
    let cases: [(String, @MainActor () async throws -> Void)] = [
      ("W", { try await watch(quits: true); try await watch(quits: false); try lastSeen() }),
      ("N", { try names(); try archiveNames() }),
      ("T", { try blankTitle() }),
      ("R", { try floating() }),
      ("D", { try grouped() }),
      ("Q limits", { try await quitLimits() }),
      ("Q", { try await quitWhileTyping() }),
    ]
    var finished = false
    Task { @MainActor in
      for (name, run) in cases {
        print("== \(name)")
        do { try await run() } catch { check(false, "case \(name) stopped", "\(error)") }
      }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
    // Only if Quit didn't end the process.
    print("\(good) of \(good + bad) ok")
    exit(1)
  }
}
