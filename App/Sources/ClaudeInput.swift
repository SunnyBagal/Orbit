import Darwin

/// Reads the JSON that Claude Code hands its hooks and its status line. It goes through once, keeps the few
/// values named here and steps over the rest, so prompts, replies and file contents are never decoded.
struct ClaudeInput {
  struct Refused: Error {}
  struct Text { let value: String; let cut: Bool }

  private let more: () -> [UInt8] // empty at the end
  private var room: [UInt8] = []
  private var at = 0

  init(_ more: @escaping () -> [UInt8]) { self.more = more }
  init(_ bytes: [UInt8]) {
    var rest: [UInt8]? = bytes
    more = { defer { rest = nil }; return rest ?? [] }
  }

  // MARK: JSON

  /// Steps over the plain bytes of a text: up to a quote, a backslash, a control character or the end of what has come.
  private mutating func run() -> ArraySlice<UInt8> {
    let start = at
    at = room.withUnsafeBufferPointer { room in
      var at = start
      while at < room.count, room[at] >= 0x20, room[at] != UInt8(ascii: "\""), room[at] != UInt8(ascii: "\\") { at += 1 }
      return at
    }
    return room[start..<at]
  }

  private mutating func peek() -> UInt8? {
    if at == room.count { (room, at) = (more(), 0) }
    return at < room.count ? room[at] : nil
  }

  private mutating func next() throws -> UInt8 {
    guard let byte = peek() else { throw Refused() }
    at += 1
    return byte
  }

  private mutating func token() throws -> UInt8 {
    while let byte = peek() {
      guard byte == 0x20 || (0x09...0x0D).contains(byte) else { return byte }
      at += 1
    }
    throw Refused()
  }

  private mutating func take(_ character: Unicode.Scalar) throws {
    guard try token() == UInt8(ascii: character) else { throw Refused() }
    at += 1
  }

  /// Calls `each` with every key. It must read or skip the value. False when the value isn't an object.
  mutating func object(_ each: (inout Self, String) throws -> Void) throws -> Bool {
    guard try token() == UInt8(ascii: "{") else { try skip(); return false }
    at += 1
    if try token() == UInt8(ascii: "}") { at += 1; return true }
    var seen: [String] = [], more: Set<String> = [] // most have a few keys, and a set costs more than it saves there
    seen.reserveCapacity(12)
    while true {
      guard try token() == UInt8(ascii: "\"") else { throw Refused() }
      let key = try string(256)
      guard !seen.contains(key.value) else { throw Refused() }
      if seen.count < 16 { seen.append(key.value) } else if !more.insert(key.value).inserted { throw Refused() }
      try take(":")
      try each(&self, key.cut ? "" : key.value)
      if try token() == UInt8(ascii: ",") { at += 1; continue }
      try take("}")
      return true
    }
  }

  mutating func array(_ each: (inout Self) throws -> Void) throws -> Bool {
    guard try token() == UInt8(ascii: "[") else { try skip(); return false }
    at += 1
    if try token() == UInt8(ascii: "]") { at += 1; return true }
    while true {
      try each(&self)
      if try token() == UInt8(ascii: ",") { at += 1; continue }
      try take("]")
      return true
    }
  }

  mutating func skip(_ depth: Int = 0) throws {
    guard depth < 256 else { throw Refused() }
    switch try token() {
    case UInt8(ascii: "\""): try skipString()
    case UInt8(ascii: "{"):
      at += 1
      if try token() == UInt8(ascii: "}") { at += 1; return }
      while true {
        guard try token() == UInt8(ascii: "\"") else { throw Refused() }
        try skipString()
        try take(":")
        try skip(depth + 1)
        if try token() == UInt8(ascii: ",") { at += 1; continue }
        return try take("}")
      }
    case UInt8(ascii: "["):
      at += 1
      if try token() == UInt8(ascii: "]") { at += 1; return }
      while true {
        try skip(depth + 1)
        if try token() == UInt8(ascii: ",") { at += 1; continue }
        return try take("]")
      }
    default: if !skipWord() { _ = try word() }
    }
  }

