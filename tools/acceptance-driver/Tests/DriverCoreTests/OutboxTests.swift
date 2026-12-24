import AcceptanceChecks
import AppKit
import ApplicationServices
@testable import DriverCore
import Testing

/// Notes what would have been sent. Nothing is.
@MainActor
final class FakeWire: Wire {
  enum Sent: Equatable {
    case event(CGEventType, Outbox.Destination), pause, action(String), set(String, Bool), open(String, [String: String])
  }
  var sent: [Sent] = []
  /// What an action reports.
  var answers = true
  var events: [CGEvent] = []
  /// What the Mac does when an event arrives.
  var arrived: (CGEvent, Outbox.Destination) -> Void = { _, _ in }
  func post(_ event: CGEvent, to destination: Outbox.Destination) { sent.append(.event(event.type, destination)); events.append(event); arrived(event, destination) }
  func pause(_ seconds: Double) { sent.append(.pause) }
  func perform(_ action: String, on element: AXUIElement) -> Bool { sent.append(.action(action)); return answers }
  func set(_ attribute: String, of element: AXUIElement, to on: Bool) -> Bool { sent.append(.set(attribute, on)); return true }
  func open(_ app: String, environment: [String: String]) { sent.append(.open(app, environment)) }
}

/// A private pasteboard on which something can happen right after a write.
@MainActor
final class TestBoard: Clipboard {
  let board = NSPasteboard.withUniqueName()
  var afterWrite: () -> Void = {}
  var changeCount: Int { board.changeCount }
  var pasteboardItems: [NSPasteboardItem]? { board.pasteboardItems }
  @discardableResult func clearContents() -> Int { board.clearContents() }
  func writeObjects(_ objects: [any NSPasteboardWriting]) -> Bool { defer { afterWrite() }; return board.writeObjects(objects) }
  func string(forType type: NSPasteboard.PasteboardType) -> String? { board.string(forType: type) }
}

/// A made-up Mac around an `Outbox`, with a private pasteboard. Everything a test can change is a property.
@MainActor
final class Bench {
  let wire = FakeWire()
  let board = TestBoard()
  var running: Set<String> = []
  var others: [pid_t: String] = [:]
  /// Other apps by bundle ID.
  var bundles: [pid_t: String] = [:]
  /// False once the test copy has quit.
  var copyRuns = true
  /// Ctrl-C.
  var interrupted = false
  var files: [String]
  var settings: [String: Any]? = ["ignoreAllAppsExceptListed": true, "ignoredApps": [TestCopy.clipSource], "historyLimit": 5_000]
  /// What the copy saved as its hotkey, as KeyboardShortcuts writes it; nil: nothing.
  var hotkey: Any?
  /// Settings that were written: app, key, value.
  private(set) var putBack: [[String]] = []
  /// Whose window is under each point.
  var windowOwner: (CGPoint) -> pid_t? = { _ in TestCopyFactsTests.copy }
  /// The file each other app's window shows, by process.
  var documents: [pid_t: String] = [:]
  /// Runs during every proof, for something that happens while the driver is looking.
  var duringProof: () -> Void = {}
  var proofs = 0
  let place: TestCopy.Place
  private(set) var outbox: Outbox!

  init(place: TestCopy.Place = TestCopyFactsTests.place) throws {
    self.place = place
    files = [place.store]
    let copy = try TestCopy.confirm(TestCopyFactsTests.copy, place: place, in: system)
    proofs = 0
    // Only the test copy's own settings are answered; any other key or app has none.
    let saved = CopyPreferences(copy: { [unowned self] key, app in
      guard app as String == "com.sunnybagal.orbit.testcopy" else { return nil }
      if key as String == "KeyboardShortcuts_OrbitOpenHistory" { return hotkey as CFPropertyList? }
      guard key as String == "OrbitSettings", let settings else { return nil }
      return (try? PropertyListSerialization.data(fromPropertyList: settings, format: .binary, options: 0)) as CFData?
    }, set: { [unowned self] in putBack.append([$2 as String, $0 as String, $1.map { "\($0)" } ?? "removed"]) }, synchronize: { _ in true })
    outbox = Outbox(copy, preferences: saved, board: board, system: system, wire: wire, interrupted: { [unowned self] in interrupted })
  }

