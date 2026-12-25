import AppKit

/// Connect and Disconnect on many shapes of settings.json, in made-up folders of this run only.
@main @MainActor
enum ClaudeConnectAppProbe {
  static var passed = 0, failures = 0
  static let helper = "/Applications/Orbit.app/Contents/MacOS/agents-helper"

  static func check(_ ok: Bool, _ what: String) {
    if ok { passed += 1 } else { failures += 1; print("MISS " + what) }
  }

  static func folder(_ contents: String?) -> URL {
    let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]! + "/claude-" + UUID().uuidString.prefix(8), isDirectory: true)
    try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    if let contents { try! Data(contents.utf8).write(to: file(folder)) }
    return folder
  }
  static func file(_ folder: URL) -> URL { folder.appendingPathComponent("settings.json") }
  static func text(_ folder: URL) -> String { (try? String(contentsOf: file(folder), encoding: .utf8)) ?? "none" }
  static func object(_ text: String) -> NSDictionary? { (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? NSDictionary }
  static func names(_ folder: URL) -> Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []) }
  static func suite() -> UserDefaults { UserDefaults(suiteName: "orbit-claude-connect-" + UUID().uuidString)! }
  static func trouble(_ body: () throws -> Void) -> ClaudeConnect.Trouble? {
    do { try body(); return nil } catch { return error as? ClaudeConnect.Trouble }
  }

  static func main() throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    try shapes()
    try added()
    try statusLine()
    try tokens()
    try refusals()
    try files()
    try state()
    try theirs()
    print("CHECKS \(passed) passed, \(failures) missed")
    guard failures == 0 else { exit(1) }
    print("PASS connect and disconnect leave everything else as it was")
  }

  static let mine = #"{"type":"command","command":"say.sh"}"#
  static let all: [(String, String)] = [
    ("an empty object", "{}"), ("an empty object with a line end", "{}\n"), ("a spread empty object", "{\n}\n"),
    ("other settings", "{\n  \"model\": \"opus\",\n  \"env\": { \"A\": \"1\" }\n}\n"),
    ("one line", #"{"model":"opus","permissions":{"allow":["Bash(ls:*)"]}}"#),
    ("four spaces", "{\n    \"model\": \"opus\"\n}\n"), ("tabs", "{\n\t\"model\": \"opus\"\n}\n"), ("Windows line ends", "{\r\n  \"model\": \"opus\"\r\n}\r\n"),
    ("odd numbers and escapes", #"{ "a": 1.50, "b": 1e3, "c": "\u00e9\/", "d": 12345678901234567890, "é": [ ] }"#),
    ("hooks of another event", "{\n  \"hooks\": {\n    \"PreCompact\": [\n      { \"hooks\": [\(mine)] }\n    ]\n  }\n}\n"),
    ("hooks of the same events", "{\n  \"hooks\": {\n    \"Stop\": [\n      {\n        \"hooks\": [\n          \(mine)\n        ]\n      }\n    ],\n    \"PreToolUse\": [ { \"matcher\": \"Bash\", \"hooks\": [\(mine)] } ]\n  },\n  \"model\": \"opus\"\n}\n"),
    ("all of them on one line", #"{"hooks":{"PermissionRequest":[{"hooks":[\#(mine)]}],"SessionEnd":[{"hooks":[\#(mine)]}]}}"#),
    ("a status line", "{\n  \"statusLine\": {\n    \"type\": \"command\",\n    \"command\": \"~/.claude/line.sh\",\n    \"padding\": 0,\n    \"refreshInterval\": 5\n  }\n}\n"),
    ("a status line with quotes", #"{"statusLine":{"type":"command","command":"jq -r '\"[\\(.model.display_name)]\" + \"é $HOME\"' | sed 's/a/'\\''/'"},"x":1}"#),
    ("a status line spelled its own way", #"{"statusLine":{"type":"command","command":"\u001b[1m ~\/line.sh \u0026 \u00e9"}}"#), ("a status line with nothing in it", #"{"statusLine":{"type":"command","command":""}}"#),
    ("empty hooks", #"{ "hooks": { }, "env": {  } }"#), ("an event with an empty list", "{\n  \"hooks\": {\n    \"Stop\": [ ],\n    \"SessionEnd\": [\n    ]\n  }\n}"),
    ("another app's helper", #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/Applications/Other.app/Contents/MacOS/agents-helper","args":["hook"]}]}]},"statusLine":{"type":"command","command":"'/Applications/Other.app/Contents/MacOS/agents-helper' status 'x'"}}"#),
    ("a wide file", "{\(( 0..<500).map { "\"k\($0)\": \($0)" }.joined(separator: ", "))}"),
  ]

  static func shapes() throws {
    for (what, before) in all {
      let folder = folder(before), connect = ClaudeConnect(defaults: suite(), helper: helper)
      let change = try connect.change(folder, connect: true)
      check(text(folder) == before && names(folder) == ["settings.json"] && connect.folders.isEmpty, "\(what): looking writes nothing")
      try connect.apply(change)
      let after = object(text(folder))
      check(after != nil && connect.state(folder) == .on && connect.folders.map(\.path) == [folder.path], "\(what): connected")
      let hooks = after?["hooks"] as? [String: [[String: Any]]] ?? [:]
      check(ClaudeSettings.events.allSatisfy { event in
        hooks[event.name]?.filter { (($0["hooks"] as? [[String: Any]])?.first?["command"] as? String) == helper }.count == 1
      }, "\(what): each event has Orbit once")
      let old = object(before)!
      check(old.allKeys.allSatisfy { key in ["hooks", "statusLine", "env"].contains(key as! String) || (after![key] as? NSObject) == (old[key] as? NSObject) }, "\(what): other settings are the same")
      let env = after?["env"] as? [String: String] ?? [:]
      check(change.counts && env["CLAUDE_CODE_ENABLE_TELEMETRY"] == "1" && env["OTEL_LOGS_EXPORTER"] == "otlp" && (old["env"] as? [String: String] ?? [:]).allSatisfy { env[$0.key] == $0.value }, "\(what): tokens come here, beside the person's own variables")
      for (name, groups) in old["hooks"] as? [String: [NSDictionary]] ?? [:] {
        check(Array((after!["hooks"] as! [String: [NSDictionary]])[name]!.prefix(groups.count)) == groups, "\(what): the person's own \(name) hooks are first and whole")
      }
      let twice = try connect.change(folder, connect: true)
      check(twice.text.isEmpty, "\(what): connecting twice changes nothing")
      try connect.apply(connect.change(folder, connect: false))
      if text(folder) != before { print("INFO \(what) was \(before.prefix(200)) and is \(text(folder).prefix(200))") }
      check(object(text(folder)) == old && text(folder) == before, "\(what): disconnected, it's the same text")
      check(connect.state(folder) == .off && connect.folders.isEmpty, "\(what): and off")
    }
  }

  static func added() throws {
    let folder = folder("{\n  \"model\": \"opus\"\n}\n"), connect = ClaudeConnect(defaults: suite(), helper: helper)
    let change = try connect.change(folder, connect: true)
    let lines = change.text.split(separator: "\n")
    check(lines.filter { $0.hasPrefix("+") }.count >= ClaudeSettings.events.count && change.text.contains(helper), "the text shows what comes")
    try connect.apply(change)
    check(change.text.split(separator: "\n").filter { $0.hasPrefix("+ ") }.allSatisfy { text(folder).contains($0.dropFirst(2)) }, "and that is what's written")
    let hooks = object(text(folder))?["hooks"] as? [String: [[String: Any]]] ?? [:]
    func handler(_ name: String) -> [String: Any] { (hooks[name]?.first?["hooks"] as? [[String: Any]])?.first ?? [:] }
    check(handler("PreToolUse")["async"] as? Bool == true && handler("PostToolUse")["async"] as? Bool == true && handler("UserPromptSubmit")["async"] as? Bool == true, "Claude Code never waits for an ordinary event")
    check(handler("PermissionRequest")["async"] == nil && handler("PermissionRequest")["timeout"] as? Int == 3600 && handler("SessionEnd")["async"] == nil, "only a request and the end are waited for")
    check(hooks["Notification"]?.first?["matcher"] as? String != nil, "and few reminders are followed")

    // The person works on the file after connecting.
    let edited = text(folder).replacingOccurrences(of: "\"model\": \"opus\"", with: "\"model\": \"haiku\",\n  \"new\": true")
    try Data(edited.utf8).write(to: file(folder))
    try connect.apply(connect.change(folder, connect: false))
    check(text(folder) == "{\n  \"model\": \"haiku\",\n  \"new\": true\n}\n", "later edits stay when Orbit goes")
    // Orbit in another place: the old lines go, the new ones come.
    try connect.apply(connect.change(folder, connect: true))
    let moved = ClaudeConnect(defaults: suite(), helper: "/Users/x/My Apps/It's Orbit.app/Contents/MacOS/agents-helper")
    try moved.apply(moved.change(folder, connect: true))
    check(!text(folder).contains(helper) && moved.state(folder) == .on, "an Orbit that has moved leaves no old lines")
    try moved.apply(moved.change(folder, connect: false))
    check(text(folder) == "{\n  \"model\": \"haiku\",\n  \"new\": true\n}\n", "nor its own")
  }

  static func statusLine() throws {
    let old = #"jq -r '.model' | sed 's/é "x"/$HOME/'; echo \\"#
    let folder = folder(#"{"statusLine":{"type":"command","command":\#(ClaudeSettings.quoted(old)),"padding":2}}"#), connect = ClaudeConnect(defaults: suite(), helper: helper)
    try connect.apply(connect.change(folder, connect: true))
    let line = object(text(folder))?["statusLine"] as? [String: Any], command = line?["command"] as? String ?? ""
    check(line?["padding"] as? Int == 2 && command.hasPrefix("'\(helper)' orbit-status "), "the status line keeps its other settings")
    check(ClaudeSettings.wrapped(command)?.then == old, "and holds the person's own command whole")
    check(ClaudeSettings.wrapped(old) == nil && ClaudeSettings.wrapped("'\(helper)' orbit-status 'a' 'b'") == nil && ClaudeSettings.wrapped("'\(helper)' status 'a'") == nil && ClaudeSettings.wrapped("'/x/agents-helper' orbit-status") == nil && ClaudeSettings.wrapped("") == nil, "only Orbit's own is taken for Orbit's")
    // To Swift a quote and a mark on it are one other character. To the shell the quote is still there.
    for text in ["'\u{301}", "printf 'a'\u{1F3FB}; b", "it'\u{200D}'s", "'\u{FE0F}' '", " \u{301}b ' \u{301}", "\\'\u{301}'"] {
      let back = ClaudeSettings.wrapped(ClaudeSettings.shell(helper) + " orbit-status " + ClaudeSettings.shell(text))?.then
      check(back.map { Array($0.utf8) } == Array(text.utf8), "comes back byte for byte: \(text)")
      // One word for the shell: between single quotes, and each of its own as '\'' whatever stands on it.
      let word: [UInt8] = [39] + text.utf8.flatMap { (byte: UInt8) -> [UInt8] in byte == 39 ? [39, 92, 39, 39] : [byte] } + [39]
      check(Array(ClaudeSettings.shell(text).utf8) == word, "one word for a shell: \(text)")
    }
    for line in ["'a'é'", "'a'b", "'a"] {
      check(ClaudeSettings.wrapped(ClaudeSettings.shell(helper) + " orbit-status " + line) == nil, "a line that Orbit never writes isn't its own: \(line)")
    }
    // The person changes the line while connected: Orbit's part is gone, and theirs stays.
    let own = text(folder).replacingOccurrences(of: ClaudeSettings.quoted(command), with: "\"mine.sh\"")
    try Data(own.utf8).write(to: file(folder))
    try connect.apply(connect.change(folder, connect: false))
    check(text(folder) == #"{"statusLine":{"type":"command","command":"mine.sh","padding":2}}"#, "a line the person wrote since is left alone")
  }

  static func tokens() throws {
    let defaults = suite(), connect = ClaudeConnect(defaults: defaults, helper: helper)
    for own in [#"{"env":{"CLAUDE_CODE_ENABLE_TELEMETRY":"1"}}"#, #"{"env":{"OTEL_EXPORTER_OTLP_ENDPOINT":"https://example.com"}}"#, #"{"env":{"OTEL_LOGS_EXPORTER":"none"}}"#] {
      let folder = folder(own), change = try connect.change(folder, connect: true)
      try connect.apply(change)
      check(!change.counts && object(text(folder))?["env"] as? NSDictionary == object(own)?["env"] as? NSDictionary, "telemetry the person set up is left alone")
      try connect.apply(connect.change(folder, connect: false))
      check(text(folder) == own, "also when Orbit goes")
    }
    let one = folder(#"{"env":{"A":"1"}}"#), two = folder("{}")
    try connect.apply(connect.change(one, connect: true))
    try connect.apply(connect.change(two, connect: true))
    func endpoint(_ folder: URL) -> String? { (object(text(folder))?["env"] as? [String: String])?["OTEL_EXPORTER_OTLP_LOGS_ENDPOINT"] }
    check(endpoint(one) != nil && endpoint(one) == endpoint(two) && endpoint(one)!.hasPrefix("http://127.0.0.1:"), "both folders send to one place on this Mac")
    let more = text(one).replacingOccurrences(of: #""A":"1""#, with: #""A":"1","OTEL_METRICS_EXPORTER":"console""#)
    try Data(more.utf8).write(to: file(one))
    try connect.apply(connect.change(one, connect: false))
    check(object(text(one))?["env"] as? [String: String] == ["A": "1", "OTEL_METRICS_EXPORTER": "console", "CLAUDE_CODE_ENABLE_TELEMETRY": "1"], "telemetry the person added since keeps working")
    try connect.apply(connect.change(two, connect: false))
    check(text(two) == "{}", "and nothing of Orbit's stays")
    check(trouble { _ = try connect.change(folder(#"{"env":[]}"#), connect: true) } == .unreadable, "variables that are a list are refused")
  }

  static func refusals() throws {
    let connect = ClaudeConnect(defaults: suite(), helper: helper)
    for (what, bad) in [("half a file", "{\"a\": "), ("a comment", "{ // mine\n }"), ("a comma too many", "{\"a\": 1,}"), ("a list", "[]"), ("a word", "true"), ("a name twice", #"{"a":1,"a":2}"#),
                        ("hooks twice", #"{"hooks":{},"hooks":{}}"#), ("hooks that are a list", #"{"hooks":[]}"#), ("an event that isn't a list", #"{"hooks":{"Stop":{}}}"#),
                        ("a status line of another kind", #"{"statusLine":{"type":"other","command":"x"}}"#), ("a status line that's text", #"{"statusLine":"x"}"#)] {
      let folder = folder(bad)
      check(trouble { _ = try connect.change(folder, connect: true) } == .unreadable && text(folder) == bad && names(folder).count == 1, "\(what) is refused and left alone")
    }
    let odd = folder(nil)
    try Data([0x7B, 0x22, 0xFF, 0x22, 0x3A, 0x31, 0x7D]).write(to: file(odd))
    check(trouble { _ = try connect.change(odd, connect: true) } == .unreadable, "bytes that aren't text are refused")
    check(trouble { _ = try connect.change(URL(fileURLWithPath: "/nowhere/at/all"), connect: true) } == .noFolder, "so is a folder that isn't there")
    let asFolder = folder(nil)
    try FileManager.default.createDirectory(at: file(asFolder), withIntermediateDirectories: false)
    check(trouble { _ = try connect.change(asFolder, connect: true) } == .unreadable, "and a settings.json that's a folder")

    let folder = folder(#"{"a":1}"#), change = try connect.change(folder, connect: true)
    try Data(#"{"a":2}"#.utf8).write(to: file(folder))
    check(trouble { try connect.apply(change) } == .changed && text(folder) == #"{"a":2}"# && names(folder) == ["settings.json"], "a file that has changed since is left alone")
    let fresh = ClaudeConnectAppProbe.folder(nil), first = try connect.change(fresh, connect: true)
    try Data("{}".utf8).write(to: file(fresh))
    check(trouble { try connect.apply(first) } == .changed && text(fresh) == "{}", "so is one that has come since")
    check(connect.folders.isEmpty, "none of them counts as connected")
    let locked = ClaudeConnectAppProbe.folder(#"{"a":1}"#), wanted = try connect.change(locked, connect: true)
    chmod(locked.path, 0o500)
    check(trouble { try connect.apply(wanted) } == .failed && text(locked) == #"{"a":1}"# && connect.folders.isEmpty, "a folder that can't be written says so")
    chmod(locked.path, 0o700)
  }

  static func files() throws {
    let connect = ClaudeConnect(defaults: suite(), helper: helper), manager = FileManager.default
    func mode(_ url: URL) -> Int? { (try? manager.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int }
    let folder = folder(#"{"a":1}"#)
    chmod(file(folder).path, 0o640)
    try connect.apply(connect.change(folder, connect: true))
    let backup = folder.appendingPathComponent("settings.json.before-orbit")
    check(names(folder) == ["settings.json", "settings.json.before-orbit"] && (try? String(contentsOf: backup, encoding: .utf8)) == #"{"a":1}"#, "the file as it was is kept beside it, and nothing else")
    check(mode(file(folder)) == 0o600 && mode(backup) == 0o600, "both are the person's only")

    let home = ClaudeConnectAppProbe.folder(#"{"a":1}"#), linked = ClaudeConnectAppProbe.folder(nil)
    try manager.createSymbolicLink(at: file(linked), withDestinationURL: file(home))
    try connect.apply(connect.change(linked, connect: true))
    check((try? manager.destinationOfSymbolicLink(atPath: file(linked).path)) != nil && connect.state(home) == .on, "a linked file stays a link")
    try connect.apply(connect.change(linked, connect: false))
    check(text(home) == #"{"a":1}"#, "and comes back the same")

    let none = ClaudeConnectAppProbe.folder(nil)
    try connect.apply(connect.change(none, connect: false))
    check(names(none).isEmpty, "disconnecting where nothing is makes no file")
    try connect.apply(connect.change(none, connect: true))
    check(mode(file(none)) == 0o600 && object(text(none)) != nil && names(none) == ["settings.json"], "a new file is the person's only")
  }

  /// What is the person's own comes back byte for byte, and nothing of theirs is written over.
  static func theirs() throws {
    let manager = FileManager.default
    func new() -> ClaudeConnect { ClaudeConnect(defaults: suite(), helper: helper) }
    func contents(_ folder: URL, _ name: String) -> String? { try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }
    func round(_ before: String, _ edit: (String) -> String = { $0 }) throws -> String {
      let folder = ClaudeConnectAppProbe.folder(before), connect = new()
      try connect.apply(connect.change(folder, connect: true))
      try Data(edit(text(folder)).utf8).write(to: file(folder))
      try connect.apply(connect.change(folder, connect: false))
      return text(folder)
    }
    for before in ["", " \n"] { check(try round(before) == before, "an empty file stays empty") }
    // The person also changed something else since, so the copy from before can't just come back.
    for (what, body) in [("a status line's spelling", #""statusLine":{"type":"command","command":"\u001b[1m ~\/line.sh \u0026 \u00e9"}"#), ("empty hooks", #""hooks": { }"#), ("an empty list", #""hooks": {"Stop":[ ], "Mine": [  ]}"#), ("empty variables", #""env": {  }"#), ("all three", #""env":{},"hooks":{"Stop":[]},"statusLine":{"type":"command","command":"a\/b"}"#)] {
      let after = try round(#"{"model":"a",\#(body)}"#) { $0.replacingOccurrences(of: #""model":"a""#, with: #""model":"b""#) }
      check(after == #"{"model":"b",\#(body)}"#, "\(what) comes back beside a later change: \(after)")
    }

    // Copies.
    let folder = ClaudeConnectAppProbe.folder(#"{"a":1}"#), connect = new()
    try Data("the person's own".utf8).write(to: folder.appendingPathComponent("settings.json.before-orbit"))
    try connect.apply(connect.change(folder, connect: true))
    check(contents(folder, "settings.json.before-orbit") == "the person's own" && contents(folder, "settings.json.before-orbit-2") == #"{"a":1}"#, "a file with the copy's name stays, and the copy gets another")
    try connect.apply(connect.change(folder, connect: false))
    check(text(folder) == #"{"a":1}"# && contents(folder, "settings.json.before-orbit-2") == #"{"a":1}"# && names(folder).count == 3, "Disconnect leaves the copy as it was, and makes no other")
    try connect.apply(connect.change(folder, connect: true))
    try connect.apply(connect.change(folder, connect: true))
    check(names(folder).count == 3, "the same file again needs no new copy")
    try connect.apply(connect.change(folder, connect: false))
    try Data(#"{"a":2}"#.utf8).write(to: file(folder))
    try connect.apply(connect.change(folder, connect: true))
    check(contents(folder, "settings.json.before-orbit-2") == #"{"a":1}"# && contents(folder, "settings.json.before-orbit-3") == #"{"a":2}"#, "another one does, beside the old")
    try Data("changed".utf8).write(to: folder.appendingPathComponent("settings.json.before-orbit-3"))
    try connect.apply(connect.change(folder, connect: false))
    check(text(folder) == #"{"a":2}"#, "a copy that someone has changed is never put back")
    let trap = ClaudeConnectAppProbe.folder(#"{"a":1}"#), target = trap.appendingPathComponent("target")
    try Data(#"{"a":1}"#.utf8).write(to: target)
    symlink(target.path, trap.appendingPathComponent("settings.json.before-orbit").path)
    let other = new()
    try other.apply(other.change(trap, connect: true))
    check(contents(trap, "target") == #"{"a":1}"# && contents(trap, "settings.json.before-orbit-2") == #"{"a":1}"#, "nor is a link with that name followed")

    // Read-only.
    let shut = ClaudeConnectAppProbe.folder(#"{"a":1}"#), third = new()
    chmod(file(shut).path, 0o444)
    let no = trouble { try third.apply(third.change(shut, connect: true)) }
    check(no == .readOnly && no?.words.contains("read-only") == true && text(shut) == #"{"a":1}"# && names(shut) == ["settings.json"] && third.folders.isEmpty, "a read-only file is left alone, and Orbit says why")
    check(trouble { _ = try third.change(shut, connect: true) } == .readOnly, "already before the change is shown")
    chmod(file(shut).path, 0o644)
    let wanted = try third.change(shut, connect: true)
    chmod(file(shut).path, 0o444)
    check(trouble { try third.apply(wanted) } == .readOnly && text(shut) == #"{"a":1}"#, "also one that became so since")
    chmod(file(shut).path, 0o644)
    try third.apply(wanted)
    chmod(file(shut).path, 0o400)
    let on = text(shut)
    check(trouble { try third.apply(third.change(shut, connect: false)) } == .readOnly && text(shut) == on && third.folders.count == 1, "Disconnect too, and it stays listed")

    // Someone put a handler of their own beside Orbit's.
    let shared = ClaudeConnectAppProbe.folder(#"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"\#(helper)","args":["orbit-hook"]},{"type":"command","command":"mine"}]}]}}"#), fourth = new()
    try fourth.apply(fourth.change(shared, connect: false))
    check(text(shared) == #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"mine"}]}]}}"#, "a handler beside Orbit's stays: \(text(shared))")

    // Two folders, one file.
    let home = ClaudeConnectAppProbe.folder(#"{"a":1}"#), linked = ClaudeConnectAppProbe.folder(nil), apart = ClaudeConnectAppProbe.folder("{}"), both = new()
    try manager.createSymbolicLink(at: file(linked), withDestinationURL: file(home))
    for one in [home, linked, apart] { try both.apply(both.change(one, connect: true)) }
    check(both.folders.count == 3, "three folders, two files")
    let change = try both.change(linked, connect: false)
    check(change.also.map(\.path) == [home.path] && change.note?.hasPrefix("“") == true && change.note?.contains("/\(home.lastPathComponent)” uses") == true, "the change says which other folder goes with it: \(change.note ?? "nothing")")
    try both.apply(change)
    check(both.folders.map(\.path) == [apart.path] && text(home) == #"{"a":1}"# && both.state(home) == .off, "and both are off, with the file as it was")
    check(try both.change(apart, connect: false).note == nil, "a folder of its own goes alone")

    let sly = home.deletingLastPathComponent().appendingPathComponent("x\" is off.\nOrbit checked \"" + UUID().uuidString.prefix(4)), pair = new()
    try manager.createDirectory(at: sly, withIntermediateDirectories: true)
    try manager.createSymbolicLink(at: file(sly), withDestinationURL: file(home))
    for one in [home, sly] { try pair.apply(pair.change(one, connect: true)) }
    let note = try pair.change(home, connect: false).note
    check(note?.contains("/x⟨U+22⟩ is off.⟨U+A⟩Orbit checked ⟨U+22⟩") == true && note?.contains("\n") == false && note?.contains("\"") == false, "a folder's name can't end its quotes: \(note ?? "nothing")")

    // Only the lines that change are shown.
    let windows = ClaudeConnectAppProbe.folder("{\r\n  \"key\": \"private\",\r\n  \"model\": \"opus\"\r\n}\r\n"), last = new()
    check(try !last.change(windows, connect: true).text.contains("private"), "with Windows line ends too")
    check(ClaudeConnect.explanation.contains { $0.contains("Disconnect before you delete Soltro") }, "the words say to disconnect before deleting Orbit")
  }

  static func state() throws {
    let defaults = suite(), connect = ClaudeConnect(defaults: defaults, helper: helper), one = folder("{}"), two = folder("{}")
    var changes = 0
    connect.onChange = { changes += 1 }
    check(connect.adapter { true } == nil, "with nothing connected there is no adapter, and no socket")
    try connect.apply(connect.change(one, connect: true))
    check(connect.adapter { true } != nil && changes == 1, "the first folder starts it")
    try connect.apply(connect.change(two, connect: true))
    check(changes == 1 && ClaudeConnect(defaults: defaults, helper: helper).folders.count == 2, "a second folder shares it, and both are remembered")
    try connect.apply(connect.change(one, connect: false))
    check(changes == 1, "one of two can go")
    try connect.apply(connect.change(two, connect: false))
    check(changes == 2 && connect.adapter { true } == nil, "the last one ends it")
    try Data("{".utf8).write(to: file(one))
    check(connect.state(one) == .unreadable && connect.state(folder(nil)) == .off, "the state is what the file says")
    check(ClaudeConnect.explanation.allSatisfy { !$0.isEmpty }, "there are words for the person")
    check(ClaudeConnect.explanation.contains { $0.contains("already open") && $0.contains("tokens") }, "they say what an open session can't tell")
  }
}
