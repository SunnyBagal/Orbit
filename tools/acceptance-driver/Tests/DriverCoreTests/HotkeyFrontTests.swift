import AcceptanceChecks
import AppKit
import Carbon.HIToolbox
@testable import DriverCore
@testable import orbit_acceptance
import Testing

/// A whole run on a made-up Mac: a desktop with scratch windows, an Orbit that opens its panels on the hotkey, and a small
/// made-up store. Everything a test can change is a property.
@MainActor
final class MadeUpRun {
  static let textEdit: pid_t = 77, safari: pid_t = 78, other: pid_t = 99
  static let store = """
    CREATE TABLE item (id TEXT, panel TEXT, firstCopiedAt REAL, lastCopiedAt REAL, numberOfCopies INTEGER, pinOrder INTEGER, title TEXT);
    INSERT INTO item VALUES ('mine', 'text', 5, 5, 1, NULL, 'made up'), ('myimage', 'images', 4, 4, 1, NULL, '');
    """
  /// Orbit's panels as the window server lists them.
  static let panels: [(number: CGWindowID, layer: Int, bounds: CGRect)] = {
    let layer = ClassicPanel.layer(statusLayer: Int(CGWindowLevelForKey(.statusWindow)))
    return [(901, layer, CGRect(x: 100, y: 30, width: 440, height: 720)), (902, layer, CGRect(x: 540, y: 30, width: 440, height: 720))]
  }()

  let bench: Bench
  private(set) var session: Session!
  var front: pid_t? = textEdit
  /// The process that takes the keys.
  var taker: pid_t? = textEdit
  /// Runs while macOS is still answering who takes the keys.
  var whileAnswering: () -> Void = {}
  var clock = 0.0
  /// Whether TextEdit's scratch document has others beside it as tabs.
  var tab: Bool? = false
  var windows: [pid_t: [CGWindowID]] = [textEdit: [5], safari: [8]]
  var panelsOpen = false
  /// Orbit takes the hotkey.
  var hotkeyWorks = true
  var scripts: [(ScratchScript, TargetApp)] = []
  /// Answers a script; nil for the usual answer.
  var answer: (ScratchScript, TargetApp) -> NSAppleEventDescriptor? = { _, _ in nil }
  /// The scratch windows by app, each with what it shows.
  var shown: [Int: String] = [:]

  init(windows prepared: [TargetApp] = [.textEdit]) throws {
    bench = try Bench()
    var desktop = Desktop()
    desktop.frontApp = { [unowned self] in front }
    desktop.keyTaker = { [unowned self] in let named = taker; whileAnswering(); return named }
    desktop.clock = { [unowned self] in clock }
    desktop.bundle = { $0 == Self.textEdit ? TargetApp.textEdit.bundleID : $0 == Self.safari ? TargetApp.safari.bundleID : nil }
    desktop.windows = { [unowned self] pid in
      if pid == getpid() { return panelsOpen ? Self.panels : [] }
      return (self.windows[pid] ?? []).map { ($0, 0, CGRect(x: 0, y: 0, width: 400, height: 300)) }
    }
    desktop.focused = { $0 }
    desktop.pause = { _ in }
    desktop.isTab = { [unowned self] _, _ in tab }
    desktop.run = { [unowned self] script, app in
      scripts.append((script, app))
      if let answer = answer(script, app) { return answer }
      switch script {
      case .exists: return NSAppleEventDescriptor(boolean: true)
      case .shown(let id): return shown[id].map { NSAppleEventDescriptor(string: $0) } ?? .null()
      case .pageTitle: return NSAppleEventDescriptor(string: session.targets.pageTag + "0")
      default: return .null()
      }
    }
    let made = try DriverWiringTests.session(bench, desktop: desktop, store: Self.store)
    var scratch: [TargetApp: ScratchWindow] = [:]
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("t368-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for target in prepared {
      let file = folder.appendingPathComponent(target.rawValue), id = target == .textEdit ? 31 : 32
      try Data().write(to: file)
      shown[id] = target == .safari ? file.absoluteString : file.path
      scratch[target] = ScratchWindow(target: target, pid: target == .textEdit ? Self.textEdit : Self.safari, id: id,
                                      quartzID: target == .textEdit ? 5 : 8, identity: shown[id]!)
    }
    session = Session(options: made.options, orbit: OwnProcess(), copy: try TestCopy.confirm(TestCopyFactsTests.copy, place: TestCopyFactsTests.place, in: TestCopyFactsTests.mac()),
                      store: made.store, targets: Targets(scratch: folder, desktop: desktop, windows: scratch), tokens: TokenFactory(runTag: "unit"), outbox: bench.outbox)
    try bench.outbox.begin(EmptyStore())
    bench.outbox.created = ["mine", "myimage"]
    bench.wire.arrived = { [unowned self] event, destination in
      if destination == .session, event.type == .keyDown, event.flags.contains(.maskControl), hotkeyWorks { panelsOpen = true }
    }
    Input.outbox = bench.outbox
  }