  private var system: TestCopy.System {
    let pid = TestCopyFactsTests.copy, place = place
    return TestCopy.System(bundle: { [unowned self] in proofs += 1; duringProof(); return $0 == pid ? (TestCopy.bundleID, place.app) : (bundles[$0], nil) },
                           executable: { [unowned self] in $0 == pid ? place.executable : others[$0] },
                           openFiles: { [unowned self] in $0 == pid ? files.map { TestCopy.OpenFile(path: $0, links: 1) } : nil },
                           runs: { [unowned self] in running.contains($0) }, processes: { [unowned self] in (copyRuns ? [pid] : []) + others.keys },
                           windowOwner: { [unowned self] in windowOwner($0) },
                           document: { [unowned self] in documents[Bench.owner(of: $0)] })
  }

  static func owner(of element: AXUIElement) -> pid_t {
    var pid: pid_t = 0
    return AXUIElementGetPid(element, &pid) == .success ? pid : 0
  }

  /// What must stop everything: each makes the target unproven, and is undone again.
  func blocked(_ body: (String) throws -> Void) rethrows {
    running = ["org.p0deje.Maccy"]; try body("Maccy")
    running = [TestCopy.realBundleID]; try body("the real Orbit")
    running = []; others = [77: "/Applications/Orbit.app/Contents/MacOS/Orbit"]; try body("another Orbit")
    others = [:]; files.append("/Users/someone/Library/Application Support/Orbit/orbit.sqlite"); try body("the real store")
    files.removeLast(); outbox.follow(99); try body("another process")
    outbox.follow(TestCopyFactsTests.copy)
  }

  /// Someone else copies something. Made up, on the private pasteboard. `marker` is the item ID an Orbit's own write names.
  func otherCopy(marker: String? = nil) {
    let item = NSPasteboardItem()
    item.setString("someone else's", forType: .string)
    if let marker { item.setString(marker, forType: NSPasteboard.PasteboardType(PasteboardShape.marker)) }
    board.board.clearContents()
    board.board.writeObjects([item])
  }
  func clip() -> NSPasteboardItem {
    let item = NSPasteboardItem()
    item.setString("a test clip", forType: .string)
    return item
  }
}

struct EmptyStore: ClipStoreReads {
  func newestCopyTime() throws -> Double? { 1 }
  func pinnedIDs(panel: String) throws -> [String] { [] }
  func unpinnedIDs(panel: String) throws -> [String] { [] }
  func quickSlotIDs() throws -> [String] { [] }
  func itemCount(panel: String) throws -> Int { 0 }
  func capturedIDs(after time: Double) throws -> [String] { [] }
  func markedItems(_ key: String) throws -> Int { 0 }
}

@MainActor
@Suite("Send or refuse")
struct OutboxTests {
  typealias Sent = FakeWire.Sent
  static let copy = TestCopyFactsTests.copy
  static let element = AXUIElementCreateApplication(copy)
  static let point = CGPoint(x: 10, y: 20)

  /// Every way out but the pasteboard, with exactly what it sends when it's allowed.
  static let ways: [(name: String, send: (Outbox) throws -> Void, sent: [Sent])] = [
    ("key to a process", { try $0.key(36, to: copy) }, [.event(.keyDown, .process(copy)), .event(.keyUp, .process(copy))]),
    ("hotkey", { try $0.pressHotkey(while: { true }) }, [.event(.keyDown, .session), .event(.keyUp, .session)]),
    ("character to a process", { try $0.character("a", virtualKey: 0, to: copy) }, [.event(.keyDown, .process(copy)), .event(.keyUp, .process(copy))]),
    ("scratch letter", { try $0.typeLetter("a", while: { true }) }, [.event(.keyDown, .session), .event(.keyUp, .session)]),
    ("aim", { try $0.aim(at: point) }, [.event(.mouseMoved, .hid), .pause]),
    ("click", { try $0.click(at: point, movement: .zero, flags: []) }, [.event(.leftMouseDown, .hid), .pause, .event(.leftMouseUp, .hid)]),
    ("click that moves", { try $0.click(at: point, movement: CGVector(dx: 3, dy: 0), flags: []) },
     [.event(.leftMouseDown, .hid), .pause, .event(.leftMouseDragged, .hid), .pause, .event(.leftMouseUp, .hid)]),
    ("right-click", { try $0.rightClick(at: point) }, [.event(.rightMouseDown, .hid), .pause, .event(.rightMouseUp, .hid)]),
    ("pointer move", { $0.movePointer(to: point) }, [.event(.mouseMoved, .hid)]),
    ("menu press", { _ = $0.press(element) }, [.action(kAXPressAction)]),
    ("status menu", { try $0.openMenu(of: element) }, [.action(kAXPressAction)]),
    ("menu cancel", { $0.cancel(element) }, [.action(kAXCancelAction)]),
    ("focus", { _ = $0.set(kAXFocusedAttribute, of: element, to: true) }, [.set(kAXFocusedAttribute, true)]),
  ]

