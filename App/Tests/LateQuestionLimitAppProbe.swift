import AppKit
import ClipCore
import ClipCoreTestSupport
@_silgen_name("orbit_guard_complete") private func childDone()

/// A copy is saved, and Orbit is about to write over it. Its app has named more by then, so it is asked once more,
/// and needs a second for the answer. The paste goes ahead after 0.1 s; a mark that comes by then still counts.
/// Synthetic content, private pasteboards, own stores and defaults. ⌘V is never posted.
@main @MainActor
enum LateQuestionLimitAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

  /// The app of the copy. It answers after `delay`, or gives nothing.
  final class Source: NSObject, @unchecked Sendable {
    private let lock = NSLock(), delay: TimeInterval, data: Data?, goOn = DispatchSemaphore(value: 0)
    private var begun = 0, ended = 0
    init(_ data: Data?, after delay: TimeInterval = 0) { (self.data, self.delay) = (data, delay) }
    var asked: Int { lock.withLock { begun } }
    var isAnswering: Bool { lock.withLock { begun > ended } }
    /// The end of the check is near: it answers now.
    func hurry() { goOn.signal() }
    @objc func pasteboard(_ sender: NSPasteboard, provideDataForType type: NSPasteboard.PasteboardType) {
      lock.withLock { begun += 1 }
      let copy = sender.changeCount
      _ = goOn.wait(timeout: .now() + delay)
      // Here one process is every app, so a late answer would land in the next copy. From another process it can't.
      if let data, sender.changeCount == copy { sender.setData(data, forType: type) }
      lock.withLock { ended += 1 }
    }
  }

  enum Late { case promisedAgain, format, picture }

  @MainActor final class Rig {
    let suite = "orbit-late-question-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService
    let clip: ItemID, file: ItemID
    var sources: [Source] = []
    /// What became of the copy. By ID: one that has only HTML so far has no text in its title.
    var saved: ItemID?
    /// `launch`: what was copied before Orbit started.
    init(_ edit: (inout Settings) -> Void = { _ in }, launch: ((NSPasteboard) -> Void)? = nil) throws {
      defaults = UserDefaults(suiteName: suite)!
      let folder = try makeTemporaryStoreDirectory("late-question"), store = try ClipStore(directory: folder)
      self.store = store
      func ingest(_ count: Int, _ type: String, _ data: Provider) throws -> ItemID {
        guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: count, [(type, data)]), context: CaptureContext()) else { throw Failure(what: "not stored") }
        return id
      }
      clip = try ingest(1_000_000, PasteboardTypes.plainText, .text("synthetic clip"))
      file = try ingest(1_000_001, PasteboardTypes.fileURL, .bytes(Synthetic.fileURL("/synthetic/file")))
      try store.update(settings: edit)
      launch?(board)
      if launch != nil { defaults.set(board.changeCount - 1, forKey: CaptureService.lastHandledChangeCountKey) }
      capture = CaptureService(store: store, captureCurrentOnStart: launch != nil, defaults: defaults, pasteboard: board)
      capture.start()
    }
    func settle() async { await capture.drain(); await LateQuestionLimitAppProbe.pause(20); await capture.drain() }

    /// A copy that is saved, with its timed looks over.
    func copy(_ late: Late) async throws {
      if late == .promisedAgain {
        let nobody = Source(nil)
        sources.append(nobody)
        board.declareTypes([.string, .html], owner: nobody)
        board.setString("<b>synthetic copy</b>", forType: .html)
      } else {
        board.clearContents()
        board.setString("synthetic copy", forType: .string)
      }
      try await look()
    }
    /// The first look at the copy, and the last timed one.
    func look(isSaved: Bool = true) async throws {
      capture.captureNow(); await settle()
      await LateQuestionLimitAppProbe.pause(130)
      capture.captureNow(); await settle()
      saved = try store.page(.text, limit: 50).items.map(\.id).first { $0 != clip && $0 != file }
      guard (saved != nil) == isSaved else { throw Failure(what: isSaved ? "the copy isn’t saved" : "the copy is saved") }
    }
    /// The app of that copy names more, and needs a second to give it.
    func name(_ late: Late, _ data: Data = Data("synthetic late".utf8), after delay: TimeInterval = 1) throws -> Source {
      let type: NSPasteboard.PasteboardType = switch late { case .promisedAgain: .string; case .format: .html; case .picture: .png }
      let source = Source(data, after: delay), count = board.changeCount
      sources.append(source)
      board.addTypes([type], owner: source)
      guard board.changeCount == count else { throw Failure(what: "this is another copy") }
      return source
    }
    /// With a picture the clip is in the list of pictures.
    func hasCopy() throws -> Bool { try [Panel.text, .images].contains { try store.page($0, limit: 50).items.contains { $0.id == saved } } }
    func has(_ word: String) throws -> Bool { try store.page(.text, limit: 50).items.contains { $0.title.contains(word) } }
    func isWritten(_ id: ItemID) -> Bool { board.data(forType: .init(PasteboardTypes.orbitItemID)) == Data(id.rawValue.utf8) }

    /// The paste of a clip from the panel, without ⌘V. How long it took.
    func paste(_ id: ItemID) async -> (wrote: Bool, ms: Double) {
      let start = ContinuousClock.now
      let outcome = await withCheckedContinuation { done in
        Paster.copy(id, plainText: false, store: store, pasteboard: board, files: FileLinkChecker(status: { _ in .present }, deadline: 5)) { done.resume(returning: $0) }
      }
      return (outcome.didWrite && isWritten(id), (ContinuousClock.now - start) / .milliseconds(1))
    }
    func end() async {
      sources.forEach { $0.hurry() }
      for _ in 0..<500 where sources.contains(where: \.isAnswering) { await LateQuestionLimitAppProbe.pause(10) }
      await settle()
      capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite)
    }
  }

  static func shape(_ paste: (wrote: Bool, ms: Double), _ source: Source? = nil) -> String {
    "\(paste.wrote ? "written" : "not written") after \(Int(paste.ms)) ms" + (source.map { ", asked \($0.asked)" } ?? "")
  }

  // MARK: 1 and 2. The app is slow

  static func slow(_ late: Late, _ name: String) async throws {
    let rig = try Rig()
    try await rig.copy(late)
    let source = try rig.name(late), paste = await rig.paste(rig.clip)
    check(paste.wrote && paste.ms < 250 && source.asked == 1, "\(name): pasted without the answer", shape(paste, source))
    for _ in 0..<100 where rig.capture.isJudging { await pause(2) }
    check(!rig.capture.isJudging && source.isAnswering, "\(name): right after it nothing waits for that app any more", source.isAnswering ? "still answering" : "it has answered")
    await rig.settle()
    // The next copy is taken once the app has answered.
    rig.board.clearContents(); rig.board.setString("synthetic next", forType: .string)
    rig.capture.captureNow()
    for _ in 0..<200 { if try rig.has("next") { break }; await pause(10) }
    let kept = try rig.hasCopy(), next = try rig.has("next"), clip = try rig.has("clip")
    check(kept && next && clip, "\(name): the copy keeps what it had, and the next one is saved", "copy \(kept), next \(next), clip \(clip)")
    await rig.end()
  }

  static func fileLink() async throws {
    let rig = try Rig()
    try await rig.copy(.promisedAgain)
    let source = try rig.name(.promisedAgain), paste = await rig.paste(rig.file)
    check(paste.wrote && paste.ms < 400, "a clip with a file link: pasted after two such waits at most", shape(paste, source))
    await rig.end()
  }

  static func queue() async throws {
    let hub = OrbitWorkspace.shared, rig = try Rig(), capture = rig.capture
    var environment = PasteQueueMode.Environment()
    environment.pasteboard = rig.board
    environment.isTrusted = { true }
    environment.pasteKey = { 9 }
    environment.ownsKeyboard = { false }
    environment.startTap = { _ in true }
    let mode = PasteQueueMode(hub: hub, store: rig.store, environment: environment)
    hub.pasteMode = mode
    mode.captureNow = { capture.captureNow() }
    mode.isCapturing = { capture.isSaving }
    try await rig.copy(.promisedAgain)
    hub.update { $0.queue = [rig.clip.rawValue] }
    mode.turnOn()
    await pause(300) // the clip has been read by now
    let source = try rig.name(.promisedAgain), start = ContinuousClock.now
    let answer = await mode.pressed(claim: { true }), ms = (ContinuousClock.now - start) / .milliseconds(1)
    check(answer == .paste && rig.isWritten(rig.clip) && ms < 250, "⌘V of the queue: pasted without the answer", shape((answer == .paste, ms), source))
    mode.turnOff()
    hub.update { $0.queue = [] }
    hub.pasteMode = nil
    await rig.end()
  }

  // MARK: 3. A mark during the wait

  static func mark(_ late: Late, _ name: String) async throws {
    for isMarked in [false, true] {
      let rig = try Rig()
      try await rig.copy(late)
      let source = try rig.name(late), board = rig.board
      var wasAnswering = false
      if isMarked {
        Task {
          await pause(40)
          wasAnswering = source.isAnswering
          board.setData(Data(), forType: .init(PasteboardTypes.concealed))
        }
      }
      let paste = await rig.paste(rig.clip)
      if isMarked, !wasAnswering { throw Failure(what: "the mark didn’t come during the wait") }
      await rig.settle()
      let kept = try rig.hasCopy()
      check(paste.wrote && paste.ms < 250 && kept != isMarked, isMarked ? "\(name), marked during the wait: the copy isn’t kept" : "control: \(name), not marked: kept",
            "copy \(kept ? "kept" : "gone"), " + shape(paste, source))
      await rig.end()
    }
  }

  // MARK: 4. The text is there, and what stays as it was

  static func ruled() async throws {
    for text in ["synthetic secret-12", "synthetic harmless"] {
      let rig = try Rig { $0.regexRules = ["secret-[0-9]+"] }
      try await rig.copy(.promisedAgain)
      rig.board.setString(text, forType: .string)
      let paste = await rig.paste(rig.clip)
      await rig.settle()
      let items = try rig.store.page(.text, limit: 50).items.count // the clip, and the copy
      let isSecret = text.contains("secret-")
      check(paste.wrote && items == (isSecret ? 2 : 3), isSecret ? "the text is there and a rule matches it: the copy isn’t kept" : "control: the text is there, no rule: kept",
            "\(items) clips, " + shape(paste))
      await rig.end()
    }
  }

  /// A copy that isn't saved yet still has its 2 s: a write before that would lose it.
  static func firstLook() async throws {
    let rig = try Rig(), source = Source(Data("synthetic copy".utf8), after: 0.4)
    rig.sources.append(source)
    rig.board.declareTypes([.string], owner: source)
    let paste = await rig.paste(rig.clip)
    await rig.settle()
    let kept = try rig.has("copy")
    check(paste.wrote && kept && paste.ms > 350, "a copy that isn’t saved yet: the paste waits for it", "copy \(kept ? "saved" : "lost"), " + shape(paste, source))
    await rig.end()
  }

  // MARK: 5. New copies while the app still answers

  /// The slow app as a process of its own. One line in, one line back.
  @MainActor final class OtherApp {
    private let process = Process(), into = Pipe(), out = Pipe()
    init() throws {
      process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
      process.environment = ProcessInfo.processInfo.environment.merging(["LATE_QUESTION_CHILD": "1"]) { $1 }
      (process.standardInput, process.standardOutput) = (into, out)
      try process.run()
    }
    func ask(_ line: String) async -> Bool {
      into.fileHandleForWriting.write(Data((line + "\n").utf8))
      let handle = out.fileHandleForReading
      return await Task.detached {
        var text = ""
        while !text.contains("ANSWER") { // the guard writes there too
          let data = handle.availableData
          if data.isEmpty { return false }
          text += String(decoding: data, as: UTF8.self)
        }
        return text.contains("ANSWER ok")
      }.value
    }
    func end() async {
      _ = await ask("end -")
      while process.isRunning { await LateQuestionLimitAppProbe.pause(10) }
    }
  }
  static var childSources: [Source] = []

  static func act(_ line: String) {
    let words = line.split(separator: " ").map(String.init), board = NSPasteboard(name: .init(words[1]))
    var isDone = true
    switch words[0] {
    case "copy":
      childSources.append(Source(nil))
      board.declareTypes([.string, .html], owner: childSources.last)
      isDone = board.setString("<b>synthetic copy</b>", forType: .html)
    case "name":
      let count = board.changeCount
      childSources.append(Source(Data("synthetic late".utf8), after: 1))
      board.addTypes([.string], owner: childSources.last)
      isDone = board.changeCount == count
    default:
      print("ANSWER ok")
      childDone()
      exit(0)
    }
    print(isDone ? "ANSWER ok" : "ANSWER no")
  }

  static func child() {
    Thread.detachNewThread { while let line = readLine() { DispatchQueue.main.async { MainActor.assumeIsolated { act(line) } } } }
    while true { CFRunLoopRun() }
  }

  /// Two copies, one right after the other, while the app that was asked needs a second.
  static func nextCopies(_ rounds: Int = 5) async throws {
    let other = try OtherApp()
    var saved = [0, 0], soon = 0, slowest = 0.0
    for _ in 0..<rounds {
      let rig = try Rig(), name = rig.board.name.rawValue
      guard await other.ask("copy " + name) else { throw Failure(what: "no copy") }
      try await rig.look()
      guard await other.ask("name " + name) else { throw Failure(what: "this is another copy") }
      let start = ContinuousClock.now, paste = await rig.paste(rig.clip)
      guard paste.wrote else { throw Failure(what: "nothing written") }
      slowest = max(slowest, paste.ms)
      for word in ["first", "second"] {
        rig.board.clearContents(); rig.board.setString("synthetic " + word, forType: .string)
        rig.capture.captureNow()
        await pause(60)
      }
      for _ in 0..<300 { if try rig.has("second") { break }; await pause(10) }
      if ContinuousClock.now - start < .milliseconds(900) { soon += 1 }
      await rig.settle()
      if try rig.has("first") { saved[0] += 1 }
      if try rig.has("second") { saved[1] += 1 }
      await rig.end()
    }
    await other.end()
    check(saved == [rounds, rounds], "5: two copies while that app still answers: both are saved", "\(saved[0]) and \(saved[1]) of \(rounds), \(soon) times before it answered, slowest paste \(Int(slowest)) ms")
  }

  // MARK: 6. What the review of the limit found

  /// The text is there and a picture is slow: the rule sees the text, and the copy's own clip isn't pasted.
  static func textBesidePicture() async throws {
    for text in ["synthetic secret-12", "synthetic harmless"] {
      for own in [true, false] {
        let rig = try Rig { $0.regexRules = ["secret-[0-9]+"] }, isSecret = text.contains("secret-")
        try await rig.copy(.promisedAgain)
        _ = try rig.name(.picture)
        rig.board.setString(text, forType: .string)
        guard let copy = rig.saved else { throw Failure(what: "no copy") }
        let paste = await rig.paste(own ? copy : rig.clip)
        await rig.settle()
        let kept = try rig.hasCopy()
        check(kept != isSecret && paste.wrote != (own && isSecret) && paste.ms < 2000,
              "6.1: \(isSecret ? "a text that a rule matches" : "control: a harmless text"), beside a slow picture, \(own ? "the copy itself" : "another clip") is pasted",
              "copy \(kept ? "kept" : "gone"), " + shape(paste))
        await rig.end()
      }
    }
  }

  /// A rule in force could judge what is new: the paste waits for its app, as it did before the limit.
  static func ruleInForce() async throws {
    for (what, app, isSecret) in [("text", "", true), ("text", "", false), ("app", "com.apple.Passwords", true), ("app", "com.example.other", false)] {
      // The apps that are ignored from the start, and no text rule beside them.
      let rig = try Rig { if what == "text" { $0.regexRules = ["secret-[0-9]+"] } }
      try await rig.copy(what == "text" ? .promisedAgain : .format)
      let source: Source
      if what == "text" { source = try rig.name(.promisedAgain, Data((isSecret ? "synthetic secret-12" : "synthetic harmless").utf8), after: 0.4) } else {
        source = Source(Data(app.utf8), after: 0.4)
        rig.sources.append(source)
        rig.board.addTypes([.init(PasteboardTypes.source)], owner: source)
      }
      guard let copy = rig.saved else { throw Failure(what: "no copy") }
      let paste = await rig.paste(copy)
      await rig.settle()
      let kept = try rig.hasCopy()
      check(paste.wrote != isSecret && kept != isSecret && paste.ms > 350,
            "7: \(isSecret ? "" : "control: harmless, ")\(what == "text" ? "a text that a rule reads" : "the name of an app, with the first list of ignored apps") comes after 0.4 s: the paste waits",
            "copy \(kept ? "kept" : "gone"), " + shape(paste, source))
      await rig.end()
    }
    // The rules have read all they can, so only a picture is missing.
    let rig = try Rig { $0.regexRules = ["secret-[0-9]+"] }
    try await rig.copy(.picture)
    _ = try rig.name(.picture)
    let quick = await rig.paste(rig.clip)
    check(quick.wrote && quick.ms < 250, "7: a rule in force and a picture that takes a second: no long wait", shape(quick))
    await rig.end()
  }

  /// A JPEG is saved. A text comes at once and a PNG late: the clip isn't left with the text alone.
  static func latePicture() async throws {
    for (isLate, hasText) in [(true, true), (false, true), (true, false)] {
      let rig = try Rig()
      rig.board.clearContents()
      rig.board.setData(Synthetic.image(width: 40, height: 30, format: .jpeg, seed: 7), forType: .init(PasteboardTypes.jpeg))
      rig.capture.captureNow(); await rig.settle()
      await pause(130)
      rig.capture.captureNow(); await rig.settle()
      guard try rig.store.page(.images, limit: 50).items.count == 1 else { throw Failure(what: "the picture isn’t saved") }
      let source = try rig.name(.picture, Synthetic.image(width: 40, height: 30, format: .png, seed: 7), after: isLate ? 0.4 : 0)
      if hasText {
        rig.board.addTypes([.string], owner: nil)
        rig.board.setString("synthetic late", forType: .string)
      }
      let paste = await rig.paste(rig.clip)
      await rig.settle()
      let clips = try rig.store.page(.images, limit: 50).items, pictures = clips.count
      let types = try Set(clips.first.map { try rig.store.representations($0.id).map(\.type) } ?? [])
      let isWhole = isLate ? types.contains(PasteboardTypes.jpeg) && !types.contains(PasteboardTypes.plainText)
        : types.contains(PasteboardTypes.png) && types.contains(PasteboardTypes.plainText)
      check(paste.wrote && pictures == 1 && isWhole && paste.ms < 250, "8.2: \(isLate ? "" : "control: ")a PNG \(isLate ? "late" : "at once") beside a saved JPEG\(hasText ? " and a text" : ""): \(isLate ? "the clip stays as it was" : "the clip has both")", "\(pictures) pictures, \(types.sorted()), " + shape(paste, source))
      await rig.end()
    }
  }

  /// App A still owes its answer. B has its text at once, or in 0.4 s: B's copy gets it.
  static func otherApp(_ delay: Double) async throws {
    let rig = try Rig()
    try await rig.copy(.format)
    let first = try rig.name(.format, after: 60)
    guard await rig.paste(rig.clip).wrote else { throw Failure(what: "nothing written") }
    await rig.settle()
    guard first.isAnswering else { throw Failure(what: "A has answered") }
    try await rig.copy(.promisedAgain)
    _ = try rig.name(.promisedAgain, after: delay)
    let paste = await rig.paste(rig.clip)
    await rig.settle()
    let got = try rig.has("late")
    check(paste.wrote && got && first.isAnswering, "8.3: another app still owes an answer, and this one gives its text \(delay == 0 ? "at once" : "after 0.4 s"): the copy gets it", "text \(got ? "saved" : "lost"), " + shape(paste))
    await rig.end()
  }

  /// The text comes back empty and a picture hangs. A file link is pasted, which looks twice: nobody is asked twice.
  static func askedOnce(_ hasRule: Bool) async throws {
    let rig = try Rig { if hasRule { $0.regexRules = ["secret-[0-9]+"] } }
    try await rig.copy(.promisedAgain)
    let text = Source(nil), picture = Source(nil, after: 60)
    rig.sources += [text, picture]
    rig.board.addTypes([.string], owner: text)
    rig.board.addTypes([.png], owner: picture)
    let paste = await rig.paste(rig.file)
    // A second read would hold the queue that reads the next copies.
    rig.board.clearContents(); rig.board.setString("synthetic next", forType: .string)
    rig.capture.captureNow()
    for _ in 0..<50 { if try rig.has("next") { break }; await pause(10) }
    let isFree = try rig.has("next") && picture.isAnswering
    // With the rule the paste waits as before the limit: 2 s, and then it says "Not yet".
    check(picture.asked == 1 && (hasRule ? !paste.wrote : paste.wrote && isFree && paste.ms < 250),
          "8.4: an empty text, a picture that hangs and a file link, \(hasRule ? "a text rule: one read, as before" : "no rule: one question")",
          "picture asked \(picture.asked), next copies \(isFree ? "free" : "wait"), " + shape(paste))
    await rig.end()
  }

  /// A picture is still being waited for when the same app names a text that a rule reads.
  static func textWhileOpen(_ isSecret: Bool) async throws {
    let rig = try Rig { $0.regexRules = ["secret-[0-9]+"] }
    rig.board.clearContents()
    rig.board.setString("<b>synthetic copy</b>", forType: .html)
    try await rig.look()
    let picture = try rig.name(.picture, Synthetic.image(width: 40, height: 30, format: .png, seed: 7), after: 1)
    await withCheckedContinuation { done in ClipboardDoor.look(rig.board) { _ in done.resume() } }
    guard picture.isAnswering, let copy = rig.saved else { throw Failure(what: "the question isn’t open") }
    rig.board.addTypes([.string], owner: nil)
    rig.board.setString(isSecret ? "synthetic secret-12" : "synthetic harmless", forType: .string)
    let paste = await rig.paste(copy)
    await rig.settle()
    let kept = try rig.hasCopy()
    check(kept != isSecret && paste.wrote != isSecret, "9: \(isSecret ? "a text that a rule matches" : "control: a harmless text") is named while the same copy’s question is open",
          "copy \(kept ? "kept" : "gone"), \(try rig.store.page(.images, limit: 50).items.count) in the pictures, " + shape(paste, picture))
    await rig.end()
  }

  /// A look has noted a text, or read it, before the rule that matches it could judge it. Then a slow picture comes.
  static func unjudged(_ name: String, isPaused: Bool) async throws {
    let rig = try Rig { if isPaused { $0.regexRules = ["secret-[0-9]+"] } }
    rig.board.clearContents()
    rig.board.setString("<b>synthetic copy</b>", forType: .html)
    rig.board.setString("com.example.other", forType: .init(PasteboardTypes.source))
    if !isPaused { rig.board.setString("synthetic secret-12", forType: .string) }
    try await rig.look()
    if isPaused {
      try rig.store.update(settings: { $0.paused = true })
      rig.board.addTypes([.string], owner: nil)
      rig.board.setString("synthetic secret-12", forType: .string)
      rig.capture.glance() // as before a drag
      await rig.settle()
      try rig.store.update(settings: { $0.paused = false })
    } else { try rig.store.update(settings: { $0.regexRules = ["secret-[0-9]+"] }) }
    guard try rig.hasCopy(), let copy = rig.saved else { throw Failure(what: "the copy is gone already") }
    _ = try rig.name(.picture, Synthetic.image(width: 40, height: 30, format: .png, seed: 7), after: 0.4)
    let paste = await rig.paste(copy)
    await rig.settle()
    let kept = try rig.hasCopy()
    check(!kept && !paste.wrote, "10: a text that is \(name), then a slow picture: the copy isn’t kept", "copy \(kept ? "kept" : "gone"), " + shape(paste))
    await rig.end()
  }

  /// The rule comes between two looks, and the second one ends early, as the name of the app is still missing.
  static func unjudgedEarly() async throws {
    let rig = try Rig { $0.ignoredApps = [] }, nobody = Source(nil)
    rig.sources.append(nobody)
    rig.board.declareTypes([.string, .init(PasteboardTypes.source)], owner: nobody)
    rig.board.setString("synthetic secret-12", forType: .string)
    rig.capture.captureNow(); await rig.settle()
    try rig.store.update(settings: { $0.regexRules = ["secret-[0-9]+"] })
    try await rig.look()
    guard let copy = rig.saved else { throw Failure(what: "the copy is gone already") }
    _ = try rig.name(.picture, Synthetic.image(width: 40, height: 30, format: .png, seed: 7), after: 0.4)
    let paste = await rig.paste(copy)
    await rig.settle()
    let kept = try rig.hasCopy()
    check(!kept && !paste.wrote, "11: the rule came before a look that ended early, then a slow picture: the copy isn’t kept", "copy \(kept ? "kept" : "gone"), " + shape(paste))
    await rig.end()
  }

  /// The answer comes after the 0.1 s and nothing was written over the copy: the clip stays as it is, and the next look gets it.
  static func lateAnswer() async throws {
    let rig = try Rig()
    try await rig.copy(.promisedAgain)
    let source = try rig.name(.promisedAgain, after: 0.5)
    await withCheckedContinuation { done in ClipboardDoor.look(rig.board) { _ in done.resume() } }
    for _ in 0..<200 where source.isAnswering { await pause(10) }
    await pause(50)
    let before = try rig.has("late"), kept = try rig.hasCopy()
    await withCheckedContinuation { done in ClipboardDoor.look(rig.board, asksAgain: true) { _ in done.resume() } }
    await rig.settle()
    let after = try rig.has("late")
    check(!before && kept && after, "8: a text comes after the wait and nothing was written: the clip is as it was, and the next look gets the text", "before \(before), after \(after)")
    await rig.end()
  }

  /// At launch a copy with only an app's own format isn't saved. The paste waits for its text, as for any copy that isn't.
  static func unsavedAtLaunch() async throws {
    let rig = try Rig(launch: { $0.clearContents(); $0.setData(Data("x".utf8), forType: .init("com.example.own")) })
    await rig.settle()
    try await rig.look(isSaved: false)
    let source = try rig.name(.promisedAgain, after: 0.4), paste = await rig.paste(rig.clip)
    await rig.settle()
    let kept = try rig.has("late")
    check(paste.wrote && kept && paste.ms > 350, "6.2: a copy from before the launch that isn’t saved: the paste waits for its text", "text \(kept ? "saved" : "lost"), " + shape(paste, source))
    await rig.end()
  }

  /// An app that doesn't answer, then two ordinary copies while a long write holds the capture queue.
  static func hangingApp() async throws {
    let rig = try Rig()
    try await rig.copy(.promisedAgain)
    let source = try rig.name(.promisedAgain, after: 60), paste = await rig.paste(rig.clip)
    await rig.settle()
    check(paste.wrote && source.isAnswering && paste.ms < 250, "6.3: an app that doesn’t answer: pasted without it", shape(paste, source))
    rig.capture.workQueue.async { Thread.sleep(forTimeInterval: 0.6) }
    for word in ["first", "second"] {
      rig.board.clearContents(); rig.board.setString("synthetic " + word, forType: .string)
      rig.capture.captureNow()
      await pause(100)
    }
    await rig.settle()
    let first = try rig.has("first"), second = try rig.has("second")
    check(first && second, "6.3: then two copies behind a long write: both are saved", "first \(first), second \(second)")
    await rig.end()
  }

  /// The second look, after the one for a file, doesn't ask again while the first question is open.
  static func oneWaitForFile() async throws {
    let rig = try Rig()
    var times: [Double] = []
    for _ in 0..<5 {
      try await rig.copy(.promisedAgain)
      let source = try rig.name(.promisedAgain, after: 60), paste = await rig.paste(rig.file)
      guard paste.wrote else { throw Failure(what: "nothing written") }
      times.append(paste.ms)
      source.hurry()
      for _ in 0..<100 where source.isAnswering { await pause(10) }
      await rig.settle()
    }
    // Two waits take 200 ms at least, whatever the load.
    check(times.min()! < 190, "6.4: a clip with a file link waits once, not twice", "ms \(times.map { Int($0) })")
    await rig.end()
  }

  static func part(_ name: String, _ run: () async throws -> Void) async {
    do { try await run() } catch { check(false, "\(name): this part didn’t get to its check", "\(error)") }
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    if ProcessInfo.processInfo.environment["LATE_QUESTION_CHILD"] != nil { return child() }
    // Each part by itself, so that a miss in one doesn't hide the next ones.
    await part("1") { try await slow(.promisedAgain, "1: a text promised again") }
    await part("2 format") { try await slow(.format, "2: a format added late") }
    await part("2 picture") { try await slow(.picture, "2: a picture added late") }
    await part("file link", fileLink)
    await part("queue", queue)
    await part("3 text") { try await mark(.promisedAgain, "3: a text promised again") }
    await part("3 format") { try await mark(.format, "3: a format added late") }
    await part("4 rule", ruled)
    await part("4 first look", firstLook)
    await part("5") { try await nextCopies() }
    await part("6.1", textBesidePicture)
    await part("6.2", unsavedAtLaunch)
    await part("6.3", hangingApp)
    await part("6.4", oneWaitForFile)
    await part("7", ruleInForce)
    await part("8.2", latePicture)
    await part("8.3 at once") { try await otherApp(0) }
    await part("8.3 late") { try await otherApp(0.4) }
    await part("8.4 rule") { try await askedOnce(true) }
    await part("8.4 no rule") { try await askedOnce(false) }
    await part("8", lateAnswer)
    await part("9 secret") { try await textWhileOpen(true) }
    await part("9 control") { try await textWhileOpen(false) }
    await part("10 pause") { try await unjudged("secret, noted during a pause", isPaused: true) }
    await part("10 rule") { try await unjudged("secret, and the rule came later", isPaused: false) }
    await part("11", unjudgedEarly)
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