  /// How many times the hotkey went out.
  var presses: Int { bench.wire.sent.filter { $0 == .event(.keyDown, .session) }.count }
  func end() { Input.outbox = nil }
}

/// The hotkey goes to whatever app takes keys if the copy doesn't take it.
@MainActor
@Suite("The hotkey only with the driver's own window in front")
struct HotkeyFrontTests {
  private func run(_ prepared: [TargetApp] = [.textEdit], _ body: (MadeUpRun) throws -> Void) throws {
    let run = try MadeUpRun(windows: prepared)
    defer { run.end() }
    try body(run)
  }

  /// Every press a check can ask for, each on a run of its own.
  private static let ways: [(name: String, press: (Session) throws -> Void)] = [
    ("a check's own press", { try $0.pressHotkey() }), ("opening the panels for a trial", { _ = try $0.showPanels() }),
    ("before the first hover", { try? $0.primeClipboard() }),
  ]

  @Test("With a scratch window in front it goes out, once")
  func allowed() throws {
    for way in Self.ways.prefix(2) {
      try run { run in
        try way.press(run.session)
        #expect(run.presses == 1 && run.session.over == nil, "\(way.name)")
      }
    }
    try run([.textEdit, .safari]) { run in
      (run.front, run.taker) = (MadeUpRun.safari, MadeUpRun.safari)
      try run.session.pressHotkey()
      #expect(run.presses == 1, "any of the scratch windows will do")
    }
  }

  @Test("Anything else in front, over it or taking the keys: nothing goes out, and the run goes on")
  func refused() throws {
    let cases: [(String, (MadeUpRun) -> Void)] = [
      ("another app is in front", { ($0.front, $0.taker) = (MadeUpRun.other, MadeUpRun.other) }),
      ("nothing is in front", { ($0.front, $0.taker) = (nil, nil) }),
      ("another window of TextEdit is in front", { $0.windows[MadeUpRun.textEdit] = [6, 5] }),
      ("the scratch window is on another Space", { $0.windows[MadeUpRun.textEdit] = [] }),
      ("an overlay such as Spotlight takes the keys", { $0.taker = MadeUpRun.other }),
      ("macOS doesn't say who takes the keys", { $0.taker = nil }),
      ("Orbit takes the keys without its panels, as with its Settings window", { ($0.front, $0.taker) = (getpid(), getpid()) }),
      ("open panels that don't take the keys, with another app in front", { ($0.front, $0.taker, $0.panelsOpen) = (MadeUpRun.other, MadeUpRun.other, true) }),
    ]
    for (why, change) in cases {
      for way in Self.ways {
        try run { run in
          change(run)
          try? way.press(run.session)
          #expect(run.bench.wire.sent.isEmpty && run.session.over == nil, "\(way.name): \(why)")
        }
      }
    }
    try run([]) { run in
      #expect(throws: HarnessError.self, "there is no scratch window") { try run.session.pressHotkey() }
      #expect(run.bench.wire.sent.isEmpty)
    }
  }

