import Foundation

/// Edits Claude Code's settings.json as text, so everything Orbit didn't write keeps its exact form and place.
struct ClaudeSettings {
  struct Unreadable: Error {}

  /// The hooks Orbit adds. `wait` ones hold Claude Code until the helper ends; the others run beside it.
  static let events: [(name: String, matcher: String?, wait: Int?)] = [
    ("SessionStart", nil, nil), ("UserPromptSubmit", nil, nil), ("PreToolUse", nil, nil), ("PostToolUse", nil, nil),
    ("PostToolUseFailure", nil, nil), ("PostToolBatch", nil, nil), ("PermissionRequest", nil, 3600),
    ("Notification", "permission_prompt|elicitation_dialog|elicitation_url_dialog", nil),
    ("Stop", nil, nil), ("StopFailure", nil, nil), ("SubagentStop", nil, nil), ("Interrupt", nil, 5), ("SessionEnd", nil, 2),
  ]

  /// A value and where it is in the text.
  final class Node {
    enum Kind { case object([(key: String, node: Node, start: Int)]), array([Node]), string(String), other }
    let kind: Kind
    let range: Range<Int>
    init(_ kind: Kind, _ range: Range<Int>) { (self.kind, self.range) = (kind, range) }

    var members: [(key: String, node: Node, start: Int)]? { if case .object(let all) = kind { all } else { nil } }
    var items: [Node]? { if case .array(let all) = kind { all } else { nil } }
    var text: String? { if case .string(let text) = kind { text } else { nil } }
    subscript(_ key: String) -> Node? { members?.first { $0.key == key }?.node }
  }

  private(set) var bytes: [UInt8]
  private let raw: [UInt8] // as it was read
  private var root: Node

