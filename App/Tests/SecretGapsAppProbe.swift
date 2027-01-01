import AppKit
import ClipCore
import ClipCoreTestSupport
import SQLite3
import os
@_silgen_name("orbit_guard_complete") private func childDone()

/// Seven orders in which a secret copy could slip through, or an ordinary one get lost, each one forced:
/// 1. The rest of a half saved copy couldn't be read or saved, and then the copy is marked as secret.
/// 2. A copy is marked while the reader still waits for the app before it, and the next copy comes at once.
/// 3. Another copy comes while a drop is being listed.
/// 4. The last check whether another copy came fails, though none did.
/// 5. The store refuses the rest of a half saved copy, and then something comes that a rule can judge.
/// 6. The rest is listed with its mark, and the next copy comes before it is read.
/// 7. As 5, but what a rule can judge was named with the rest, and is given only after the refusal.
/// Synthetic content, private pasteboards, own stores and defaults.
@main @MainActor
enum SecretGapsAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String) {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name) | \(seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

  static let createWorks = PasteboardData.create, countWorks = PasteboardData.countItems
  static func mend() { (PasteboardData.create, PasteboardData.countItems) = (createWorks, countWorks) }

  final class Counter: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: 0)
    func add() { state.withLock { $0 += 1 } }
    var value: Int { state.withLock { $0 } }
  }
  /// Gives its text when it is asked, and counts that.
  final class Owner: NSObject, NSPasteboardItemDataProvider, Sendable {
    let text: String, asked = Counter()
    init(_ text: String) { self.text = "synthetic " + text }
    func pasteboard(_ board: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
      asked.add()
      item.setData(Data(text.utf8), forType: type)
    }
    @MainActor func copy(to board: NSPasteboard, marked: Bool) {
      let item = NSPasteboardItem()
      item.setDataProvider(self, forTypes: [.string])
      if marked { item.setData(Data(), forType: .init(PasteboardTypes.concealed)) }
      board.clearContents(); board.writeObjects([item])
    }
  }

  @MainActor final class Rig {
    struct Full: Error {}
    let suite = "orbit-secret-gaps-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), folder: URL, store: ClipStore, capture: CaptureService
    let isFull = OSAllocatedUnfairLock(initialState: false)
    var told = 0
    init(_ edit: (inout Settings) -> Void = { _ in }) throws {
      defaults = UserDefaults(suiteName: suite)!
      folder = try makeTemporaryStoreDirectory("secret-gaps")
      store = try ClipStore(directory: folder)
      try store.update(settings: edit)
      let isFull = isFull
      capture = CaptureService(store: store, captureCurrentOnStart: false, defaults: defaults, pasteboard: board,
                               beforeIngest: { if isFull.withLock({ $0 }) { throw Full() } })
      capture.onSaveFailed = { [weak self] _ in self?.told += 1 }
      capture.start()
    }
    /// The database itself refuses what a copy needs, so the rules have judged the copy before.
    func refuseWrites() throws { try run("CREATE TRIGGER refuse BEFORE INSERT ON representation BEGIN SELECT RAISE(ABORT, 'refused'); END") }
    func acceptWrites() throws { try run("DROP TRIGGER IF EXISTS refuse"); isFull.withLock { $0 = false } }
    private func run(_ sql: String) throws {
      var db: OpaquePointer?
      defer { sqlite3_close(db) }
      guard sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK, sqlite3_busy_timeout(db, 5_000) == SQLITE_OK,
            sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure(what: "sql") }
    }
    func put(_ data: Data, _ type: String) { board.setData(data, forType: .init(type)) }
    func mark() { put(Data(), PasteboardTypes.concealed) }
    func copy(_ text: String) { board.clearContents(); board.setString("synthetic " + text, forType: .string) }
    func look() async { capture.captureNow(); await settle() }
    func settle() async { await capture.drain(); await pause(20); await capture.drain() }
    func titles() throws -> [String] { try store.page(.text, limit: 90).items.map(\.title) }
    func has(_ id: ItemID) throws -> Bool { try store.page(.text, limit: 90).items.contains { $0.id == id } }
    func saved() throws -> ItemID {
      guard let clip = try store.page(.text, limit: 5).items.first else { throw Failure(what: "nothing saved") }
      return clip.id
    }
    func drag(_ id: ItemID) -> DragOut? {
      DragOut(id, store: store, files: FileLinkChecker(status: { _ in .present }, deadline: 1), tell: { _ in })
    }
    /// Whether the clip was written.
    func paste(_ id: ItemID) async -> Bool {
      _ = await withCheckedContinuation { done in
        Paster.copy(id, plainText: false, store: store, pasteboard: board) { done.resume(returning: $0) }
      }
      let isWritten = board.data(forType: .init(PasteboardTypes.orbitItemID)) == Data(id.rawValue.utf8)
      await settle()
      return isWritten
    }
    func end() { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  // MARK: 1. A refused half

  enum Cause: String, CaseIterable { case reference = "its rest can’t be read", store = "its rest can’t be saved" }

  /// A text is saved. Its HTML comes, and is refused. A pause of Soltro's own tries to save it could mend it, so
  /// the fault stays until `mendAll`.
  static func refusedHalf(_ cause: Cause, _ edit: (inout Settings) -> Void = { _ in }) async throws -> (Rig, ItemID) {
    let rig = try Rig(edit)
    rig.copy("half"); await rig.look()
    let clip = try rig.saved()
    plant(cause, rig)
    rig.put(Data("<b>synthetic half</b>".utf8), PasteboardTypes.html); await rig.look()
    return (rig, clip)
  }
  static func plant(_ cause: Cause, _ rig: Rig) {
    if cause == .reference { PasteboardData.create = { _ in nil } } else { rig.isFull.withLock { $0 = true } }
  }
  static func mendAll(_ rig: Rig) { mend(); rig.isFull.withLock { $0 = false } }
  /// After the fault is gone, or before: no trace of the marked copy may stay.
  static func gone(_ rig: Rig, _ clip: ItemID, _ name: String) async throws {
    mendAll(rig)
    await rig.look()
    check(try !rig.has(clip), "\(name): and it isn’t kept", "\(try rig.titles().count) clips")
    rig.end()
  }

  static func part1() async throws {
    for cause in Cause.allCases {
      let name = "1, \(cause.rawValue)"
      do { // marked, then dragged at once
        let (rig, clip) = try await refusedHalf(cause)
        rig.mark()
        let data = rig.drag(clip)?.data(for: PasteboardTypes.plainText)
        check(data == nil, "\(name), then marked: a drag gives nothing", "given \(data != nil)")
        await rig.settle()
        try await gone(rig, clip, "\(name), a drag")
      }
      do { // marked while the drag is under way
        let (rig, clip) = try await refusedHalf(cause)
        let out = rig.drag(clip)
        rig.mark()
        let data = out?.data(for: PasteboardTypes.plainText)
        check(data == nil, "\(name), marked during a drag: it gives nothing", "drag \(out != nil), given \(data != nil)")
        await rig.settle()
        try await gone(rig, clip, "\(name), during a drag")
      }
      do { // marked, then Paste twice
        let (rig, clip) = try await refusedHalf(cause)
        let before = cause == .store ? await rig.paste(clip) : false // it holds up only the first press
        rig.mark()
        let first = await rig.paste(clip), second = await rig.paste(clip)
        check(!before && !first && !second, "\(name), then marked: Paste twice writes nothing", "written \([before, first, second])")
        try await gone(rig, clip, "\(name), Paste")
      }
      // Soltro is paused, which ends its tries. A timed look later than 100 ms after the copy is the last one, as for
      // every copy: a mark after that is seen when the clip is about to leave.
      for wait in [0, 130] {
        let (rig, clip) = try await refusedHalf(cause)
        try rig.store.update { $0.paused = true }
        await pause(wait); await rig.look()
        rig.mark(); await rig.look()
        let isKept = try rig.has(clip), data = rig.drag(clip)?.data(for: PasteboardTypes.plainText)
        check(data == nil, "\(name), paused, marked after \(wait) ms: a drag gives nothing", "given \(data != nil), still there before it \(isKept)")
        await rig.settle()
        try await gone(rig, clip, "\(name), paused, marked after \(wait) ms")
      }
      do {
        let (rig, clip) = try await refusedHalf(cause)
        mendAll(rig)
        if cause == .store { await pause(1_100) } // the pause that a refused copy gets
        await rig.look()
        let types = try rig.store.summary(clip).representationTypes
        let data = rig.drag(clip)?.data(for: PasteboardTypes.plainText)
        let isWritten = await rig.paste(clip)
        check(types.contains(PasteboardTypes.html) && data != nil && isWritten, "control \(name), not marked: complete later, dragged and pasted",
              "\(types.count) types, dragged \(data != nil), written \(isWritten)")
        rig.end()
      }
    }
    do { // one look has to do, as the next copy can come right after it
      let (rig, clip) = try await refusedHalf(.reference)
      rig.mark(); await rig.look()
      check(try !rig.has(clip), "1, its rest can’t be read, then marked: gone after one look, though it still can’t be read", "\(try rig.titles().count) clips")
      mendAll(rig); rig.end()
    }
    try await unreadText()
  }

  /// The half named a text that came later and can't be read. A rule could match it.
  static func unreadText() async throws {
    for text in ["secret-12", "harmless"] {
      let rig = try Rig { $0.regexRules = ["secret-[0-9]+"] }
      rig.board.declareTypes([.string, .html], owner: nil)
      rig.put(Data("<b>synthetic</b>".utf8), PasteboardTypes.html); await rig.look()
      let clip = try rig.saved()
      plant(.reference, rig)
      rig.board.setString("synthetic " + text, forType: .string)
      await pause(130); await rig.look()
      let isSecret = text != "harmless"
      if isSecret {
        let data = rig.drag(clip)?.data(for: PasteboardTypes.html)
        await rig.settle()
        let first = await rig.paste(clip), second = await rig.paste(clip)
        check(data == nil && !first && !second, "1, a late text can’t be read, and a rule could match it: nothing leaves", "dragged \(data != nil), written \([first, second])")
      }
      mendAll(rig); await rig.look()
      let isKept = try rig.has(clip)
      if isSecret { check(!isKept, "1, a rule matches it once it is read: not kept", "kept \(isKept)") }
      else {
        let data = rig.drag(clip)?.data(for: PasteboardTypes.html), isWritten = await rig.paste(clip)
        check(isKept && data != nil && isWritten, "control 1, no rule matches it: kept, dragged and pasted", "kept \(isKept), dragged \(data != nil), written \(isWritten)")
      }
      rig.end()
    }
  }

  // MARK: 2. A mark while the reader waits

  /// Another app. It names a text and gives it once it is told to. `marks`: just before that it marks its copy.
  final class Holder: NSObject, NSPasteboardItemDataProvider {
    let board: NSPasteboard, marks: Bool, go = DispatchSemaphore(value: 0)
    init(_ board: NSPasteboard, marks: Bool) { (self.board, self.marks) = (board, marks) }
    func pasteboard(_ board: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
      print("ASKED")
      go.wait(); go.signal()
      if marks { print(self.board.setData(Data(), forType: .init(PasteboardTypes.concealed)) ? "MARKED" : "REFUSED") }
      item.setData(Data("synthetic held".utf8), forType: type)
    }
  }
  static func child(_ line: String) {
    let words = line.split(separator: " ").map(String.init), board = NSPasteboard(name: .init(words[0]))
    let holder = Holder(board, marks: words[1] == "marks"), item = NSPasteboardItem(), go = holder.go
    item.setDataProvider(holder, forTypes: [.string])
    board.clearContents(); board.writeObjects([item])
    print("COPIED")
    Thread.detachNewThread { _ = readLine(); go.signal(); _ = readLine(); childDone(); _exit(0) }
    withExtendedLifetime(holder) { while true { CFRunLoopRun() } }
  }
  @MainActor final class OtherApp {
    private let process = Process(), into = Pipe(), out = Pipe()
    private(set) var text = ""
    init(_ board: NSPasteboard, marks: Bool = false) throws {
      process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
      process.environment = ProcessInfo.processInfo.environment.merging(["SECRET_GAPS_CHILD": "\(board.name.rawValue) \(marks ? "marks" : "plain")"]) { $1 }
      (process.standardInput, process.standardOutput) = (into, out)
      try process.run()
    }
    func says(_ word: String) async throws {
      let handle = out.fileHandleForReading
      while !text.contains(word) {
        let data = await Task.detached { handle.availableData }.value
        if data.isEmpty { throw Failure(what: "the other app ended before \(word)") }
        text += String(decoding: data, as: UTF8.self)
      }
    }
    func give() { into.fileHandleForWriting.write(Data("go\n".utf8)) }
    func end() async { try? into.fileHandleForWriting.close(); while process.isRunning { await pause(10) } }
  }

  static func part2() async throws {
    for isMarked in [false, true] { // the reader waits for the app before
      let rig = try Rig(), app = try OtherApp(rig.board), owner = Owner("queued")
      try await app.says("COPIED")
      rig.capture.captureNow()
      try await app.says("ASKED")
      owner.copy(to: rig.board, marked: false)
      rig.capture.captureNow() // its poll, while the reader waits
      await pause(30)
      if isMarked { rig.mark() }
      app.give()
      await rig.capture.drain()
      let asked = owner.asked.value
      rig.copy("next"); await rig.look()
      let titles = try rig.titles(), isKept = titles.contains("synthetic queued"), hasNext = titles.contains("synthetic next")
      if isMarked {
        check(!isKept && hasNext, "2: marked while the reader waited, then the next copy came: not kept", "kept \(isKept), next \(hasNext)")
        check(asked == 0, "2: and its app isn’t asked for it", "asked \(asked) times")
      } else { check(isKept && hasNext && asked > 0, "control 2: not marked: both are kept", "kept \(isKept), next \(hasNext), asked \(asked)") }
      await app.end(); rig.end()
    }
    for isMarked in [false, true] { // it is marked while it is being read
      let rig = try Rig(), app = try OtherApp(rig.board, marks: isMarked)
      try await app.says("COPIED")
      rig.capture.captureNow()
      try await app.says("ASKED")
      app.give()
      if isMarked { try await app.says("MARKED") }
      await rig.capture.drain()
      rig.copy("next"); await rig.look()
      let titles = try rig.titles(), isKept = titles.contains("synthetic held"), hasNext = titles.contains("synthetic next")
      if isMarked { check(!isKept && hasNext, "2: marked while it was read, then the next copy came: not kept", "kept \(isKept), next \(hasNext)") }
      else { check(isKept && hasNext, "control 2: read slowly, not marked: both are kept", "kept \(isKept), next \(hasNext)") }
      await app.end(); rig.end()
    }
  }

  // MARK: 3. A drop of two copies

  static func part3() async throws {
    let geometry = NotchGeometry(screenFrame: CGRect(x: -30_000, y: -30_000, width: 1_512, height: 982), menuBarHeight: 37, notchWidth: 200)
    for isReplaced in [false, true] {
      let rig = try Rig(), owner = Owner("newer")
      rig.capture.stop()
      _ = LivePasteboardSnapshot(rig.board) // what the first use sets up
      let drops = DropToNotchController(
        store: rig.store, dragChangeCount: { 1 }, dragAdvertisedTypes: { [PasteboardTypes.plainText] },
        screenForPoint: { _ in DropToNotchController.ScreenTarget(geometry: geometry, hasPhysicalNotch: true) },
        isMouseButtonDown: { true }, watchdogInterval: 0)
      rig.copy("dropped")
      var isDone = false
      let replace = { if isReplaced, !isDone { isDone = true; owner.copy(to: rig.board, marked: true) } }
      // Between the list and the reference to it.
      PasteboardData.create = { name in replace(); return createWorks(name) }
      let dropped = LivePasteboardSnapshot(rig.board)
      mend()
      let wasBetween = isDone
      replace() // main lists and refers in one, so there it can only come after
      _ = drops.handleDrop(snapshot: dropped)
      await drops.drainForQuit()
      await pause(20)
      let titles = try rig.titles()
      if isReplaced {
        check(owner.asked.value == 0, "3: a secret copy comes while a drop is listed: its app isn’t asked for it", "asked \(owner.asked.value) times, between \(wasBetween)")
        check(titles.isEmpty, "3: and nothing is saved", "\(titles.count) clips")
      } else { check(titles == ["synthetic dropped"], "control 3: the drop is saved", "\(titles.count) clips") }
      drops.stopForQuit(); rig.end()
    }
  }

  // MARK: 4. The last check fails

  static func part4() async throws {
    let picture = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { NSColor.red.setFill(); $0.fill(); return true }.tiffRepresentation!
    for isPicture in [false, true] {
      let rig = try Rig(), asked = Counter(), name = isPicture ? "a picture" : "a text"
      func count() throws -> Int { try rig.store.page(isPicture ? .images : .text, limit: 9).items.count }
      PasteboardData.countItems = { _ in asked.add(); return OSStatus(coreFoundationUnknownErr) }
      if isPicture { rig.board.clearContents(); rig.put(picture, PasteboardTypes.tiff) } else { rig.copy("current") }
      await rig.look()
      let early = try count()
      mend()
      await rig.look()
      check(try count() == 1 && rig.told == 0, "4: the last check failed for \(name) that is still there: the next look saves it",
            "\(early), then \(try count()) clips, told \(rig.told), check asked \(asked.value) times")
      // Another copy did come: that one counts, and the old one isn't saved in its place.
      rig.copy("later"); await rig.look()
      check(try rig.titles().contains("synthetic later"), "control 4: the next copy is saved", "\(try rig.titles().count) texts")
      rig.end()
    }
    // It doesn't get better: the user hears of it once.
    let rig = try Rig(), asked = Counter()
    PasteboardData.countItems = { _ in asked.add(); return OSStatus(coreFoundationUnknownErr) }
    rig.copy("lost")
    for _ in 0..<6 { await rig.look() }
    mend()
    check(asked.value == 0 || rig.told == 1, "4: it fails again and again: told once", "told \(rig.told), check asked \(asked.value) times")
    rig.end()
  }

  // MARK: 5. Something to judge after the store's refusal

  static let vault = "org.example.vault"
  enum Late: String, CaseIterable {
    case app = "the name of an ignored app", text = "a text that a rule matches"
    case otherApp = "the name of another app", otherText = "a text that no rule matches", type = "a type that no rule asks for"
    var isSecret: Bool { self == .app || self == .text }
    @MainActor func add(to rig: Rig) {
      switch self {
      case .app: rig.put(Data(SecretGapsAppProbe.vault.utf8), PasteboardTypes.source)
      case .otherApp: rig.put(Data("org.example.editor".utf8), PasteboardTypes.source)
      case .text: rig.put(Data("synthetic secret-12".utf8), PasteboardTypes.plainText)
      case .otherText: rig.put(Data("synthetic harmless".utf8), PasteboardTypes.plainText)
      case .type: rig.put(Data("synthetic".utf8), "org.example.synthetic-type")
      }
    }
  }
  /// The store refuses the rest as a full disk does, after the rules have judged it, or before they could.
  enum Refusal: String, CaseIterable { case judged = "refused after the rules", unjudged = "refused before the rules" }

  /// An HTML is saved. The rest comes, and the store refuses it. `isRich`: the rest is an RTF, and macOS lists a plain
  /// text of its own with it, so a late text would be nothing new there.
  /// `named`: a type that its app lists with the rest and doesn't give yet.
  static func refusedRest(_ refusal: Refusal, isRich: Bool = false, named: String? = nil) async throws -> (Rig, ItemID) {
    let rig = try Rig { $0.regexRules = ["secret-[0-9]+"]; $0.ignoredApps = [vault] }
    rig.board.clearContents()
    rig.put(Data("<b>synthetic</b>".utf8), PasteboardTypes.html); await rig.look()
    let clip = try rig.saved()
    if refusal == .judged { try rig.refuseWrites() } else { rig.isFull.withLock { $0 = true } }
    if isRich { rig.put(Data("{\\rtf1 synthetic}".utf8), PasteboardTypes.rtf) } else { rig.put(Data("synthetic".utf8), "org.example.synthetic-rest") }
    if let named { rig.board.addTypes([.init(named)], owner: nil) }
    await rig.look()
    guard rig.told == 1 else { throw Failure(what: "the store didn't refuse the rest") }
    return (rig, clip)
  }

  static func part5() async throws {
    for refusal in Refusal.allCases {
      for late in Late.allCases where late.isSecret {
        let name = "5, \(refusal.rawValue), then \(late.rawValue)"
        func gone(_ rig: Rig, _ clip: ItemID, _ how: String) async throws {
          try rig.acceptWrites()
          let isWritten = await rig.paste(clip) // tries it again at once, however long the pauses are by now
          check(try !isWritten && !rig.has(clip), "\(name), \(how): the store works again, and it isn’t pasted or kept", "written \(isWritten), \(try rig.titles().count) clips")
          rig.end()
        }
        do {
          let (rig, clip) = try await refusedRest(refusal)
          late.add(to: rig)
          let data = rig.drag(clip)?.data(for: PasteboardTypes.html)
          check(data == nil, "\(name): a drag gives nothing", "given \(data != nil)")
          try await gone(rig, clip, "a drag")
        }
        do {
          let (rig, clip) = try await refusedRest(refusal)
          let out = rig.drag(clip)
          late.add(to: rig)
          let data = out?.data(for: PasteboardTypes.html)
          check(out != nil && data == nil, "\(name) during a drag: it gives nothing", "drag \(out != nil), given \(data != nil)")
          try await gone(rig, clip, "during a drag")
        }
        for isHeldUp in [false, true] { // the refusal holds up only the first press
          let (rig, clip) = try await refusedRest(refusal)
          let before = isHeldUp ? await rig.paste(clip) : false
          late.add(to: rig)
          let first = await rig.paste(clip), second = await rig.paste(clip)
          check(!before && !first && !second, "\(name): Paste twice writes nothing\(isHeldUp ? ", after a press before it" : "")", "written \([before, first, second])")
          try await gone(rig, clip, isHeldUp ? "three presses" : "two presses")
        }
      }
    }
    // The disk stays full, and nothing speaks against the clip.
    for late in Late.allCases where !late.isSecret {
      for isHeldUp in [false, true] {
        let (rig, clip) = try await refusedRest(.judged)
        let before = isHeldUp ? await rig.paste(clip) : false
        late.add(to: rig)
        _ = await rig.paste(clip)
        let data = rig.drag(clip)?.data(for: PasteboardTypes.html), isWritten = await rig.paste(clip)
        check(!before && data != nil && isWritten, "control 5, \(late.rawValue)\(isHeldUp ? ", after a press before it" : ""): dragged and pasted after one press, though the store still refuses",
              "dragged \(data != nil), written \(isWritten)")
        rig.end()
      }
    }
    for isRich in [false, true] { // a type that no rule asks for holds up nothing at all
      let (rig, clip) = try await refusedRest(.judged, isRich: isRich)
      Late.type.add(to: rig)
      let data = rig.drag(clip)?.data(for: PasteboardTypes.html)
      check(data != nil, "control 5, \(Late.type.rawValue)\(isRich ? ", after a text that was judged" : ""): dragged at once", "given \(data != nil)")
      rig.end()
    }
  }

  // MARK: 6. A listed mark and a slow reader

  /// The rest of a half is tried again and listed with its mark. The reader starts late, and the next copy is here by
  /// then. The reader's queue is held, so the order is forced.
  static func part6() async throws {
    for isMarked in [false, true] {
      let (rig, clip) = try await refusedHalf(.store)
      mendAll(rig)
      guard let reader = Mirror(reflecting: rig.capture).children.first(where: { $0.label == "sealQueue" })?.value as? DispatchQueue
      else { throw Failure(what: "no reader queue") }
      reader.suspend()
      if isMarked { rig.mark() }
      let isTried = rig.capture.look() == nil
      usleep(20_000) // the main thread stays here, so nobody looks meanwhile
      rig.copy("next")
      reader.resume()
      await rig.settle(); await rig.look()
      let isKept = try rig.has(clip), hasNext = try rig.titles().contains("synthetic next")
      if isMarked { check(isTried && !isKept && hasNext, "6: listed with its mark, then the next copy came before the reader: not kept", "tried \(isTried), kept \(isKept), next \(hasNext)") }
      else { check(isTried && isKept && hasNext, "control 6: not marked: both are kept", "tried \(isTried), kept \(isKept), next \(hasNext)") }
      rig.end()
    }
  }

  // MARK: 7. Named with the rest, given after the store's refusal

  static func part7() async throws {
    for late in Late.allCases where late != .type {
      let type = late == .app || late == .otherApp ? PasteboardTypes.source : PasteboardTypes.plainText
      let name = "7, \(late.rawValue), named with the rest and given after the refusal"
      for isDrag in late.isSecret ? [true, false] : [false] {
        let (rig, clip) = try await refusedRest(.judged, named: type)
        let before = LivePasteboardSnapshot.look(at: rig.board)
        late.add(to: rig)
        guard LivePasteboardSnapshot.look(at: rig.board) == before, before.types.contains(type) else { throw Failure(what: "it can be seen in the list") }
        if isDrag {
          let data = rig.drag(clip)?.data(for: PasteboardTypes.html)
          check(data == nil, "\(name): a drag gives nothing", "given \(data != nil)")
        } else {
          let first = await rig.paste(clip), second = await rig.paste(clip)
          if late.isSecret { check(!first && !second, "\(name): Paste twice writes nothing", "written \([first, second])") }
          else { check(second, "control \(name): pasted after one press, though the store still refuses", "written \([first, second])") }
        }
        if late.isSecret {
          try rig.acceptWrites()
          let isWritten = await rig.paste(clip)
          check(try !isWritten && !rig.has(clip), "\(name), \(isDrag ? "a drag" : "two presses"): the store works again, and it isn’t pasted or kept", "written \(isWritten), \(try rig.titles().count) clips")
        }
        rig.end()
      }
    }
    for type in [PasteboardTypes.source, PasteboardTypes.plainText] { // its app never gives it
      let (rig, clip) = try await refusedRest(.judged, named: type)
      let first = await rig.paste(clip)
      let data = rig.drag(clip)?.data(for: PasteboardTypes.html), second = await rig.paste(clip)
      check(data != nil && second, "control 7, \(type == PasteboardTypes.source ? "a name" : "a text") that never comes: dragged and pasted after one press, though the store still refuses",
            "written \([first, second]), dragged \(data != nil)")
      rig.end()
    }
  }

  static func main() async {
    alarm(150)
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    if let line = ProcessInfo.processInfo.environment["SECRET_GAPS_CHILD"] { return child(line) }
    _ = (createWorks, countWorks) // a static is made at its first use, which must not be after a fault is planted
    for (name, part) in [("1", part1), ("2", part2), ("3", part3), ("4", part4), ("5", part5), ("6", part6), ("7", part7)] as [(String, @MainActor () async throws -> Void)] {
      do { try await part() } catch { mend(); check(false, "\(name) stopped", "\(error)") }
    }
    guard bad == 0 else { print("FAIL SecretGapsAppProbe: \(bad) of \(good + bad) checks"); exit(1) }
    print("PASS SecretGapsAppProbe: \(good) checks")
  }
}