  @Test("The copy's own open panel in front will do too")
  func ownPanel() throws {
    try run { run in
      (run.front, run.taker, run.panelsOpen) = (MadeUpRun.other, getpid(), true)
      try run.session.pressHotkey()
      #expect(run.presses == 1)
    }
  }

  @Test("It is asked last: after the proof, right before the press")
  func askedLast() throws {
    try run { run in
      var proven = 0
      run.bench.duringProof = { proven += 1; run.front = MadeUpRun.other }
      #expect(throws: HarnessError.self) { try run.session.pressHotkey() }
      #expect(proven > 0 && run.bench.wire.sent.isEmpty, "an app came to the front during the proof")
    }
  }

  @Test("The first press that opens nothing ends the run and says why; it is never pressed again")
  func deaf() throws {
    for way in Self.ways {
      try run { run in
        run.hotkeyWorks = false
        #expect(run.session.hotkeyWait == 1.5)
        run.session.hotkeyWait = 0.1
        #expect(!run.session.interrupted && RunStart(run.session) {}.refusal == nil)
        try? way.press(run.session)
        #expect(run.presses == 1 && run.session.over == Outbox.deafHotkey, "\(way.name)")
        #expect(run.session.interrupted && RunStart(run.session) {}.refusal == Outbox.deafHotkey, "no other trial and no other check")
        run.hotkeyWorks = true
        for again in Self.ways { try? again.press(run.session) }
        #expect(throws: HarnessError(Outbox.deafHotkey)) { try run.bench.outbox.pressHotkey(while: { true }) }
        try? run.session.openPanels()
        #expect(run.presses == 1 && run.scripts.isEmpty, "\(way.name)")
      }
    }
    let result = ClipGuard.apply(ended: Outbox.deafHotkey, to: CheckResult(id: "A024", status: .pass, reason: "all well"))
    #expect(result.status == .fail && result.reason == Outbox.deafHotkey)
    #expect(ClipGuard.apply(ended: nil, to: CheckResult(id: "A024", status: .pass, reason: "all well")).status == .pass)
  }

  @Test("A press while the panels are open is no proof of anything, and Ctrl-C during the wait is not a dead hotkey")
  func notDeaf() throws {
    try run { run in
      (run.panelsOpen, run.hotkeyWorks) = (true, false)
      try run.session.pressHotkey()
      #expect(run.session.over == nil)
    }
    try run { run in
      run.hotkeyWorks = false
      run.bench.wire.arrived = { _, _ in orbit_acceptance.stopRequested = true }
      defer { orbit_acceptance.stopRequested = false }
      #expect(throws: HarnessError.self) { try run.session.pressHotkey() }
      #expect(run.session.over == nil && RunStart(run.session) {}.refusal == "run interrupted before this check")
    }
  }

  @Test("A024: when no scratch window is in front, opening the panels brings TextEdit's first")
  func bringsScratchForward() throws {
    try run { run in
      (run.front, run.taker) = (MadeUpRun.other, MadeUpRun.other)
      run.answer = { script, _ in
        if script == .activate { (run.front, run.taker) = (MadeUpRun.textEdit, MadeUpRun.textEdit) }
        return nil
      }
      try run.session.openPanels()
      #expect(run.presses == 1 && run.scripts.first?.0 == .activate && run.scripts.first?.1 == .textEdit)
    }
    try run { run in
      try run.session.openPanels()
      #expect(run.presses == 1 && run.scripts.isEmpty, "it is in front already")
    }
    try run { run in
      (run.front, run.taker) = (MadeUpRun.other, MadeUpRun.other)
      #expect(throws: HarnessError.self, "it didn't come") { try run.session.openPanels() }
      #expect(run.bench.wire.sent.isEmpty)
    }
  }