  /// Steps over the plainest words, which are nearly all: up to 18 digits, true, false or null, with a sign after them that ends a word.
  /// False when it's anything else, and nothing was stepped over then: `word` decides.
  private mutating func skipWord() -> Bool {
    var end = at
    while end < room.count, end - at < 19, (0x30...0x39).contains(room[end]) { end += 1 }
    if end == at {
      for word in Self.words where room[at...].starts(with: word) { end = at + word.count; break }
    }
    guard end > at, end < room.count, [UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]")].contains(room[end]) else { return false }
    at = end
    return true
  }
  private static let words = ["null", "false", "true"].map { Array($0.utf8) }

  private mutating func skipString() throws {
    at += 1
    while true {
      _ = run()
      let byte = try next()
      if byte == UInt8(ascii: "\"") { return }
      if byte == UInt8(ascii: "\\") { _ = try next() }
    }
  }

  /// A number, true, false or null.
  private mutating func word() throws -> String {
    var bytes: [UInt8] = []
    while let byte = peek(), (0x30...0x39).contains(byte) || (0x61...0x7A).contains(byte) || [0x2B, 0x2D, 0x2E, 0x45].contains(byte) {
      guard bytes.count < 40 else { throw Refused() }
      bytes.append(byte)
      at += 1
    }
    let text = String(decoding: bytes, as: UTF8.self)
    guard ["true", "false", "null"].contains(text) || Double(text)?.isFinite == true else { throw Refused() }
    return text
  }

  private mutating func number() throws -> Double? {
    guard let first = try? token(), first == 0x2D || (0x30...0x39).contains(first) else { try skip(); return nil }
    return Double(try word())
  }

  private mutating func whole() throws -> UInt64? { try number().flatMap { UInt64(exactly: $0) } }

  /// Up to `limit` bytes of a text. Nil when the value isn't one.
  mutating func text(_ limit: Int) throws -> Text? {
    guard try token() == UInt8(ascii: "\"") else { try skip(); return nil }
    return try string(limit)
  }

  /// A text or a number as text.
  mutating func plain(_ limit: Int) throws -> String? {
    switch try token() {
    case UInt8(ascii: "\""): return try string(limit).value
    case UInt8(ascii: "{"), UInt8(ascii: "["): try skip(); return nil
    default: return try word()
    }
  }

  /// A whole number of up to 15 digits with nothing else to it. Nil when it's anything else, and nothing was read then.
  mutating func digits() throws -> Int? {
    _ = try token()
    var end = at, value = 0
    while end < room.count, end - at < 15, (0x30...0x39).contains(room[end]) { value = value * 10 + Int(room[end] - 0x30); end += 1 }
    guard end > at, end < room.count, room[end] == UInt8(ascii: ",") || room[end] == UInt8(ascii: "}") else { return nil }
    at = end
    return value
  }