  /// An empty file counts as an empty object, as for Claude Code.
  init(_ data: Data) throws {
    raw = [UInt8](data)
    bytes = raw
    if bytes.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) { bytes = Array("{}\n".utf8) }
    root = try Self.parse(bytes)
    guard root.members != nil else { throw Unreadable() }
  }

  // MARK: Orbit's own part

  /// Another app can have a helper of the same name, so what Orbit tells its own says whose it is.
  static let hook = "orbit-hook", status = "orbit-status"

  static func isOurs(_ handler: Node) -> Bool {
    guard let command = handler["command"]?.text, handler["args"]?.items?.map(\.text) == [hook] else { return false }
    return isHelper(command)
  }
  private static func isHelper(_ path: String) -> Bool { path.utf8.reversed().starts(with: ".app/Contents/MacOS/agents-helper".utf8.reversed()) }

  /// The status line that was there before, inside Orbit's own. Nil when it isn't Orbit's.
  static func wrapped(_ command: String) -> (helper: String, then: String?)? {
    guard let words = split(command), (2...3).contains(words.count), isHelper(words[0]), words[1] == status else { return nil }
    return (words[0], words.count == 3 ? words[2] : nil)
  }

  var isConnected: Bool {
    let handlers = (root["hooks"]?.members ?? []).flatMap { $0.node.items ?? [] }.flatMap { $0["hooks"]?.items ?? [] }
    return handlers.contains(where: Self.isOurs) || root["statusLine"]?["command"]?.text.flatMap(Self.wrapped) != nil
  }

  /// Adds Orbit's hooks after the person's own, and puts its status line around theirs.
  /// Tokens are left out when the file already sends telemetry somewhere.
  mutating func connect(_ helper: String, tokens: ClaudeTokens.Place? = nil) throws {
    try disconnect() // an older Orbit's lines, or those of one that has moved
    if let hooks = root["hooks"], hooks.members == nil { throw Unreadable() }
    if let line = root["statusLine"], line.members == nil || line["type"]?.text != "command" || line["command"]?.text == nil { throw Unreadable() }
    for event in Self.events {
      var handler = #"{ "type": "command", "command": \#(Self.quoted(helper)), "args": ["\#(Self.hook)"]"#
      handler += event.wait.map { #", "timeout": \#($0) }"# } ?? #", "async": true, "timeout": 5 }"#
      let group = "{ " + (event.matcher.map { #""matcher": \#(Self.quoted($0)), "# } ?? "") + #""hooks": [\#(handler)] }"#
      if root["hooks"] == nil {
        try insert(#""hooks": {}"#, into: root)
      }
      guard let hooks = root["hooks"] else { throw Unreadable() }
      if let list = hooks[event.name] {
        guard list.items != nil else { throw Unreadable() }
        try insert(group, into: list)
      } else {
        try insert(#""\#(event.name)": [\#(group)]"#, into: hooks)
      }
    }
    if let env = root["env"], env.members == nil { throw Unreadable() }
    if let tokens, !(root["env"]?.members ?? []).contains(where: { Self.isTelemetry($0.key) }) {
      if root["env"] == nil { try insert(#""env": {}"#, into: root) }
      for (key, value) in tokens.settings {
        guard let env = root["env"] else { throw Unreadable() }
        try insert(Self.quoted(key) + ": " + Self.quoted(value), into: env)
      }
    }
    let own = Self.shell(helper) + " " + Self.status
    if let command = root["statusLine"]?["command"], let old = command.text {
      try replace(command.range, Self.quoted(own + " " + Self.shell(old)))
    } else {
      try insert(#""statusLine": { "type": "command", "command": \#(Self.quoted(own)) }"#, into: root)
    }
  }

  /// Takes out Orbit's own lines and nothing else. `old` is the file as it was before Orbit: what was empty there stays,
  /// and the status line gets its own spelling back.
  mutating func disconnect(_ old: Self? = nil) throws {
    while let (list, item) = ours(old) { try remove(item, from: list) }
    if let place = tokens {
      for (key, value) in place.settings.reversed() {
        guard let env = root["env"], let node = env[key], node.text == value else { continue }
        // Telemetry of the person's own, added since, still needs the first one.
        if key == place.settings[0].0, env.members!.contains(where: { $0.key != key && Self.isTelemetry($0.key) }) { continue }
        if env.members!.count > 1 || old?.root["env"] != nil { try remove(node, from: env) } else { try remove(env, from: root) }
      }
    }
    if let line = root["statusLine"], let command = line["command"], let ours = command.text.flatMap(Self.wrapped) {
      if let then = ours.then {
        let same = old?.root["statusLine"]?["command"].flatMap { $0.text == then ? $0 : nil }
        try replace(command.range, same.map { String(decoding: old!.bytes[$0.range], as: UTF8.self) } ?? Self.quoted(then))
      } else { try remove(line, from: root) }
    }
    guard let old else { return }
    // The spaces inside what is empty again.
    func isEmpty(_ node: Node) -> Bool { node.members?.isEmpty ?? node.items?.isEmpty ?? false }
    let places = [["env"], ["hooks"]] + Self.events.map { ["hooks", $0.name] }
    for path in places {
      guard let now = path.reduce(root as Node?, { $0?[$1] }), let was = path.reduce(old.root as Node?, { $0?[$1] }), isEmpty(now), isEmpty(was) else { continue }
      try replace(now.range, String(decoding: old.bytes[was.range], as: UTF8.self))
    }
    if isEmpty(root), isEmpty(old.root) { bytes = old.raw }
  }

  private static func isTelemetry(_ key: String) -> Bool { key.hasPrefix("OTEL_") || key == "CLAUDE_CODE_ENABLE_TELEMETRY" }

  /// Where this file sends tokens to Orbit. Nil when it doesn't.
  var tokens: ClaudeTokens.Place? {
    guard let env = root["env"], let header = env["OTEL_EXPORTER_OTLP_LOGS_HEADERS"]?.text, header.hasPrefix(ClaudeTokens.Place.mark),
          let url = env["OTEL_EXPORTER_OTLP_LOGS_ENDPOINT"]?.text, let port = URL(string: url)?.port.flatMap(UInt16.init(exactly:)) else { return nil }
    let place = ClaudeTokens.Place(port: port, secret: String(header.dropFirst("Authorization=Bearer ".count)))
    return place.url == url ? place : nil
  }

  /// The largest part that holds only Orbit's handler, and what it's in.
  private func ours(_ old: Self?) -> (Node, Node)? {
    guard let hooks = root["hooks"] else { return nil }
    for event in hooks.members ?? [] {
      for group in event.node.items ?? [] {
        guard let list = group["hooks"], let handler = list.items?.first(where: Self.isOurs) else { continue }
        if list.items!.count > 1 { return (list, handler) }
        if event.node.items!.count > 1 || old?.root["hooks"]?[event.key] != nil { return (event.node, group) }
        if hooks.members!.count > 1 || old?.root["hooks"] != nil { return (hooks, event.node) }
        return (root, hooks)
      }
    }
    return nil
  }

  // MARK: Text

  private mutating func replace(_ range: Range<Int>, _ text: String) throws {
    bytes.replaceSubrange(range, with: Array(text.utf8))
    root = try Self.parse(bytes)
  }

  /// As the last one, on a line of its own, indented like the others.
  private mutating func insert(_ text: String, into parent: Node) throws {
    let last = parent.members?.last.map { ($0.start, $0.node.range.upperBound) } ?? parent.items?.last.map { ($0.range.lowerBound, $0.range.upperBound) }
    if let last {
      try replace(last.1..<last.1, "," + space(before: last.0) + text)
    } else {
      let outer = space(before: parent.range.lowerBound, line: true)
      try replace(parent.range, String(UnicodeScalar(bytes[parent.range.lowerBound])) + outer + "  " + text + outer + String(UnicodeScalar(bytes[parent.range.upperBound - 1])))
    }
  }

  /// The white space in front of a place: a new line and its indent, or a single space.
  private func space(before place: Int, line: Bool = false) -> String {
    var start = place
    if line { while start > 0, bytes[start - 1] != 0x0A { start -= 1 } } else {
      while start > 0, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[start - 1]) { start -= 1 }
      return start == place ? "" : String(decoding: bytes[start..<place], as: UTF8.self)
    }
    return "\n" + String(decoding: bytes[start...].prefix { $0 == 0x20 || $0 == 0x09 }, as: UTF8.self)
  }

  private mutating func remove(_ node: Node, from parent: Node) throws {
    let parts = parent.members?.map { ($0.start..<$0.node.range.upperBound, $0.node) } ?? parent.items?.map { ($0.range, $0) } ?? []
    guard let i = parts.firstIndex(where: { $0.1 === node }) else { throw Unreadable() }
    // With the comma: the one before it, or for the first one the one after.
    let range = i > 0 ? parts[i - 1].0.upperBound..<parts[i].0.upperBound
      : parts.count > 1 ? parts[0].0.lowerBound..<parts[1].0.lowerBound
      : parent.range.lowerBound + 1..<parent.range.upperBound - 1
    try replace(range, "")
  }

  static func quoted(_ text: String) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data("\"\"".utf8)
    return String(decoding: data, as: UTF8.self)
  }

  /// One word for the shell, whatever is in it. By bytes, as the shell reads: to Swift a quote and a mark on it are
  /// one other character, and Foundation finds no quote there either.
  static func shell(_ text: String) -> String {
    let parts = text.utf8.split(separator: UInt8(ascii: "'"), omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    return "'" + parts.joined(separator: #"'\''"#) + "'"
  }

  /// The words of a line that `shell` made. Anything else is nil.
  private static func split(_ line: String) -> [String]? {
    let line = Array(line.utf8), quote = UInt8(ascii: "'"), space = UInt8(ascii: " ")
    var words: [String] = [], at = 0
    while at < line.count {
      var word: [UInt8] = []
      if line[at] == quote {
        while true {
          guard at < line.count, line[at] == quote, let end = line[(at + 1)...].firstIndex(of: quote) else { return nil }
          word += line[(at + 1)..<end]
          at = end + 1
          guard line[at...].starts(with: #"\'"#.utf8) else { break }
          word.append(quote)
          at += 2
        }
      } else {
        let end = line[at...].firstIndex(of: space) ?? line.count
        word += line[at..<end]
        at = end
      }
      words.append(String(decoding: word, as: UTF8.self))
      guard at == line.count || line[at] == space else { return nil }
      at += 1
    }
    return words
  }

  // MARK: JSON

  /// Strict: Foundation has to accept it too, and no object may have a name twice.
  private static func parse(_ bytes: [UInt8]) throws -> Node {
    guard bytes.count <= 4 << 20, (try? JSONSerialization.jsonObject(with: Data(bytes))) != nil else { throw Unreadable() }
    var at = 0
    func skip() { while at < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[at]) { at += 1 } }
    func take(_ character: UnicodeScalar) -> Bool {
      skip()
      guard at < bytes.count, bytes[at] == UInt8(ascii: character) else { return false }
      at += 1
      return true
    }
    func string() throws -> String {
      let start = at
      guard take("\"") else { throw Unreadable() }
      while at < bytes.count, bytes[at] != UInt8(ascii: "\"") { at += bytes[at] == UInt8(ascii: "\\") ? 2 : 1 }
      at += 1
      guard at <= bytes.count, let text = try? JSONSerialization.jsonObject(with: Data(bytes[start..<at]), options: .fragmentsAllowed) as? String else { throw Unreadable() }
      return text
    }
    func value(_ depth: Int) throws -> Node {
      guard depth < 200 else { throw Unreadable() }
      skip()
      let start = at
      if take("{") {
        var members: [(key: String, node: Node, start: Int)] = [], seen: Set<String> = []
        if take("}") { return Node(.object([]), start..<at) }
        repeat {
          skip()
          let begin = at, key = try string()
          guard seen.insert(key).inserted, take(":") else { throw Unreadable() }
          members.append((key, try value(depth + 1), begin))
        } while take(",")
        guard take("}") else { throw Unreadable() }
        return Node(.object(members), start..<at)
      }
      if take("[") {
        var items: [Node] = []
        if take("]") { return Node(.array([]), start..<at) }
        repeat { items.append(try value(depth + 1)) } while take(",")
        guard take("]") else { throw Unreadable() }
        return Node(.array(items), start..<at)
      }
      if at < bytes.count, bytes[at] == UInt8(ascii: "\"") { return Node(.string(try string()), start..<at) }
      while at < bytes.count, ![0x20, 0x09, 0x0A, 0x0D, 0x2C, 0x5D, 0x7D].contains(bytes[at]) { at += 1 }
      guard at > start else { throw Unreadable() }
      return Node(.other, start..<at)
    }
    let root = try value(0)
    skip()
    guard at == bytes.count else { throw Unreadable() }
    return root
  }
}