  @Test("Letters and Control-arrow aren't sent either while an overlay takes the keys")
  func otherKeys() throws {
    try run { run in
      run.taker = MadeUpRun.other
      #expect(throws: HarnessError.self) { try run.session.typeThroughSystem("a", expecting: .textEdit) }
      #expect(throws: HarnessError.self) { try run.session.switchDesktopSpace(forward: true) }
      #expect(run.bench.wire.sent.isEmpty)
      run.taker = getpid()
      try run.session.typeThroughSystem("a", expecting: .textEdit)
      #expect(run.bench.wire.sent.count == 2, "Orbit's own panel over the scratch window is meant to get them")
    }
  }

  @Test("The live desktop asks the whole Mac who takes the keys, not one app")
  func liveDesktop() throws {
    // Asking would read the owner's Mac, so this reads the source.
    let source = try #require(try PrivacyTests.sources("orbit-acceptance").first { $0.name == "Targets.swift" }?.text)
    #expect(source.contains("""
        var keyTaker: () -> pid_t? = {
          let mac = AXUIElementCreateSystemWide()
          AXUIElementSetMessagingTimeout(mac, Float(keyTakerLimit))
          defer { AXUIElementSetMessagingTimeout(mac, 0) }
          guard let focused: AXUIElement = axAttribute(mac, kAXFocusedUIElementAttribute) else { return nil }
          var pid: pid_t = 0
          return AXUIElementGetPid(focused, &pid) == .success ? pid : nil
        }
      """))
    #expect(source.contains("  var frontApp: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }\n"))
  }

  // MARK: The second Space (A021)

  /// ⌃→ hides the first scratch window and ⌃← shows it again. `opens` answers for the window made there.
  private func spaces(_ run: MadeUpRun, opens: @escaping (MadeUpRun) -> Void) {
    run.bench.wire.arrived = { event, destination in
      guard event.type == .keyDown else { return }
      if destination == .session { run.panelsOpen = true; return }
      let away = event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_RightArrow)
      run.windows[MadeUpRun.textEdit] = away ? [] : [5]
      (run.front, run.taker) = away ? (MadeUpRun.other, MadeUpRun.other) : (MadeUpRun.textEdit, MadeUpRun.textEdit)
    }
    var open: Set<Int> = [31]
    run.answer = { script, _ in
      switch script {
      case .windowIDs:
        let list = NSAppleEventDescriptor.list()
        for id in open.sorted() { list.insert(NSAppleEventDescriptor(int32: Int32(id)), at: 0) }
        return list
      case .open(let file):
        open.insert(40)
        run.shown[40] = file
        opens(run)
      case .activate: (run.front, run.taker) = (MadeUpRun.textEdit, MadeUpRun.textEdit)
      case .close(let id): open.remove(id)
      default: break
      }
      return nil
    }
  }

  @Test("A021: the second Space gets its own scratch window before any hotkey, and it is closed on the way back")
  func secondSpace() throws {
    try run { run in
      spaces(run) { $0.windows[MadeUpRun.textEdit] = [9] }
      #expect(try run.session.switchDesktopSpace(forward: true))
      #expect(run.session.targets.onNextSpace?.quartzID == 9)
      try run.session.pressHotkey()
      #expect(run.presses == 1)
      run.panelsOpen = false
      run.front = MadeUpRun.other
      #expect(throws: HarnessError.self, "another app came to the front there") { try run.session.pressHotkey() }
      try? run.session.openPanels()
      #expect(run.presses == 1 && run.scripts.filter { $0.0 == .activate }.count == 1, "TextEdit isn't called: that could change the Space")
      #expect(try run.session.switchDesktopSpace(forward: false))
      #expect(run.session.targets.onNextSpace == nil && run.scripts.last?.0 == .close(window: 40))
    }
  }

  @Test("A021: no window there, or the Mac jumped back: no hotkey, the driver returns and the check says why")
  func noSecondWindow() throws {
    for windows in [[], [5], [5, 9]] as [[CGWindowID]] {
      try run { run in
        spaces(run) { $0.windows[MadeUpRun.textEdit] = windows }
        #expect(throws: HarnessError("no scratch window opened on the second Space"), "\(windows)") { try run.session.switchDesktopSpace(forward: true) }
        #expect(run.presses == 0 && run.windows[MadeUpRun.textEdit]?.contains(5) == true, "\(windows)")
        #expect(run.session.targets.onNextSpace == nil && run.scripts.last?.0 == .close(window: 40), "\(windows)")
        #expect(run.scripts.allSatisfy { $0.0 != .activate }, "\(windows)")
      }
    }
  }

  @Test("p2: a window that opened there but doesn't come to the front: no hotkey, back, and closed")
  func staysBehind() throws {
    try run { run in
      spaces(run) { $0.windows[MadeUpRun.textEdit] = [9] }
      let usual = run.answer
      run.answer = { script, app in
        let answer = usual(script, app)
        if script == .activate { (run.front, run.taker) = (MadeUpRun.other, MadeUpRun.other) }
        return answer
      }
      #expect(throws: HarnessError("the scratch window on the second Space did not come to the front")) { try run.session.switchDesktopSpace(forward: true) }
      #expect(run.presses == 0 && run.session.targets.onNextSpace == nil && run.scripts.last?.0 == .close(window: 40))
    }
  }

  @Test("p10, tabs: two new windows there, or a tab: nothing is brought forward or typed, and the scratch document is closed")
  func severalOrTab() throws {
    for (windows, tab, why) in [([9, 10], false, Targets.several), ([10, 9], false, Targets.several), ([9], true, Targets.tabbed), ([9], nil, Targets.tabbed)]
      as [([CGWindowID], Bool?, String)] {
      try run { run in
        spaces(run) { $0.windows[MadeUpRun.textEdit] = windows }
        run.tab = tab
        #expect(throws: HarnessError(why), "\(windows)") { try run.session.switchDesktopSpace(forward: true) }
        #expect(run.presses == 0 && run.scripts.allSatisfy { $0.0 != .activate }, "\(windows)")
        #expect(run.scripts.filter { $0.0 == .close(window: 40) }.count == 1 && run.session.targets.onNextSpace == nil, "\(windows)")
        #expect(run.session.targets.closeAll() && run.session.targets.stillOpen.isEmpty)
      }
    }
  }

  @Test("p1, p3: at the end the second window is closed too, unless it shows something else by then; then it stays and is named")
  func secondAtTheEnd() throws {
    let letter = FileManager.default.temporaryDirectory.appendingPathComponent("t372-\(UUID().uuidString).rtf")
    try Data().write(to: letter)
    for changed in [false, true] {
      try run { run in
        spaces(run) { $0.windows[MadeUpRun.textEdit] = [9] }
        let there = try run.session.switchDesktopSpace(forward: true)
        #expect(there)
        if changed { run.shown[40] = letter.path }
        #expect(run.session.targets.closeAll() == !changed)
        #expect(run.scripts.contains { $0.0 == .close(window: 40) } == !changed && run.scripts.contains { $0.0 == .close(window: 31) })
        #expect(run.session.targets.stillOpen == (changed ? ["TextEdit, \"TextEdit scratch 2.rtf\""] : []))
      }
    }
  }

  // MARK: One trial

  @Test("m7, m9: a trial without a working paste guard sends no key to paste, and once it is over it waits for no paste")
  func trialWithoutGuard() throws {
    try run([.safari]) { run in
      (run.front, run.taker) = (MadeUpRun.safari, MadeUpRun.safari)
      var waited = false
      #expect(throws: HarnessError("event guard stopped")) {
        try run.session.write(SyntheticItem(id: "mine", label: "x", size: 7, isImage: false), path: .normal, into: .safari) {
          waited = run.session.armed == nil
          return .key(.returnKey, [])
        }
      }
      #expect(waited && run.session.armed == nil)
      #expect(run.presses == 1 && run.bench.wire.sent.count == 2, "the hotkey and nothing else")
    }
  }
}
