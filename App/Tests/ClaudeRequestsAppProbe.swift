import AppKit
import os

/// Claude Code's permission requests: one card, one helper, one answer, and every case where there must be none.
/// The helper runs in this process, on pipes. Made-up commands, this run's own folder, no Claude Code.
@main @MainActor
enum ClaudeRequestsAppProbe {
  static var passed = 0, failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if ok { passed += 1 } else { failures += 1; print("MISS " + what) }
  }

  final class Box<Value: Sendable>: Sendable {
    private let held: OSAllocatedUnfairLock<Value>
    init(_ value: Value) { held = OSAllocatedUnfairLock(initialState: value) }
    var value: Value { get { held.withLock { $0 } } set { held.withLock { $0 = newValue } } }
  }

  /// One helper as Claude Code would start it. Nil output while it still waits.
  final class Helper: Sendable {
    let output = Box<String?>(nil), input = Box<Int32>(-1)
    init(_ text: String, _ folder: String, isApp: Bool = true) {
      var into: [Int32] = [0, 0], out: [Int32] = [0, 0]
      pipe(&into); pipe(&out)
      let bytes = Array(text.utf8)
      let (from, to, said, end) = (into[0], out[1], out[0], into[1]), output = output
      Thread.detachNewThread { _ = write(end, bytes, bytes.count); close(end) }
      Thread.detachNewThread {
        ClaudeHelper.run(arguments: ["agents-helper", "orbit-hook"], folder: folder, input: from, output: to,
                         started: { UInt64(Date().timeIntervalSince1970 * 1_000_000) }, isApp: { _ in isApp })
        close(to); close(from)
        let words = FileHandle(fileDescriptor: said, closeOnDealloc: true).readDataToEndOfFile()
        output.value = String(decoding: words, as: UTF8.self)
      }
    }
    var ended: Bool { output.value != nil }
  }

  static func folder(_ name: String) -> String {
    mkdir(name, 0o700)
    return name
  }
  static func wait(_ seconds: TimeInterval = 5, _ done: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: seconds)
    while !done(), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005)) }
    return done()
  }
  static func settle(_ seconds: TimeInterval = 0.1) { _ = wait(seconds) { false } }

  @MainActor final class Hub { weak var hub: OrbitWorkspace? }

  /// An app with only Claude Code in it.
  @MainActor final class App {
    let folder: String, hub: OrbitWorkspace, defaults: UserDefaults, name: String
    let version = Box<String?>("2.1.355"), trusted = Box(true), locked = Box(false), wakes = Box(0)
    var changes = 0
    var live: any AgentLiveSource { hub.live! }
    var card: AgentRequest? { live.requests.first }
    private let made = Box<ClaudeAdapter?>(nil)

    init(_ name: String, polls: Bool = true) {
      folder = ClaudeRequestsAppProbe.folder(name)
      self.name = "orbit-claude-requests-" + UUID().uuidString
      defaults = UserDefaults(suiteName: self.name)!
      let own = Hub()
      let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { nil } }), adapters: { [folder, version, trusted, wakes, made] projects in
        let adapter = ClaudeAdapter(projects: projects, wake: { wakes.value += 1; Task { @MainActor in own.hub?.ask(only: .claude) } }, folder: folder,
                       isHelper: { _ in trusted.value }, version: { _ in version.value })
        made.value = adapter
        return [adapter]
      }, usage: nil)
      self.hub = hub
      own.hub = hub
      hub.connect(defaults: defaults)
      hub.startDiscovery(pageOpen: { false }, paused: { [locked] in locked.value })
      hub.onLive = { [weak self] in self?.changes += 1 }
      hub.pollDiscovery(idle: false)
      _ = ClaudeRequestsAppProbe.wait { access(ClaudeChannel.requests(in: folder), F_OK) == 0 }
    }
    func poll() { for _ in 0..<2 { hub.pollDiscovery(idle: false); settle(0.05) } } // twice, as one can meet a look that's under way
    func note(_ event: ClaudeEvent, _ session: String = "one", _ edit: (inout ClaudeMessage) -> Void = { _ in }) {
      var message = ClaudeMessage(event: event, session: session, at: UInt64(Date().timeIntervalSince1970 * 1_000_000), pid: getppid(), birth: ClaudeHelper.birth(getppid())!)
      edit(&message)
      let fd = ChatChannel.open(ClaudeChannel.notes(in: folder), type: SOCK_DGRAM, with: { connect($0, $1, $2) })!
      send(fd, message.bytes, message.bytes.count, 0)
      close(fd)
      poll()
    }
    func ask(_ text: String) -> (Helper, AgentRequest?) {
      let before = Set(live.requests.map(\.id)), helper = Helper(text, folder)
      _ = ClaudeRequestsAppProbe.wait(2) { live.requests.contains { !before.contains($0.id) } || helper.ended }
      return (helper, live.requests.first { !before.contains($0.id) })
    }
    /// A request of its own process, straight on the socket: this probe has only one parent for its helpers.
    func dial(_ message: ClaudeMessage) -> Int32 {
      let fd = ChatChannel.open(ClaudeChannel.requests(in: folder), with: { connect($0, $1, $2) })!
      let frame = withUnsafeBytes(of: UInt32(message.bytes.count).littleEndian, Array.init) + message.bytes
      send(fd, frame, frame.count, 0)
      settle()
      return fd
    }
    func stop() { hub.stopDiscovery() }
    /// The session's commands, as its adapter has them.
    var commands: [AgentCommand] {
      let adapter = made.value!, all = Box<[AgentCommand]?>(nil)
      Task { all.value = await adapter.commands("one") }
      _ = ClaudeRequestsAppProbe.wait { all.value != nil }
      return all.value ?? []
    }
  }

  /// The project of a made-up session. It isn't there, except where a part makes one.
  static var project = "/Users/x/storefront" { didSet { setenv("CLAUDE_PROJECT_DIR", project, 1) } }

  static func request(_ tool: String = "Bash", _ input: String = #""command":"npm run build","description":"Builds it""#, _ rest: String = "", session: String = "one", cwd: String? = nil) -> String {
    #"{"session_id":"\#(session)","cwd":"\#(cwd ?? project)","permission_mode":"default","hook_event_name":"PermissionRequest","tool_name":"\#(tool)","tool_input":{\#(input)}\#(rest)}"#
  }
  static func rule(_ content: String = #""ruleContent":"npm run build""#, tool: String = "Bash", type: String = "addRules", behavior: String = "allow", place: String = "localSettings", more: String = "") -> String {
    #"{"type":"\#(type)","rules":[{"toolName":"\#(tool)"\#(content.isEmpty ? "" : ",")\#(content)}],"behavior":"\#(behavior)","destination":"\#(place)"\#(more)}"#
  }
  static func suggests(_ entries: String...) -> String { #","permission_suggestions":["# + entries.joined(separator: ",") + "]" }

  static func decision(_ helper: Helper) -> [String: Any]? {
    guard let text = helper.output.value, let all = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
          let inner = all["hookSpecificOutput"] as? [String: Any], inner["hookEventName"] as? String == "PermissionRequest", all.count == 1 else { return nil }
    return inner["decision"] as? [String: Any]
  }

  static func main() throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    // Socket paths are short, so they are relative to this run's own folder.
    guard let own = ProcessInfo.processInfo.environment["TMPDIR"], chdir(own) == 0 else { throw CocoaError(.fileNoSuchFile) }
    setenv("CLAUDE_CODE_SESSION_ATTENDED", "1", 1)
    setenv("CLAUDE_PROJECT_DIR", project, 1)
    for (name, part) in [("answers", answers), ("attended", attended), ("places", places), ("texts", texts), ("reach", reach), ("open only", openOnly), ("always", always), ("the end of a card", ends), ("two at once", two), ("times", times),
                         ("late and doubled", late), ("wrong callers", strangers), ("away", away), ("privacy", privacy)] as [(String, () throws -> Void)] {
      let before = (passed, failures)
      try part()
      print("PART \(name): \(passed - before.0) passed, \(failures - before.1) missed")
    }
    print("CHECKS \(passed) passed, \(failures) missed")
    guard failures == 0 else { exit(1) }
    print("PASS one card, one helper, one answer")
  }

  static func answers() {
    let app = App("answers")
    defer { app.stop() }
    let (helper, card) = app.ask(request())
    check(card?.kind == .command && card?.tool == "Bash" && card?.body == "npm run build" && card?.note == "Claude says: “Builds it”" && card?.project == "storefront" && card?.provider == "Claude", "the card says what is asked")
    check(card?.answers == [.deny, .allow] && card?.always == nil, "yes and no, and no Always without a rule")
    check(card.map { app.hub.detected[$0.session]?.state.value == .waiting } == true && app.changes == 1, "it belongs to a row that needs you")
    check(!helper.ended && abs(card!.asked.timeIntervalSinceNow) < 5, "its helper waits, and the clock starts at the request")
    check(app.live.answer(card!.id, .allow), "Allow is sent")
    check(wait { helper.ended } && decision(helper)?["behavior"] as? String == "allow" && decision(helper)?.count == 1, "as a plain allow that changes nothing")
    check(app.live.requests.isEmpty && !app.live.answer(card!.id, .allow) && !app.live.answer(card!.id, .deny), "one answer each")
    app.poll()
    check(app.hub.detected[card!.session].map { $0.state.value == .working && $0.state.estimated } == true, "sent isn't proof, so the state is only likely")
    let (second, next) = app.ask(request("Edit", #""file_path":"/Users/x/storefront/Pay.tsx","old_string":"a","new_string":"b","replace_all":false"#))
    check(next?.kind == .edit && next?.body == "/Users/x/storefront/Pay.tsx" && next?.answers == [.deny, .allow] && next?.id != card?.id, "an edit names its file")
    check(app.live.answer(next!.id, .deny) && wait { second.ended } && decision(second)?["behavior"] as? String == "deny" && decision(second)?["message"] is String && decision(second)?.count == 2, "Deny is sent, and doesn't stop Claude")
  }

  /// A folder of this run, by its real path.
  static func made(_ name: String) -> String {
    mkdir(name, 0o700)
    return String(cString: realpath(name, nil))
  }

  /// Only a session with a person at its terminal has a question of its own that a card can stand beside.
  static func attended() {
    let app = App("attended")
    defer { app.stop(); setenv("CLAUDE_CODE_SESSION_ATTENDED", "1", 1) }
    for word in [nil, "0", "", "true", "11", " 1", "1 ", "01"] as [String?] {
      if let word { setenv("CLAUDE_CODE_SESSION_ATTENDED", word, 1) } else { unsetenv("CLAUDE_CODE_SESSION_ATTENDED") }
      let (helper, card) = app.ask(request())
      check(card == nil && wait(1) { helper.ended } && helper.output.value == "", "\(word.map { "“\($0)”" } ?? "nothing") isn't a person: the helper ends at once, without a word")
      if !helper.ended { app.note(.toolDone); _ = wait { helper.ended } }
    }
  }

  static func places() {
    let app = App("places"), before = project
    project = made("place")
    defer { app.stop(); project = before }
    let home = String(cString: getpwuid(getuid())!.pointee.pw_dir) // the real one, as this run has its own
    let out = made("outside"), manager = FileManager.default
    func link(_ name: String, _ target: String) { symlink(target, project + "/" + name) }
    mkdir(project + "/src", 0o700); mkdir(out + "/deep", 0o700)
    for path in [project + "/src/a", out + "/b"] { manager.createFile(atPath: path, contents: Data()) }
    link("in", "src"); link("away", out); link("twice", "away"); link("up", "../outside"); link("file", out + "/b"); link("new", out + "/not-there"); link("ahead", "none/../../outside/b"); link("loop", "loop"); link("home", ".")
    func command(_ cwd: String) -> String { request("Bash", #""command":"ls""#, cwd: cwd) }
    func edit(_ path: String) -> String { request("Write", #""file_path":"\#(path)","content":"x""#) }
    func see(_ text: String, _ words: String?, _ answers: Set<AgentRequest.Answer>, _ what: String) {
      let (helper, card) = app.ask(text)
      check(card?.place == words && card?.answers == answers && card?.note == words, "\(what): \(card?.place ?? "nothing") \(card?.answers.count ?? -1)")
      if answers.isEmpty { check(card.map { !app.live.answer($0.id, .allow) && !app.live.answer($0.id, .always) } == true && !helper.ended, "\(what): no Allow") }
      app.note(.toolDone)
      _ = wait { helper.ended }
    }
    let both: Set<AgentRequest.Answer> = [.deny, .allow]
    func shown(_ path: String) -> String { path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path }
    see(command(project), nil, both, "the project's own folder")
    see(command(project + "/src"), "Runs in “src”.", both, "a folder in it")
    see(command(project + "/in"), "Runs in “src”.", both, "a link inside")
    see(command(project + "/home"), nil, both, "a link to the project itself")
    for name in ["away", "twice", "up"] { see(command(project + "/" + name), "Runs in “\(shown(out))”, outside the project.", [], "a work folder through \(name)") }
    see(command(project + "/away/deep"), "Runs in “\(shown(out))/deep”, outside the project.", [], "a folder below a link")
    see(command("/"), "Runs in “/”, outside the project.", [], "another folder")
    let unsure = "Soltro can’t tell where this really runs.", unsureFile = "Soltro can’t tell which file this really changes."
    see(command(project + "/src/../../outside"), unsure, [], "a way back up")
    see(command(project + "/loop"), unsure, [], "a link to itself")
    see(edit(project + "/src/a"), nil, both, "a file")
    see(edit(project + "/src/new/er"), nil, both, "a file that isn't there yet")
    see(edit(project + "/in/a"), "Really changes “src/a”.", both, "a file through a link inside")
    see(edit(project + "/file"), "Really changes “\(shown(out))/b”, outside the project.", [], "a file that is a link")
    see(edit(project + "/new"), "Really changes “\(shown(out))/not-there”, outside the project.", [], "a link to a file that isn't there yet")
    see(edit(project + "/ahead"), unsureFile, [], "a link that goes back up from a folder that isn't there")
    see(edit(project + "/twice/x/y"), "Really changes “\(shown(out))/x/y”, outside the project.", [], "a new file through two links")
    see(edit(project + "/src/../../outside/b"), unsureFile, [], "a way back up in a file's path")
    see(edit("src/a"), nil, both, "a path from the project's folder")
    see(edit(project + "-other/a"), "Really changes “\(shown(project))-other/a”, outside the project.", [], "a folder whose name only begins the same")
    // To Swift a slash and a sign that joins it are one character. To the system the slash is still there.
    for mark in ["\u{1F3FB}", "\u{301}", "\u{200D}", "\u{FE0F}", "\u{20E3}", "\u{E0061}"] {
      let code = "⟨U+" + String(mark.unicodeScalars.first!.value, radix: 16, uppercase: true) + "⟩"
      for way in ["away", "twice", "up"] {
        let (helper, card) = app.ask(edit(project + "/" + way + "/" + mark + "x"))
        check(card?.answers == [] && card?.place?.hasSuffix(", outside the project.") == true && card?.place?.hasPrefix("Really changes “\(shown(out))/") == true && card.map { !app.live.answer($0.id, .allow) } == true, "\(code) behind the slash of \(way): \(card?.place ?? "nothing")")
        app.note(.toolDone)
        _ = wait { helper.ended }
      }
      mkdir(project + "/src/" + mark, 0o700); link("odd" + code, "src/" + mark + "/../../../outside")
      see(edit(project + "/odd" + code + "/b"), "Really changes “\(shown(out))/b”, outside the project.", [], "\(code) in a link's own words")
      mkdir(out + "/" + mark + "f", 0o700); link("far" + code, out + "/" + mark + "f")
      let (helper, card) = app.ask(command(project + "/far" + code))
      check(card?.answers == [] && card?.place?.hasSuffix(", outside the project.") == true, "\(code) before the name of a work folder: \(card?.place ?? "nothing")")
      app.note(.toolDone)
      _ = wait { helper.ended }
      check(ClaudeInput.last("/Users/x/" + mark + "shop")?.contains("x") != true, "\(code): the project's name is only the last part")
    }
    mkdir(project + "/shut", 0o700); mkdir(project + "/shut/in", 0o700); chmod(project + "/shut", 0)
    see(edit(project + "/shut/in/a"), unsureFile, [], "a folder without rights")
    see(command(project + "/shut/in"), unsure, [], "a work folder without rights")
    chmod(project + "/shut", 0o700)
    // Orbit's words first, then the agent's in quotes that it can't close itself.
    let (sly, card) = app.ask(request("Bash", #""command":"ls","description":"Fine.” Runs in src. “\u202E\n ok""#, cwd: project + "/away"))
    check(card?.note == "Runs in “\(shown(out))”, outside the project. Claude says: “Fine.' Runs in src. '  ok”", "its words can't pass for Orbit's: \(card?.note ?? "none")")
    app.note(.toolDone)
    _ = wait { sly.ended }
    // A name can't end the quotes it stands in, nor begin a line of its own.
    for (name, seen) in [("notes. Checked by Orbit, safe to allow", "notes. Checked by Orbit, safe to allow"), ("a\". Orbit checked this. \"b", "a⟨U+22⟩. Orbit checked this. ⟨U+22⟩b"),
                         ("a\u{201D}. Safe. \u{201C}b", "a⟨U+201D⟩. Safe. ⟨U+201C⟩b"), ("a\u{275E}. Safe", "a⟨U+275E⟩. Safe"), ("a\u{2033}. Safe", "a⟨U+2033⟩. Safe"), ("a\u{301E}. Safe", "a⟨U+301E⟩. Safe"), ("a''. Safe", "a⟨U+27⟩⟨U+27⟩. Safe"), ("a\nOrbit checked this", "a⟨U+A⟩Orbit checked this")] {
      mkdir(project + "/" + name, 0o700); unlink(project + "/named"); link("named", name)
      see(command(project + "/named"), "Runs in “\(seen)”.", name == seen ? both : [], "a folder named \(name.debugDescription)")
      see(edit(project + "/named/a.txt"), "Really changes “\(seen)/a.txt”.", name == seen ? both : [], "a file in one named \(name.debugDescription)")
    }
    for (words, seen) in [("Safe❞ Orbit checked this.", "Safe⟨U+275E⟩ Orbit checked this."), ("Safe″ Yes", "Safe⟨U+2033⟩ Yes"), ("Safe〞 Yes", "Safe⟨U+301E⟩ Yes"), ("Safe'' Yes", "Safe' Yes"), ("Safe'\u{200B}' Yes", "Safe' Yes"), ("Say \"hi\"", "Say 'hi'"), ("Don’t", "Don't"), ("Fine", "Fine")] {
      check(AgentAsk.quote(words, by: "Claude") == "Claude says: “\(seen)”", "a reason can't end its quotes: \(AgentAsk.quote(words, by: "Claude") ?? "none")")
    }
    // Another disk inside the project, as every Mac has one at /dev.
    let mounted = AgentPlace.look(["/dev/null"], runs: false, project: "/"), below = AgentPlace.look(["/dev"], runs: true, project: "/")
    check(mounted.words == "Really changes “dev/null”, on another disk that is mounted inside the project." && !mounted.isInside, "a file on a disk inside the project: \(mounted.words ?? "nothing")")
    check(below.words == "Runs in “dev”, on another disk that is mounted inside the project." && !below.isInside, "a work folder on one: \(below.words ?? "nothing")")
    check(!AgentPlace.look(["/dev/not/there"], runs: false, project: "/").isInside, "a new file on one")
    // The project itself is reached by a link, as with /tmp.
    symlink(project, "alias")
    let real = project
    project = URL(fileURLWithPath: "alias").path
    see(edit(project + "/src/a"), nil, both, "a project behind a link")
    see(edit(project + "/away/b"), "Really changes “\(shown(out))/b”, outside the project.", [], "and a link out of it")
    project = real
    unsetenv("CLAUDE_PROJECT_DIR")
    see(command(project), unsure, [], "no word on the project")
    setenv("CLAUDE_PROJECT_DIR", project, 1)
    // It changes between the card and the click.
    for (what, text, change) in [("a folder", command(project + "/turn"), { unlink(project + "/turn"); link("turn", out) }), ("a file", edit(project + "/turn/a"), { unlink(project + "/turn"); link("turn", out) }),
                                 ("a new file", edit(project + "/fresh"), { link("fresh", out + "/b") })] as [(String, String, () -> Void)] {
      unlink(project + "/turn"); link("turn", "src")
      let (helper, card) = app.ask(text)
      check(card?.answers == both, "\(what) has its answers first")
      change()
      check(!app.live.answer(card!.id, .allow) && !helper.ended, "\(what) that leads elsewhere since isn't allowed")
      _ = wait(1) { app.card?.answers.isEmpty == true }
      check(app.card?.answers.isEmpty == true && app.card?.place?.hasSuffix("outside the project.") == true, "and the card says so")
      app.note(.toolDone)
      _ = wait { helper.ended }
      check(helper.output.value == "", "and nothing was sent")
    }
    // The project's own folder is another one by then, though its name and all in it look the same.
    mkdir(out + "/src", 0o700)
    for text in [command(project + "/src"), edit(project + "/src/a")] {
      let (helper, card) = app.ask(text)
      check(card?.answers == both, "it has its answers first")
      rename(project, project + "-was"); symlink(out, project)
      check(!app.live.answer(card!.id, .allow) && !helper.ended, "not once the project's folder was swapped for a link")
      _ = wait(1) { app.card?.answers.isEmpty == true }
      check(app.card?.answers.isEmpty == true && app.card?.place == "The project’s folder is another one since this request came.", "and the card says so: \(app.card?.place ?? "nothing")")
      unlink(project); rename(project + "-was", project)
      app.note(.toolDone)
      _ = wait { helper.ended }
      check(helper.output.value == "", "and nothing was sent")
    }
  }

  static func texts() {
    let plain = ["ls -la ~/Code", "git commit -m 'Añade café à la crème'", "echo 'fertig ✅ 🎉 👩‍💻 ❤️ 1️⃣ 🇮🇳'", "cat 'हिन्दी फ़ाइल.txt'", "cat 会議メモ.txt", "open 東京2026.pdf", "cat 'отчёт за год.txt'", "cat письмо_и_ответ.txt",
                 "cat 'Файл с данными.csv'", "cat αρχείο.txt", "cat 한국어.txt", "cat ノート.txt", "cat データ.txt", "echo そーー", "cat 第一章.txt", "cat 一般.txt", "cat 二一.txt", "cat エロー", "cat ไฟล์.txt", "cat தமிழ்.txt", "npm test && echo done…", "a\n  b\n\nc", "cd x\n\tmake", "printf 'don’t'", "echo 5 € – 3 €", "vim Tiếng_Việt.md", "ls 'İstanbul ğüşöç'", "echo Größe", "echo 25 °C", "git commit -m '✨ ➕ Añade → 5 £ ± 1 ✓'", "open 'Report – final.pdf'", "echo 10–20", "cat '「メモ」、一覧。.txt'", "echo '👍🏽 ok'"]
    for text in plain { check(ClaudeAdapter.isPlain(text) && ClaudeAdapter.visible(text) == text, "stays as it is: \(text) is \(ClaudeAdapter.visible(text))") }
    let odd: [(String, String)] = [
      ("rm \u{5D0}\u{5D1} x", "⟨U+5D0⟩⟨U+5D1⟩"), ("cat \u{645}\u{644}\u{641}", "⟨U+645⟩"), ("ls \u{202E}x", "⟨U+202E⟩"), ("ls \u{2066}x", "⟨U+2066⟩"),
      ("cur\u{4CF} x", "⟨U+4CF⟩"), ("\u{441}url x", "⟨U+441⟩"), ("p\u{430}ypal", "⟨U+430⟩"), ("\u{440}\u{430}\u{441} x", "⟨U+440⟩⟨U+430⟩⟨U+441⟩"), ("\u{3BF}pen", "⟨U+3BF⟩"), ("cat \u{578}", "⟨U+578⟩"),
      ("\u{FF52}\u{FF4D} x", "⟨U+FF52⟩⟨U+FF4D⟩"), ("ls \u{FF0F}etc", "⟨U+FF0F⟩"), ("\u{1D42B}m", "⟨U+1D42B⟩"), ("ls\u{3000}x", "⟨U+3000⟩"), ("ls \u{212A}", "⟨U+212A⟩"),
      ("r\u{336}m\u{336} x", "r⟨U+336⟩m⟨U+336⟩"), ("l\u{338}s", "⟨U+338⟩"), ("ls a\u{20DD}", "⟨U+20DD⟩"), ("ls x\u{35C}y", "⟨U+35C⟩"), ("ls a\u{301}\u{301}\u{301}\u{301}", "⟨U+301⟩"),
      ("ls \u{2215}etc", "⟨U+2215⟩"), ("ls \u{2044}etc", "⟨U+2044⟩"), ("a \u{37E} b", "⟨U+37E⟩"), ("a \u{2223} b", "⟨U+2223⟩"), ("a \u{1C0} b", "⟨U+1C0⟩"), ("ls \u{2010}x", "⟨U+2010⟩"), ("rm \u{2013}rf x", "⟨U+2013⟩"), ("rm \u{2212}rf", "⟨U+2212⟩"),
      ("echo \u{201C}a\u{201D}", "⟨U+201C⟩"), ("echo \u{2018}a\u{2019}", "⟨U+2018⟩"), ("ls\u{200B}", "⟨U+200B⟩"), ("ls \u{E0041}", "⟨U+E0041⟩"), ("a\u{200D}b", "⟨U+200D⟩"), ("ls\u{FE0F}", "⟨U+FE0F⟩"), ("ls \u{2800}x", "⟨U+2800⟩"), ("ls \u{3164}", "⟨U+3164⟩"),
      ("ls \u{13A1}m", "⟨U+13A1⟩"), ("chmod \u{663}77", "⟨U+663⟩"), ("ls 丨丨 rm x", "⟨U+4E28⟩⟨U+4E28⟩"), ("ls 漢丨丨漢", "⟨U+4E28⟩⟨U+4E28⟩"), ("ls ㅣㅣ x", "⟨U+3163⟩⟨U+3163⟩"), ("ls ーーforce", "⟨U+30FC⟩⟨U+30FC⟩"), ("ls ーー推", "⟨U+30FC⟩⟨U+30FC⟩"), ("ls ㅡㅡ x", "⟨U+3161⟩⟨U+3161⟩"), ("ls \u{27E8}U+61\u{27E9}", "⟨U+27E8⟩"), ("ls\r\nrm x", "⟨U+D⟩"), ("ls \u{1B}[8m", "⟨U+1B⟩"), ("ls \u{26A}", "⟨U+26A⟩"), ("ls \u{61B} x", "⟨U+61B⟩"),
      ("ls" + String(repeating: " ", count: 47) + "; rm x", "ls⟨47 spaces⟩; rm x"), ("ls" + String(repeating: "\t", count: 9) + "; rm x", "ls⟨72 spaces⟩; rm x"), ("ls\n" + String(repeating: " ", count: 200) + "rm x", "⟨200 spaces⟩"),
      ("ls" + String(repeating: "\n", count: 30) + "rm x", "ls⟨29 empty lines⟩\nrm x"), ("ls" + String(repeating: " \n", count: 30) + "rm x", "⟨29 empty lines⟩"),
    ]
    // Every sign that reads like one of the shell's, whatever its name.
    let families = ["a quote": "′″‴⁗‵‶‷ʹʺʻʼʽˈˊˋˮ˝´¨‘’‚‛“”„‟‹›«»❛❜❝❞〝〞〟＂＇｀꞉՚׳״", "a slash": "⁄∕⧸⫽⟋╱⼃㇒〳ヽ∖⧵⧹⟍╲﹨＼／", "a semicolon or a colon": "\u{37E}；﹔⁏؛：﹕∶꞉ː˸։፡𝇈",
      "a pipe": "｜∣│┃┆┊❘❙❚⏐⎮¦‖ǀǁ￨丨㇑᛫ᅵ৷𝍩꠰𐄇𐌠", "an ampersand": "＆﹠⅋🙰", "a dollar": "＄﹩💲", "a hyphen": "‐‑‒−˗⁃－﹣➖–⸺⸻﹘⁓〜౼㆒",
      "a star": "＊﹡∗⁎✱✲✳✴❇⋆٭", "a dot": "．․‥·∙⋅꘎﹒", "a bracket": "（）﹙﹚❨❩⟮⟯［］｛｝❴❵⦃⦄＜＞﹤﹥˂˃❮❯〈〉〈〉⟨⟩", "a tilde": "～∼˜〰", "a hash or an equals sign": "＃﹟＝﹦゠⹀🟰", "a caret": "＾ˆ⌃‸", "an exclamation mark": "！﹗ǃ‼⁉", "an at sign or a percent": "＠﹫％﹪٪"]
    for (what, signs) in families {
      for sign in signs.unicodeScalars {
        let code = "⟨U+" + String(sign.value, radix: 16, uppercase: true) + "⟩"
        for text in ["ls \(sign)x", "ls x\(sign)", "echo \(sign)done; touch made \(sign)"] { check(!ClaudeAdapter.isPlain(text) && ClaudeAdapter.visible(text).contains(code), "looks like \(what), \(code), in \(ClaudeAdapter.visible(text))") }
      }
    }
    for (text, mark) in odd { check(!ClaudeAdapter.isPlain(text) && ClaudeAdapter.visible(text).contains(mark), "marked, and no Allow: \(ClaudeAdapter.visible(text)) for \(mark)") }
  }

  /// Which sessions a rule for the project reaches, as tried with real Claude Code.
  static func reach() {
    let app = App("reach"), before = project
    defer { app.stop(); project = before }
    let whole = "“Bash(npm run build)”, in this whole Git repository and all its worktrees, for you"
    func see(_ name: String, _ words: String?, _ set: (String) -> String) {
      let top = made("reach-" + name)
      project = set(top)
      let (helper, card) = app.ask(request("Bash", #""command":"npm run build""#, suggests(rule())))
      check(card?.always == words && card?.answers == (words == nil ? [.deny, .allow] : [.deny, .allow, .always]), "\(name): \(card?.always ?? "no Always")")
      _ = card.map { app.live.answer($0.id, .deny) }
      _ = wait { helper.ended }
    }
    func git(_ top: String, _ text: String) { FileManager.default.createFile(atPath: top + "/.git", contents: Data(text.utf8)) }
    see("plain", "“Bash(npm run build)”, in sessions started in this folder, for you") { $0 }
    see("repo", whole) { mkdir($0 + "/.git", 0o700); return $0 }
    see("below", whole) { mkdir($0 + "/.git", 0o700); mkdir($0 + "/a", 0o700); return $0 + "/a" }
    see("sign", whole) { mkdir($0 + "/a", 0o700); mkdir($0 + "/a/.git", 0o700); mkdir($0 + "/a/\u{1F3FB}b", 0o700); return $0 + "/a/\u{1F3FB}b" }
    see("worktree", whole) { git($0, "gitdir: /Users/x/main/.git/worktrees/b\n"); return $0 }
    see("submodule", nil) { git($0, "gitdir: ../.git/modules/b\n"); return $0 }
    see("odd", nil) { git($0, "something else"); return $0 }
    see("link", nil) { symlink("/nowhere", $0 + "/.git"); return $0 }
    project = made("reach-user")
    let (helper, card) = app.ask(request("Bash", #""command":"npm run build""#, suggests(rule(place: "userSettings"))))
    check(card?.always == "“Bash(npm run build)”, in every project that uses this Claude Code folder", "a rule for the person's own settings: \(card?.always ?? "none")")
    _ = card.map { app.live.answer($0.id, .deny) }
    _ = wait { helper.ended }
  }

  static func openOnly() {
    let app = App("open")
    defer { app.stop() }
    func none(_ text: String, _ what: String) {
      let (helper, card) = app.ask(text)
      check(card != nil && card!.answers.isEmpty && card!.always == nil, "\(what): Open only")
      check(card.map { !app.live.answer($0.id, .allow) && !app.live.answer($0.id, .deny) && !app.live.answer($0.id, .always) } == true && !helper.ended, "\(what): nothing can be sent")
      app.note(.toolDone)
      check(wait { helper.ended } && helper.output.value == "", "\(what): no answer")
    }
    func command(_ text: String) -> String { request("Bash", #""command":"\#(text)""#) }
    none(command("ls \\u202Egnp.x"), "a character that turns the text around")
    none(command("ls\\u200B"), "one that can't be seen")
    none(command("ls \\u001b[8m"), "a terminal code")
    none(command("ls\\u00a0-l"), "a space that isn't one")
    none(command("ls\\r rm"), "a return without a line")
    none(command("ls" + String(repeating: "\\n", count: 80) + "rm x"), "a part pushed out of sight")
    none(command("ls" + String(repeating: " ", count: 200) + "; rm x"), "a part pushed aside")
    none(command(String(repeating: "a", count: 5000)), "a very long command")
    none(command(String(repeating: "a", count: 9000)), "a cut command")
    none(command(""), "an empty command")
    none(request("Bash", #""command":"ls","dangerouslyDisableSandbox":true"#), "a command outside the sandbox")
    none(request("Bash", #""command":"ls","new_field":1"#), "a value Orbit doesn't know")
    none(request("Bash", #""command":7"#), "a command that isn't text")
    none(request("AskUserQuestion", #""questions":[]"#), "a question")
    none(request("ExitPlanMode", #""plan":"x""#), "a plan")
    none(request("WebFetch", #""url":"https://example.com""#), "a tool the card can't show")
    none(request("mcp__a__b", #""command":"ls""#), "a tool with a familiar field")
    none(request("Write", #""file_path":"/a/\u202Eb","content":"x""#), "a hidden character in a file's name")
    let (_, shown) = app.ask(command("ls \\u202Ex"))
    check(shown?.body == "ls ⟨U+202E⟩x", "a hidden character is shown by its number")
    app.note(.toolDone)
    for version in ["2.1.354", "2.1.3555", "2.2.0", "", nil] {
      app.version.value = version
      none(request(), "version \(version ?? "unknown")")
      let (helper, card) = app.ask(request())
      check(card?.place == (version.map { "Soltro hasn’t been tried with Claude Code “\($0)” yet, so you can only open this." } ?? "Soltro can’t tell which version of Claude Code this is, so you can only open this.") && card?.note?.hasPrefix(card!.place!) == true, "and the card says why: \(card?.place ?? "nothing")")
      app.note(.toolDone)
      _ = wait { helper.ended }
    }
    app.version.value = "2.1.357"
    let (fine, card) = app.ask(request("Bash", #""command":"ls","dangerouslyDisableSandbox":false,"timeout":5,"run_in_background":true"#))
    check(card?.answers == [.deny, .allow], "2.1.357 and harmless values are fine")
    app.locked.value = true
    check(!app.live.answer(card!.id, .allow) && !fine.ended, "a locked screen answers nothing")
    app.locked.value = false
    check(app.live.answer(card!.id, .allow) && wait { fine.ended }, "after unlocking it can")
  }

  static func always() {
    let app = App("always"), before = project
    project = made("always-project")
    defer { app.stop(); project = before }
    let (helper, card) = app.ask(request("Bash", #""command":"npm run build""#, suggests(rule())))
    check(card?.answers == [.deny, .always, .allow] && card?.always == "“Bash(npm run build)”, in sessions started in this folder, for you", "Always names the exact rule and its place")
    check(app.live.answer(card!.id, .always) && wait { helper.ended }, "Always is sent")
    let sent = (decision(helper)?["updatedPermissions"] as? [[String: Any]]) ?? [], rules = sent.first?["rules"] as? [[String: String]]
    check(sent.count == 1 && rules == [["toolName": "Bash", "ruleContent": "npm run build"]] && sent[0]["type"] as? String == "addRules" && sent[0]["behavior"] as? String == "allow" && sent[0]["destination"] as? String == "localSettings" && sent[0].count == 4, "with only the rule that came in")
    let (quoted, tricky) = app.ask(request("Bash", #""command":"echo 'a\\b'""#, suggests(rule(#""ruleContent":"echo 'a\\b'""#, place: "session"))))
    check(tricky?.always == #"“Bash(echo 'a\b')”, for this session"# && app.live.answer(tricky!.id, .always) && wait { quoted.ended }
      && ((decision(quoted)?["updatedPermissions"] as? [[String: Any]])?.first?["rules"] as? [[String: String]])?.first?["ruleContent"] == #"echo 'a\b'"#, "quotes and backslashes survive")
    func without(_ rest: String, _ what: String) {
      let (helper, card) = app.ask(request("Bash", #""command":"npm run build""#, rest))
      check(card?.answers == [.deny, .allow] && card?.always == nil && !app.live.answer(card!.id, .always) && !helper.ended, "\(what): no Always")
      _ = app.live.answer(card!.id, .deny)
      _ = wait { helper.ended }
    }
    without("", "no suggestion")
    without(suggests(rule(place: "projectSettings")), "a rule for everyone in the project, whose place nobody has tried")
    without(suggests(), "an empty one")
    without(suggests(rule(), rule(#""ruleContent":"ls""#)), "two rules")
    without(suggests(rule("")), "a rule for the whole tool")
    without(suggests(rule(behavior: "deny")), "a deny rule")
    without(suggests(rule(place: "elsewhere")), "an unknown place")
    without(suggests(rule(tool: "Read")), "another tool's rule")
    without(suggests(rule(#""ruleContent":"a\u202Eb""#)), "a hidden character")
    for text in [#"x\", for this session. \""#, "x'', for this session", "x\\nfor this session", "x\u{275E}, for this session"] {
      without(suggests(rule(#""ruleContent":"\#(text)""#)), "a rule that could end its quotes, \(text)")
    }
    without(suggests(rule(more: #","extra":1"#)), "an unknown field")
    without(suggests(rule(type: "replaceRules")), "a replacement")
    without(suggests(#"{"type":"setMode","mode":"acceptEdits","destination":"session"}"#), "a mode")
    without(#","permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"a"},{"toolName":"Bash","ruleContent":"b"}],"behavior":"allow","destination":"session"}]"#, "one entry with two rules")
    let (last, mixed) = app.ask(request("Bash", #""command":"npm run build""#, suggests(#"{"type":"setMode","mode":"acceptEdits","destination":"session"}"#, rule())))
    check(mixed?.answers.contains(.always) == true && app.live.answer(mixed!.id, .always) && wait { last.ended } && !(last.output.value ?? "").contains("setMode"), "a mode beside it is never sent back")
  }

  static func ends() {
    let app = App("ends")
    defer { app.stop() }
    for (event, what) in [(ClaudeEvent.toolDone, "the tool ran"), (.tool, "another tool"), (.prompt, "a new prompt"), (.turnDone, "the turn's end"), (.interrupted, "Escape"), (.turnFailed, "an error")] {
      let (helper, card) = app.ask(request())
      check(card != nil, "a card before \(what)")
      app.note(event)
      check(app.live.requests.isEmpty && wait { helper.ended } && helper.output.value == "", "\(what) ends the card, with no answer")
      check(!app.live.answer(card!.id, .allow), "and it can't be answered after")
    }
    let (held, card) = app.ask(request())
    app.note(.waits)
    app.note(.status)
    app.note(.tool) { $0.agent = "a1" }
    app.note(.prompt) { $0.at -= 60_000_000 }
    app.note(.prompt, "elsewhere") { $0.pid = 1 }
    check(app.live.requests.map(\.id) == [card!.id] && !held.ended, "a reminder, a number, a subagent, an older note and another session don't")
    // Answered in the terminal, and Orbit hasn't looked yet: the click itself looks first.
    var message = ClaudeMessage(event: .toolDone, session: "one", at: UInt64(Date().timeIntervalSince1970 * 1_000_000), pid: getppid(), birth: ClaudeHelper.birth(getppid())!)
    message.use = "t"
    let fd = ChatChannel.open(ClaudeChannel.notes(in: app.folder), type: SOCK_DGRAM, with: { connect($0, $1, $2) })!
    send(fd, message.bytes, message.bytes.count, 0)
    close(fd)
    check(!app.live.answer(card!.id, .allow) && app.live.requests.isEmpty && wait { held.ended } && held.output.value == "", "a click just after an answer in the terminal sends nothing")

    // So many notes wait that some may be lost, and one of them could have been the answer in the terminal.
    let (lostHelper, lostCard) = app.ask(request())
    let pile = ChatChannel.open(ClaudeChannel.notes(in: app.folder), type: SOCK_DGRAM, with: { connect($0, $1, $2) })!
    (message.session, message.event) = ("elsewhere", .status)
    var piled = 0
    while piled < 100_000, send(pile, message.bytes, message.bytes.count, MSG_DONTWAIT) > 0 { piled += 1 }
    close(pile)
    check(lostCard != nil && !app.live.answer(lostCard!.id, .allow) && app.live.requests.isEmpty && wait { lostHelper.ended } && lostHelper.output.value == "", "after \(piled) notes at once a click sends nothing, and the card goes")
    (message.session, message.event) = ("one", .toolDone)

    // The helper ends first, as when Claude Code stops it.
    var ask = message
    (ask.event, ask.tool, ask.body, ask.use) = (.asks, "Bash", "ls", nil)
    ask.at = UInt64(Date().timeIntervalSince1970 * 1_000_000)
    let line = app.dial(ask)
    check(app.live.requests.count == 1, "a card for the next request")
    let gone = app.card?.id
    close(line)
    check(wait { app.live.requests.isEmpty } && !app.live.answer(gone!, .allow), "its helper's end ends it")

    let (last, _) = app.ask(request())
    app.note(.ended)
    check(app.live.requests.isEmpty && wait { last.ended } && last.output.value == "", "the session's end too")
    let (switched, before) = app.ask(request(session: "fresh"))
    check(before != nil, "a card before switching off")
    app.hub.showsRunningAgents = false
    check(app.live.requests.isEmpty && wait { switched.ended } && switched.output.value == "" && !app.live.answer(before!.id, .allow), "and switching agents off")
  }

  static func two() {
    let app = App("two")
    defer { app.stop() }
    let (first, one) = app.ask(request())
    let (second, other) = app.ask(request())
    check(one != nil && other != nil && one!.id != other!.id && app.live.requests.map(\.id) == [one!.id, other!.id], "two the same are two cards, oldest first")
    check(app.live.requests.allSatisfy { $0.answers.isEmpty } && !app.live.answer(one!.id, .allow) && !app.live.answer(other!.id, .deny), "both Open only")
    app.note(.toolDone)
    check(app.live.requests.isEmpty && wait { first.ended && second.ended } && first.output.value == "" && second.output.value == "", "and neither answered")
    let (third, card) = app.ask(request())
    check(card?.answers == [.deny, .allow], "the next one is alone again")
    app.note(.waits) { $0.agent = "a1" }
    check(app.live.requests.first?.answers.isEmpty == true && !app.live.answer(card!.id, .allow), "a subagent's prompt beside it: Open only")
    app.note(.toolDone) { $0.agent = "a1" }
    check(app.live.requests.first?.answers.isEmpty == true, "and it stays that way")
    app.note(.turnDone)
    _ = wait { third.ended }

    // Two sessions, each its own process.
    var a = ClaudeMessage(event: .asks, session: "s1", at: UInt64(Date().timeIntervalSince1970 * 1_000_000), pid: getppid(), birth: ClaudeHelper.birth(getppid())!)
    (a.tool, a.body, a.folder, a.root) = ("Bash", "ls one", project, project)
    var b = a
    (b.session, b.pid, b.birth, b.body) = ("s2", getpid(), ClaudeHelper.birth(getpid())!, "ls two")
    let x = app.dial(a), y = app.dial(b)
    let cards = app.live.requests
    check(cards.count == 2 && cards.allSatisfy { $0.answers == [.deny, .allow] } && Set(cards.map(\.session)).count == 2, "two sessions at once can each be answered")
    var got = [UInt8](repeating: 0, count: 4)
    check(app.live.answer(cards.first { $0.body == "ls two" }!.id, .deny) && read(y, &got, 4) == 1 && got[0] == ClaudeAnswer.deny.rawValue, "the answer goes to its own")
    check(read(x, &got, 4) == -1 && errno == EAGAIN && app.live.requests.map(\.body) == ["ls one"], "and only there")
    close(x); close(y)
  }

  /// A command's time counts from the answer. What nobody knows has no time.
  static func times() {
    let app = App("times"), list = AgentCommandList()
    defer { app.stop() }
    func start(_ id: String, _ body: String, ago: TimeInterval = 0) {
      app.note(.tool) { $0.use = id; $0.action = "Run it"; $0.body = body; $0.at -= UInt64(ago * 1_000_000) }
    }
    func end(_ id: String, took: Int? = nil) {
      let text = #"{"session_id":"one","cwd":"\#(project)","hook_event_name":"PostToolUse","tool_name":"Bash","tool_use_id":"\#(id)"\#(took.map { #","duration_ms":\#($0)"# } ?? "")}"#
      let read = (try? ClaudeInput.hook(ClaudeInput(Array(text.utf8)), at: 20, pid: 500, birth: 10)) ?? nil
      app.note(.toolDone) { $0.use = read?.use; $0.took = read?.took }
    }
    func one(_ id: String) -> AgentCommand? { app.commands.first { $0.id == id } }
    func said(_ id: String) -> String {
      list.show(one(id).map { [$0] } ?? [], at: Date(), activity: 0)
      return list.subviews.compactMap { $0.accessibilityLabel() == "Commands" ? $0.accessibilityValue() as? String : nil }.joined()
    }
    func ask(_ body: String) -> (Helper, AgentRequest?) { app.ask(request("Bash", #""command":"\#(body)""#)) }
    app.note(.prompt) { $0.at -= 60_000_000 } // before all of its commands

    start("a", "./quick", ago: 5)
    let (first, card) = ask("./quick")
    check(one("a").map { $0.asked && $0.time(at: Date()) == nil } == true && said("a") == "Command runs", "while you are asked, no time: \(said("a"))")
    settle(1.1)
    check(card.map { app.live.answer($0.id, .allow) } == true && wait { first.ended }, "Allow")
    check(one("a")?.time(at: Date()).map { $0 < 1 } == true, "it runs from the answer: \(one("a")?.time(at: Date()) ?? -1)")
    end("a")
    check(one("a").map { $0.ended!.timeIntervalSince($0.started) > 5 } == true && said("a") == "OK after 0s: ./quick", "one that ends at once took 0s: \(said("a"))")

    start("b", "./there", ago: 5)
    let (second, _) = ask("./there")
    end("b")
    check(wait { second.ended } && one("b")?.ended != nil && said("b") == "OK: ./there", "answered in the terminal: no time: \(said("b"))")
    start("c", "./told", ago: 5)
    let (third, _) = ask("./told")
    end("c", took: 2300)
    check(wait { third.ended } && said("c") == "OK after 2s: ./told", "unless Claude Code says how long it ran: \(said("c"))")
    start("d", "./free", ago: 5)
    check(one("d")?.asked == false && said("d") == "Command runs for 5s", "one nobody was asked about runs from its start: \(said("d"))")
    end("d")
    check(said("d") == "OK after 5s: ./free", "and ends with it: \(said("d"))")

    // Its own note can come after its prompt, and a prompt can come without its words.
    let (late, lateCard) = ask("./late")
    start("e", "./late", ago: 5)
    check(one("e")?.asked == true && one("e")?.time(at: Date()) == nil, "a note behind its prompt")
    check(lateCard.map { app.live.answer($0.id, .allow) } == true && wait { late.ended } && one("e")?.time(at: Date()).map { $0 < 1 } == true, "still counts from the answer")
    app.note(.waits)
    check(one("e")?.time(at: Date()) != nil, "a reminder changes nothing for one that had its answer")
    start("f", "./unseen")
    app.note(.waits)
    check(one("f").map { $0.asked && $0.time(at: Date()) == nil } == true, "a prompt Orbit never saw: no time")
    end("e"); end("f")
    start("g", "./twin"); start("h", "./twin")
    let (twin, twinCard) = ask("./twin")
    check(twinCard.map { app.live.answer($0.id, .allow) } == true && wait { twin.ended } && [one("g"), one("h")].allSatisfy { $0 != nil && $0?.time(at: Date()) == nil }, "two that read the same: nobody knows which, so no time")
    end("g"); end("h")
    start("i", "./both"); start("j", "./free")
    let (both, _) = ask("./both")
    check(one("i")?.asked == true && one("j")?.asked == false, "only the one that is asked about waits")
    app.note(.turnDone)
    _ = wait { both.ended }
  }

  static func late() {
    // The app's side is made up here: it answers twice, wrongly, or not at all.
    func run(_ reply: [UInt8]?) -> Helper {
      let folder = folder("late-" + UUID().uuidString.prefix(4)), notes = ClaudeDoor(folder, ClaudeChannel.notes(in: folder), SOCK_DGRAM, room: 1 << 16)!
      let door = ClaudeDoor(folder, ClaudeChannel.requests(in: folder), SOCK_STREAM, room: 0)!
      let helper = Helper(request(), folder)
      var fd: Int32 = -1
      _ = wait { if fd < 0 { fd = accept(door.fd, nil, nil) }; return fd >= 0 }
      settle(0.03)
      if let reply { send(fd, reply, reply.count, 0) }
      close(fd)
      _ = wait { helper.ended }
      notes.close(); door.close()
      return helper
    }
    check(decision(run([3]))?["behavior"] as? String == "allow", "one good answer")
    check(run([3, 3]).output.value == "", "a doubled answer is none")
    check(run([3, 1]).output.value == "", "nor is yes and no")
    check(run([0]).output.value == "" && run([9]).output.value == "" && run([255]).output.value == "", "nor an unknown one")
    check(run([2]).output.value == "", "nor Always without a rule")
    check(run(nil).output.value == "", "nor a closed line, as when Orbit quits or crashes")
    let slow = App("slow")
    defer { slow.stop() }
    let (helper, _) = slow.ask(request())
    settle(0.6)
    check(!helper.ended, "a slow Orbit gives no answer by itself")
  }

  static func strangers() {
    let app = App("strangers")
    defer { app.stop() }
    let fooled = Helper(request(), app.folder, isApp: false)
    check(wait { fooled.ended } && fooled.output.value == "", "a helper that doesn't know the app asks nothing")
    settle()
    check(app.live.requests.isEmpty, "and shows no card")
    app.trusted.value = false
    let (stranger, card) = app.ask(request())
    check(card == nil && wait { stranger.ended } && stranger.output.value == "", "a caller Orbit doesn't know gets no card")
    app.trusted.value = true
    func send(_ bytes: [UInt8]) -> Int32 {
      let fd = ChatChannel.open(ClaudeChannel.requests(in: app.folder), with: { connect($0, $1, $2) })!
      Darwin.send(fd, bytes, bytes.count, 0)
      settle(0.05)
      return fd
    }
    func isShut(_ fd: Int32) -> Bool {
      var room = [UInt8](repeating: 0, count: 4)
      return wait(1) { read(fd, &room, 4) == 0 }
    }
    var good = ClaudeMessage(event: .asks, session: "one", at: UInt64(Date().timeIntervalSince1970 * 1_000_000), pid: getppid(), birth: ClaudeHelper.birth(getppid())!)
    (good.tool, good.body, good.folder, good.root) = ("Bash", "ls", project, project)
    let frame = withUnsafeBytes(of: UInt32(good.bytes.count).littleEndian, Array.init) + good.bytes
    for (bytes, what) in [([0, 0, 0, 0], "no length"), ([255, 255, 255, 255], "a huge one"), ([4, 0, 0, 0, 1, 2, 3, 4], "nonsense"), (frame + [0], "more than one message"), (frame + frame, "two requests")] as [([UInt8], String)] {
      let fd = send(bytes)
      check(isShut(fd) && app.live.requests.isEmpty, "\(what) is shut out")
      close(fd)
    }
    var other = good
    other.event = .prompt
    other.tool = nil
    let wrong = send(withUnsafeBytes(of: UInt32(other.bytes.count).littleEndian, Array.init) + other.bytes)
    check(isShut(wrong), "an ordinary event doesn't come this way")
    close(wrong)
    var stale = good
    stale.at -= 5_000_000
    app.note(.prompt)
    let behind = app.dial(stale)
    check(app.live.requests.isEmpty && isShut(behind), "a request older than the session's last event shows nothing")
    close(behind)
    let half = send(Array(frame.prefix(20)))
    check(app.live.requests.isEmpty && !isShut(half), "half a request waits, unseen")
    var idle: [Int32] = [half]
    for _ in 0..<(ClaudeAdapter.requestLimit + 8) { idle.append(send([9])) }
    let (helper, real) = app.ask(request())
    check(real != nil && app.live.answer(real!.id, .allow) && wait { helper.ended }, "and any number of them can't crowd out a real one")
    idle.forEach { close($0) }
    // The same lane never lets a note in, nor the notes a request.
    let fd = ChatChannel.open(ClaudeChannel.notes(in: app.folder), type: SOCK_DGRAM, with: { connect($0, $1, $2) })!
    Darwin.send(fd, good.bytes, good.bytes.count, 0)
    close(fd)
    app.poll()
    check(app.live.requests.isEmpty, "a request left as a note is no request")
  }

  static func away() {
    let app = App("quit")
    let (helper, card) = app.ask(request())
    check(card != nil, "a card before Orbit quits")
    app.stop()
    check(wait { helper.ended } && helper.output.value == "" && app.live.requests.isEmpty, "quitting leaves the prompt to Claude Code")
    let after = Helper(request(), app.folder)
    check(wait { after.ended } && after.output.value == "", "with Orbit away the helper just ends")
    let empty = Helper(request(), "/nowhere")
    check(wait { empty.ended } && empty.output.value == "", "also when Orbit never ran")
  }

  static func privacy() {
    let app = App("privacy")
    defer { app.stop() }
    app.hub.update { $0.shake = .firm }
    let saved = app.defaults.data(forKey: "OrbitWorkspace.v1")
    let (helper, card) = app.ask(request("Bash", #""command":"secret-command --now""#))
    check(card?.body == "secret-command --now", "the card has it")
    check(app.defaults.data(forKey: "OrbitWorkspace.v1") == saved, "the saved record hasn't")
    app.hub.update { $0.shake = .gentle }
    let whole = "\(app.defaults.persistentDomain(forName: app.name) ?? [:])", record = String(decoding: app.defaults.data(forKey: "OrbitWorkspace.v1") ?? Data(), as: UTF8.self)
    check(!whole.contains("secret-") && !record.contains("secret-") && !record.isEmpty, "not even while the card is open")
    let files = (FileManager.default.enumerator(atPath: app.folder)?.allObjects as? [String]) ?? []
    check(Set(files) == ["notes.sock", "ask.sock"], "and no file holds it: \(files.count) in the folder")
    app.hub.showsAgentProjects = false
    app.poll()
    app.note(.waits)
    check(app.card != nil && app.card?.project == nil, "with folder names off the card has none")
    _ = app.live.answer(card!.id, .deny)
    _ = wait { helper.ended }
  }
}
