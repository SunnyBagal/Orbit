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
      check(object(text(folder)) == old && (text(folder) == before || ["{\n}\n"].contains(before)), "\(what): disconnected, it's the same text")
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
    check(line?["padding"] as? Int == 2 && command.hasPrefix("'\(helper)' status "), "the status line keeps its other settings")
    check(ClaudeSettings.wrapped(command)?.then == old, "and holds the person's own command whole")
    check(ClaudeSettings.wrapped(old) == nil && ClaudeSettings.wrapped("'\(helper)' status 'a' 'b'") == nil && ClaudeSettings.wrapped("'/x/agents-helper' status") == nil && ClaudeSettings.wrapped("") == nil, "only Orbit's own is taken for Orbit's")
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
    check(mode(file(folder)) == 0o640 && mode(backup) == 0o640, "both keep who may read them")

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