  private mutating func string(_ limit: Int) throws -> Text {
    at += 1
    var bytes: [UInt8] = [], cut = false
    func fits(_ more: Int) -> Bool {
      if bytes.count + more > limit { cut = true }
      return !cut
    }
    // Most texts are whole in the room, plain and short enough: those are taken as they stand. It never asks for more here, which would lose the start.
    let start = at, all = run()
    if all.count <= limit, at < room.count, room[at] == UInt8(ascii: "\"") {
      // ASCII is always valid. For the rest Swift looks up its own types at each call, which costs more than the text.
      let ascii = all.withUnsafeBufferPointer { all in all.allSatisfy { $0 < 0x80 } ? String(decoding: all, as: UTF8.self) : nil }
      guard let value = ascii ?? String(validating: all, as: UTF8.self) else { throw Refused() }
      at += 1
      return Text(value: value, cut: false)
    }
    at = start
    while true {
      let plain = run(), left = cut ? 0 : limit - bytes.count
      if plain.count > left { cut = true }
      bytes += plain.prefix(left)
      let byte = try next()
      switch byte {
      case UInt8(ascii: "\""):
        while cut, let last = bytes.last, last & 0xC0 == 0x80 { bytes.removeLast() } // no half character at the end
        if cut, let last = bytes.last, last >= 0xC0 { bytes.removeLast() }
        guard let value = String(validating: bytes, as: UTF8.self) else { throw Refused() }
        return Text(value: value, cut: cut)
      case ..<0x20: throw Refused()
      case UInt8(ascii: "\\"):
        let scalar: Unicode.Scalar
        switch try next() {
        case UInt8(ascii: "n"): scalar = "\n"
        case UInt8(ascii: "t"): scalar = "\t"
        case UInt8(ascii: "r"): scalar = "\r"
        case UInt8(ascii: "b"): scalar = "\u{8}"
        case UInt8(ascii: "f"): scalar = "\u{C}"
        case UInt8(ascii: "u"): scalar = try escaped()
        case let plain where [UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/")].contains(plain): scalar = Unicode.Scalar(plain)
        default: throw Refused()
        }
        let encoded = Array(UTF8.encode(scalar)!)
        if fits(encoded.count) { bytes += encoded }
      default: if fits(1) { bytes.append(byte) }
      }
    }
  }

  private mutating func escaped() throws -> Unicode.Scalar {
    let first = try hex()
    guard (0xD800...0xDFFF).contains(first) else { return Unicode.Scalar(first)! }
    // Only a whole pair makes a character. Half of one is refused, not guessed.
    guard first < 0xDC00, try next() == UInt8(ascii: "\\"), try next() == UInt8(ascii: "u") else { throw Refused() }
    let second = try hex()
    guard (0xDC00...0xDFFF).contains(second) else { throw Refused() }
    return Unicode.Scalar(0x10000 + (first - 0xD800) << 10 + (second - 0xDC00))!
  }

  private mutating func hex() throws -> UInt32 {
    var value: UInt32 = 0
    for _ in 0..<4 {
      guard let digit = Character(Unicode.Scalar(try next())).hexDigitValue else { throw Refused() }
      value = value << 4 | UInt32(digit)
    }
    return value
  }

  mutating func finish() throws {
    while let byte = peek() {
      guard byte == 0x20 || (0x09...0x0D).contains(byte) else { throw Refused() }
      at += 1
    }
  }

  // MARK: What Orbit uses

  /// One hook event. Nil for an event Orbit doesn't follow.
  static func hook(_ input: Self, at: UInt64, pid: Int32, birth: UInt64, project: String? = nil) throws -> ClaudeMessage? {
    var input = input
    var name, session, model, title, use, agent, kind, source: String?, cwd: Text?
    var tool: String?, wanted = Wanted(), isStopped = false, isAside = false, rule: ClaudeRule?, context: UInt64?, took: UInt64?
    guard try input.object({ input, key in
      switch key {
      case "hook_event_name": name = try input.text(64)?.value
      case "session_id": session = try input.text(128)?.value
      case "cwd": cwd = try input.text(4096)
      case "model": model = try input.text(256)?.value
      case "session_title": title = try input.text(400)?.value
      case "tool_name": tool = try input.text(200)?.value
      case "tool_use_id": use = try input.text(128)?.value
      case "agent_id": agent = try input.text(128)?.value ?? "?"
      case "notification_type": kind = try input.text(64)?.value
      case "source": source = try input.text(64)?.value
      case "context_window": _ = try input.object { input, key in
        if key == "context_window_size" { context = try input.whole() } else { try input.skip() }
      }
      case "tool_input": try input.want(&wanted)
      case "duration_ms": took = try input.whole()
      case "is_interrupt": isStopped = try input.plain(8) == "true"
      case "tool_response": _ = try input.object { input, key in // only whether it went to the background, never the output
        if key == "backgroundTaskId" { isAside = try input.plain(128) != "null" } else { try input.skip() }
      }
      case "permission_suggestions": rule = try input.suggested()
      default: try input.skip()
      }
    }) else { throw Refused() }
    try input.finish()
    guard let session, !session.isEmpty, let name else { throw Refused() }

    let event: ClaudeEvent
    switch name {
    case "SessionStart": event = source == "compact" ? .compacted : .started
    case "UserPromptSubmit": event = .prompt
    case "PreToolUse": event = .tool
    case "PostToolUse": event = isAside ? .toolGone : .toolDone
    case "PostToolUseFailure": event = isStopped ? .toolGone : .toolFailed
    case "PostToolBatch": event = .batchDone
    case "PermissionRequest": event = agent == nil ? .asks : .waits
    case "Notification":
      guard ["permission_prompt", "elicitation_dialog", "elicitation_url_dialog"].contains(kind) else { return nil }
      event = .waits
    case "Stop": event = .turnDone
    case "StopFailure": event = .turnFailed
    case "Interrupt": event = .interrupted
    case "SessionEnd": event = .ended
    case "SubagentStop": event = .agentDone
    default: return nil
    }
    var message = ClaudeMessage(event: event, session: session, at: at, pid: pid, birth: birth)
    message.agent = agent
    message.project = last(project ?? cwd?.value)
    message.model = model
    message.title = title
    message.use = use
    message.context = context
    if event == .toolDone || event == .toolFailed { message.took = took }
    if event == .tool, agent == nil, let tool {
      message.action = wanted.action(tool)
      if tool == "Bash", let command = wanted.command {
        (message.body, message.cut) = (command.value, command.cut)
        message.fit()
      }
    }
    if event == .asks {
      guard let tool else { throw Refused() }
      message.tool = tool
      let body = tool == "Bash" ? wanted.command : wanted.file
      message.body = body?.value
      message.cut = body?.cut ?? false
      message.note = wanted.note?.value
      message.background = tool == "Bash" && wanted.background
      message.whole = body != nil && wanted.others.isSubset(of: Self.harmless[tool] ?? [])
      message.rule = rule
      message.folder = cwd?.cut == true ? nil : cwd?.value
      message.root = project
    }
    return message
  }

  /// The status line's input: the name, the numbers and the plan's limits.
  static func status(_ input: Self, at: UInt64, pid: Int32, birth: UInt64) throws -> ClaudeMessage {
    var input = input
    var session, title, model, folder: String?
    var context, read, wrote: UInt64?, five, seven: ClaudeMessage.Window?
    guard try input.object({ input, key in
      switch key {
      case "session_id": session = try input.text(128)?.value
      case "session_name": title = try input.text(400)?.value
      case "model": _ = try input.object { input, key in
        if key == "display_name" { model = try input.text(256)?.value } else { try input.skip() }
      }
      case "workspace": _ = try input.object { input, key in
        if key == "project_dir" { folder = try input.text(4096)?.value } else { try input.skip() }
      }
      case "context_window": _ = try input.object { input, key in
        switch key {
        case "context_window_size": context = try input.whole()
        case "total_input_tokens": read = try input.whole()
        case "total_output_tokens": wrote = try input.whole()
        default: try input.skip()
        }
      }
      case "rate_limits": _ = try input.object { input, key in
        switch key {
        case "five_hour": five = try input.window()
        case "seven_day": seven = try input.window()
        default: try input.skip()
        }
      }
      default: try input.skip()
      }
    }) else { throw Refused() }
    try input.finish()
    guard let session, !session.isEmpty else { throw Refused() }
    var message = ClaudeMessage(event: .status, session: session, at: at, pid: pid, birth: birth)
    (message.title, message.model, message.project) = (title, model, last(folder))
    message.context = context
    // Both are 0 until the first reply: nothing is known yet.
    if let read, let wrote, read > 0 { message.contextUsed = read + wrote }
    (message.fiveHours, message.sevenDays) = (five, seven)
    return message
  }

  private mutating func window() throws -> ClaudeMessage.Window? {
    var used: Double?, resets: UInt64?
    _ = try object { input, key in
      switch key {
      case "used_percentage": used = try input.number()
      case "resets_at": resets = try input.whole()
      default: try input.skip()
      }
    }
    guard let used, (0...100).contains(used) else { return nil }
    return .init(used: UInt8(used.rounded()), resets: resets ?? 0)
  }

  /// The parts of a tool's input that Orbit can show, and the names of the others.
  private struct Wanted {
    var command, file, note: Text?
    var background = false
    var others: Set<String> = []

    /// Short words for what the tool does now.
    func action(_ tool: String) -> String {
      let words: String
      switch tool {
      case "Bash":
        let lines = command?.value.split(whereSeparator: \.isNewline) ?? []
        guard let first = lines.first else { return "Run a command" }
        words = "Run " + first + (lines.count > 1 ? " …" : "")
      case "Edit", "Write", "NotebookEdit": words = (tool == "Write" ? "Write " : "Edit ") + (ClaudeInput.last(file?.value) ?? "a file")
      case "Read": words = "Read " + (ClaudeInput.last(file?.value) ?? "a file")
      case "Grep", "Glob", "WebSearch", "ToolSearch": words = "Search"
      default: words = tool
      }
      return ClaudeInput.line(words)
    }
  }

  /// Values of a tool that change nothing about what the card says it does.
  private static let harmless: [String: Set<String>] = [
    "Bash": ["timeout"], "Write": ["content"],
    "Edit": ["old_string", "new_string", "replace_all"], "NotebookEdit": ["new_source", "cell_id", "cell_type", "edit_mode"],
  ]

  private mutating func want(_ wanted: inout Wanted) throws {
    var found = Wanted()
    let isObject = try object { input, key in
      switch key {
      case "command": found.command = try input.text(ClaudeMessage.bodyLimit)
      case "file_path", "notebook_path": found.file = try input.text(ClaudeMessage.bodyLimit)
      case "description": found.note = try input.text(500)
      case "dangerouslyDisableSandbox":
        if try input.token() == UInt8(ascii: "f"), try input.word() == "false" { return }
        found.others.insert(key)
        if input.peek() != UInt8(ascii: ","), input.peek() != UInt8(ascii: "}") { try input.skip() }
      case "run_in_background":
        // The card says so. Anything but true or false is a value Orbit doesn't know.
        let first = try input.token()
        if first == UInt8(ascii: "t") || first == UInt8(ascii: "f") {
          if try input.word() == "true" { found.background = true }
          return
        }
        found.others.insert(key)
        try input.skip()
      default:
        found.others.insert(key)
        try input.skip()
      }
    }
    if !isObject { found.others.insert("") }
    wanted = found
  }

  /// The one rule Claude Code suggests adding. Nil when it suggests none, several, or anything unusual with it.
  private mutating func suggested() throws -> ClaudeRule? {
    var rules: [ClaudeRule?] = []
    _ = try array { input in
      var type, behavior, place: String?, tool, content: Text?, count = 0, odd = false
      let isObject = try input.object { input, key in
        switch key {
        case "type": type = try input.text(64)?.value
        case "behavior": behavior = try input.text(64)?.value
        case "destination": place = try input.text(64)?.value
        case "rules": _ = try input.array { input in
          count += 1
          _ = try input.object { input, key in
            switch key {
            case "toolName": tool = try input.text(200)
            case "ruleContent": content = try input.text(1000)
            default: odd = true; try input.skip()
            }
          }
        }
        default: odd = true; try input.skip()
        }
      }
      guard isObject, type == "addRules" else { return } // other kinds are never sent back
      let places: [String: ClaudeRule.Place] = ["session": .session, "localSettings": .localSettings,
                                                "projectSettings": .projectSettings, "userSettings": .userSettings]
      guard !odd, count == 1, behavior == "allow", let place = place.flatMap({ places[$0] }), let tool, !tool.cut, !tool.value.isEmpty,
            let content, !content.cut, !content.value.isEmpty else { rules.append(nil); return }
      rules.append(ClaudeRule(tool: tool.value, content: content.value, place: place))
    }
    return rules.count == 1 ? rules[0] : nil
  }

  // MARK: Words

  /// The last part of a path.
  static func last(_ path: String?) -> String? {
    guard let name = path?.utf8.split(separator: UInt8(ascii: "/")).last.map({ String(decoding: $0, as: UTF8.self) }), name != ".", name != ".." else { return nil }
    let shown = line(name)
    return shown.isEmpty ? nil : shown
  }

  /// One line of at most 120 characters with nothing hidden in it.
  static func line(_ text: String) -> String {
    // Short plain ASCII, as most of it is, stays as it is.
    if text.utf8.count <= 120, text.utf8.allSatisfy({ (0x20...0x7E).contains($0) }) { return text }
    var shown = String.UnicodeScalarView()
    for scalar in text.unicodeScalars where !scalar.isHidden { shown.append(scalar == "\t" || scalar == "\n" ? " " : scalar) }
    let clean = String(shown)
    return clean.count > 120 ? clean.prefix(119) + "…" : clean
  }
}