  @Test("Allowed, each way sends exactly its events, the press first, after one proof")
  func sends() throws {
    for way in Self.ways {
      let bench = try Bench()
      try way.send(bench.outbox)
      #expect(bench.wire.sent == way.sent, "\(way.name)")
      #expect(bench.proofs == 1, "\(way.name)")
    }
  }

  @Test("w3 to w6: refused, no way sends anything, whatever the reason")
  func refuses() throws {
    for way in Self.ways {
      let bench = try Bench()
      bench.blocked { why in
        try? way.send(bench.outbox)
        #expect(bench.wire.sent.isEmpty, "\(way.name), \(why)")
      }
    }
  }

  @Test("A refused key, character or click says so; a refused press reports that it didn't happen")
  func refusalsAreReported() throws {
    let bench = try Bench()
    bench.blocked { why in
      for way in Self.ways.prefix(8) { #expect(throws: HarnessError.self, "\(way.name), \(why)") { try way.send(bench.outbox) } }
      #expect(!bench.outbox.press(Self.element) && !bench.outbox.set(kAXFocusedAttribute, of: Self.element, to: true), "\(why)")
    }
  }

  @Test("w1, w2: asked again for every event, also after many that were allowed")
  func everyTime() throws {
    let bench = try Bench()
    try bench.outbox.begin(EmptyStore())
    try bench.outbox.write(bench.clip())
    for round in 1...5 {
      for way in Self.ways { try way.send(bench.outbox) }
      bench.wire.sent = []
      bench.blocked { why in
        for way in Self.ways { try? way.send(bench.outbox) }
        #expect(throws: HarnessError.self) { try bench.outbox.write(bench.clip()) }
        #expect(bench.wire.sent.isEmpty, "round \(round), \(why)")
      }
    }
  }

  @Test("w1: it holds nothing that could switch the proof off. A new property has to be looked at here")
  func noSwitch() throws {
    #expect(Mirror(reflecting: try Bench().outbox!).children.compactMap(\.label) == [
      "target", "place", "ledger", "created", "outsideCopy", "ended", "historyLimit", "sentToNextSpace", "preferences", "board", "system", "wire", "interrupted",
    ])
    // Nor is there a switch for all of them, and the proof is this and no more.
    let outbox = try #require(try PrivacyTests.sources("DriverCore").first { $0.name == "Outbox.swift" }?.text)
    #expect(!outbox.contains("static var"))
    #expect(outbox.contains("""
        public func prove() throws {
          if let reason = TestCopy.refusal(TestCopy.facts(of: target, in: system), place: place) { throw HarnessError(reason) }
        }
      """))
    // Nor does it, or the proof, ask how the driver was started.
    for (name, text) in try PrivacyTests.sources("DriverCore") where ["Outbox.swift", "TestCopy.swift"].contains(name) {
      for input in ["CommandLine", "ProcessInfo", "getenv", "UserDefaults", "Options"] { #expect(!text.contains(input), "\(input) in \(name)") }
    }
  }

  @Test("The keys and flags that are asked for are the ones sent")
  func contents() throws {
    let bench = try Bench()
    try bench.outbox.key(35, flags: .maskCommand, to: Self.copy)
    try bench.outbox.click(at: Self.point, movement: CGVector(dx: 3, dy: 0), flags: .maskShift)
    let events = bench.wire.events
    #expect(events.prefix(2).allSatisfy { $0.getIntegerValueField(.keyboardEventKeycode) == 35 && $0.flags.contains(.maskCommand) })
    #expect(events.dropFirst(2).allSatisfy { $0.getIntegerValueField(.mouseEventClickState) == 1 && $0.flags.contains(.maskShift) })
    #expect(events[2].location == Self.point && events[4].location == CGPoint(x: 13, y: 20))
  }

  // MARK: The pasteboard

  private func text(_ bench: Bench) -> String? { bench.board.string(forType: .string) }

  @Test("A write replaces the run's own clip and names the driver as its source")
  func writes() throws {
    let bench = try Bench()
    bench.otherCopy()
    try bench.outbox.begin(EmptyStore())
    #expect(bench.outbox.historyLimit == 5_000)
    for _ in 0..<3 { try bench.outbox.write(bench.clip()) }
    #expect(text(bench) == "a test clip" && bench.outbox.pasteboardIsOurs() && !bench.outbox.outsideCopy)
    let source = NSPasteboard.PasteboardType(CopyMarking.sourceType)
    #expect(bench.board.string(forType: source) == TestCopy.clipSource)
    let named = bench.clip()
    named.setString("com.example.ignored", forType: source)
    try bench.outbox.write(named)
    #expect(bench.board.string(forType: source) == "com.example.ignored", "A023's own source stays")
  }

  @Test("Something copied since the last write is never overwritten: the run ends and the copy stays")
  func outsideCopyStays() throws {
    let bench = try Bench()
    try bench.outbox.begin(EmptyStore())
    try bench.outbox.write(bench.clip())
    bench.otherCopy()
    let change = bench.board.changeCount
    for _ in 0..<2 { #expect(throws: HarnessError(ClipGuard.outsideCopy)) { try bench.outbox.write(bench.clip()) } }
    #expect(bench.outbox.outsideCopy)
    bench.outbox.clearOwnClip()
    #expect(text(bench) == "someone else's" && bench.board.changeCount == change)
  }

  @Test("Something copied right after a write isn't taken for the run's own")
  func copiedAfterWrite() throws {
    let bench = try Bench()
    try bench.outbox.begin(EmptyStore())
    bench.board.afterWrite = { bench.board.afterWrite = {}; bench.otherCopy() }
    try bench.outbox.write(bench.clip())
    #expect(!bench.outbox.pasteboardIsOurs())
    #expect(throws: HarnessError.self) { try bench.outbox.write(bench.clip()) }
    bench.outbox.clearOwnClip()
    #expect(text(bench) == "someone else's")
  }

  @Test("Also when it is copied before the first write, or while the driver is proving its target")
  func copiedMeanwhile() throws {
    let early = try Bench()
    try early.outbox.begin(EmptyStore())
    early.otherCopy()
    #expect(throws: HarnessError.self) { try early.outbox.write(early.clip()) }
    #expect(text(early) == "someone else's")

    let during = try Bench()
    try during.outbox.begin(EmptyStore())
    try during.outbox.write(during.clip())
    during.duringProof = { during.duringProof = {}; during.otherCopy() }
    #expect(throws: HarnessError.self) { try during.outbox.write(during.clip()) }
    #expect(text(during) == "someone else's" && during.outbox.outsideCopy)
  }

  @Test("Once another copy was seen nothing is written, even if the pasteboard is the run's again")
  func staysEnded() throws {
    let bench = try Bench()
    try bench.outbox.begin(EmptyStore())
    bench.outbox.noteOutsideCopy()
    let change = bench.board.changeCount
    #expect(throws: HarnessError.self) { try bench.outbox.write(bench.clip()) }
    #expect(bench.board.changeCount == change)
  }

  @Test("Orbit's own write of one of the run's items is the run's; any other marked one is not")
  func orbitsWrite() throws {
    let bench = try Bench()
    try bench.outbox.begin(EmptyStore())
    try bench.outbox.write(bench.clip())
    bench.outbox.created = ["mine"]
    bench.otherCopy(marker: "real")
    #expect(throws: HarnessError.self) { try bench.outbox.write(bench.clip()) }
    let own = try Bench()
    try own.outbox.begin(EmptyStore())
    own.outbox.created = ["mine"]
    own.otherCopy(marker: "mine")
    try own.outbox.write(own.clip())
    #expect(text(own) == "a test clip")
  }

  @Test("w8: nothing is written, and no run begins, while the copy would store other apps' copies or the target isn't proven")
  func closedCopyOnly() throws {
    let bench = try Bench()
    try bench.outbox.begin(EmptyStore())
    let change = bench.board.changeCount
    let good = bench.settings
    for open in [nil, ["ignoreAllAppsExceptListed": false, "ignoredApps": [TestCopy.clipSource]],
                 ["ignoreAllAppsExceptListed": true, "ignoredApps": [TestCopy.clipSource, "com.apple.TextEdit"]]] as [[String: Any]?] {
      bench.settings = open
      #expect(throws: HarnessError.self) { try bench.outbox.write(bench.clip()) }
      #expect(throws: HarnessError.self) { try bench.outbox.proveClosed() }
      #expect(throws: HarnessError.self) { try bench.outbox.begin(EmptyStore()) }
    }
    bench.settings = good
    bench.blocked { why in #expect(throws: HarnessError.self, "\(why)") { try bench.outbox.write(bench.clip()) } }
    #expect(bench.board.changeCount == change && !bench.outbox.outsideCopy)
  }

  @Test("w9: at the end the pasteboard is emptied only when it holds a clip of the run")
  func clearing() throws {
    let bench = try Bench()
    bench.otherCopy()
    try bench.outbox.begin(EmptyStore())
    bench.outbox.clearOwnClip()
    #expect(text(bench) == "someone else's", "the run wrote nothing")
    try bench.outbox.write(bench.clip())
    bench.outbox.clearOwnClip()
    #expect(text(bench) == nil)
    bench.otherCopy()
    bench.outbox.clearOwnClip()
    #expect(text(bench) == "someone else's")
  }

  // MARK: The start and the relaunch

  @Test("w7: a run starts only from a confirmed copy, and every reason to refuse ends the start")
  func start() throws {
    let place = TestCopyFactsTests.place
    #expect(try TestCopy.confirm(TestCopyFactsTests.copy, place: place, in: TestCopyFactsTests.mac()).pid == TestCopyFactsTests.copy)
    for (pid, mac) in [(4242, TestCopyFactsTests.mac(running: ["org.p0deje.Maccy"])), (4242, TestCopyFactsTests.mac(running: [TestCopy.realBundleID])),
                       (4242, TestCopyFactsTests.mac(files: [])), (99, TestCopyFactsTests.mac())] as [(pid_t, TestCopy.System)] {
      #expect(throws: HarnessError.self) { try TestCopy.confirm(pid, place: place, in: mac) }
    }
  }

  /// A made-up copy on disk: only an Info.plist and an empty file.
  private func bundle(_ id: String) throws -> TestCopy.Place {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("t318-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    let place = TestCopy.Place(userHome: home)
    try FileManager.default.createDirectory(atPath: place.app + "/Contents/MacOS", withIntermediateDirectories: true)
    try Data().write(to: URL(fileURLWithPath: place.executable))
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .xml, options: 0)
      .write(to: URL(fileURLWithPath: place.app + "/Contents/Info.plist"))
    return place
  }

  @Test("w11: the copy is opened again only when nothing else runs and what is on disk is the copy")
  func reopen() throws {
    let bench = try Bench(place: bundle(TestCopy.bundleID))
    #expect(throws: HarnessError.self, "the copy itself still runs") { try bench.outbox.reopen() }
    bench.copyRuns = false
    bench.running = ["org.p0deje.Maccy"]
    #expect(throws: HarnessError.self) { try bench.outbox.reopen() }
    bench.running = [TestCopy.realBundleID]
    #expect(throws: HarnessError.self) { try bench.outbox.reopen() }
    bench.running = []
    bench.others = [77: "/Applications/Orbit.app/Contents/MacOS/Orbit"]
    #expect(throws: HarnessError.self) { try bench.outbox.reopen() }
    bench.others = [:]
    #expect(bench.wire.sent.isEmpty)
    try bench.outbox.reopen()
    #expect(bench.wire.sent == [.open(bench.place.app, ["CFFIXED_USER_HOME": bench.place.home])])
  }

  @Test("An app with another ID, no Info.plist, or a link in its place is not opened")
  func swappedApp() throws {
    let refusal = HarnessError("refused: the app in the test copy's place is not the test copy")
    let real = try Bench(place: bundle(TestCopy.realBundleID)), empty = try Bench(), linked = try Bench(place: bundle(TestCopy.bundleID))
    try FileManager.default.moveItem(atPath: linked.place.app, toPath: linked.place.app + ".moved")
    try FileManager.default.createSymbolicLink(atPath: linked.place.app, withDestinationPath: linked.place.app + ".moved")
    // The program or the Info.plist inside may not be a link either.
    var inside: [Bench] = []
    for part in ["/Contents/MacOS/Orbit", "/Contents/Info.plist"] {
      let bench = try Bench(place: bundle(TestCopy.bundleID)), path = bench.place.app + part
      try FileManager.default.moveItem(atPath: path, toPath: path + ".moved")
      try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: path + ".moved")
      inside.append(bench)
    }
    for bench in [real, empty, linked] + inside {
      bench.copyRuns = false
      #expect(throws: refusal) { try bench.outbox.reopen() }
      #expect(bench.wire.sent.isEmpty)
    }
  }
}
