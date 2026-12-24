import Darwin

// What the helper tells the app about one Claude Code event. The app and its helper both compile this file.
// No Foundation, so the helper starts fast.

enum ClaudeEvent: UInt8, Sendable {
  case started = 1, compacted, prompt, tool, toolDone, asks, waits, turnDone, turnFailed, interrupted, ended, agentDone, status
  // How a tool ended, when it isn't simply done: with an error, without a result Orbit could name, or with its whole batch.
  case toolFailed, toolGone, batchDone
}

/// A rule Claude Code itself suggested for one request, held exactly as it came.
struct ClaudeRule: Equatable, Sendable {
  enum Place: UInt8, Sendable { case session = 1, localSettings, projectSettings, userSettings }
  let tool, content: String
  let place: Place
}

/// The sessions that share the settings Claude Code keeps for a project: those of one folder, or of a whole Git
/// repository with every folder and worktree in it. Tried with 2.1.356.
enum ClaudeReach: UInt8, Sendable { case folder = 1, repository }

struct ClaudeMessage: Equatable, Sendable {
  /// One datagram, and one request on its own connection.
  static let noteLimit = 4096, askLimit = 24 * 1024
  /// The longest command or path that is sent. A longer one arrives cut, with `cut` set.
  static let bodyLimit = 8192

  struct Window: Equatable, Sendable { let used: UInt8; let resets: UInt64 }

  var event: ClaudeEvent
  var session: String
  /// When the helper was started, in microseconds since the epoch. Claude Code starts its hooks in order,
  /// so this orders events even when their helpers finish out of order.
  var at: UInt64
  /// The Claude Code process that started the helper.
  var pid: Int32
  var birth: UInt64
  var agent, project, model, title, use, action: String?
  var context, contextUsed: UInt64?
  var fiveHours, sevenDays: Window?
  // Only a request has these.
  var tool, body, note: String?
  var cut = false
  var background = false // the command goes on by itself
  var whole = true // nothing in the request but what the card can show
  var rule: ClaudeRule?
  var folder, root: String? // where the tool would work and the project, as whole paths
  var reach: ClaudeReach?
  var took: UInt64? // milliseconds a tool ran, without the wait for an answer

  private enum Tag: UInt8 {
    case event = 1, session, at, pid, birth, agent, project, model, title, use, action, context, contextUsed
    case fiveHours, sevenDays, tool, body, note, cut, partial, ruleTool, ruleContent, rulePlace, folder, root, reach, took, background
  }

  init(event: ClaudeEvent, session: String, at: UInt64, pid: Int32, birth: UInt64) {
    (self.event, self.session, self.at, self.pid, self.birth) = (event, session, at, pid, birth)
  }

  var bytes: [UInt8] {
    var out: [UInt8] = []
    func put(_ tag: Tag, _ value: some Sequence<UInt8>) {
      let value = Array(value)
      out.append(tag.rawValue)
      withUnsafeBytes(of: UInt16(value.count).littleEndian) { out.append(contentsOf: $0) }
      out.append(contentsOf: value)
    }
    func put(_ tag: Tag, _ text: String?) { if let text { put(tag, text.utf8) } }
    func put(_ tag: Tag, _ number: UInt64?) {
      if let number { put(tag, withUnsafeBytes(of: number.littleEndian, Array.init)) }
    }
    put(.event, [event.rawValue])
    put(.session, session)
    put(.at, at)
    put(.pid, UInt64(UInt32(bitPattern: pid)))
    put(.birth, birth)
    put(.agent, agent)
    put(.project, project)
    put(.model, model)
    put(.title, title)
    put(.use, use)
    put(.action, action)
    put(.context, context)
    put(.contextUsed, contextUsed)
    for (tag, window) in [(Tag.fiveHours, fiveHours), (.sevenDays, sevenDays)] {
      if let window { put(tag, [window.used] + withUnsafeBytes(of: window.resets.littleEndian, Array.init)) }
    }
    put(.tool, tool)
    put(.body, body)
    put(.note, note)
    if cut { put(.cut, [1]) }
    if background { put(.background, [1]) }
    if !whole { put(.partial, [1]) }
    if let rule {
      put(.ruleTool, rule.tool)
      put(.ruleContent, rule.content)
      put(.rulePlace, [rule.place.rawValue])
    }
    put(.folder, folder)
    put(.root, root)
    if let reach { put(.reach, [reach.rawValue]) }
    put(.took, took)
    return out
  }

  /// Shortens the command, between two characters, until the note fits.
  mutating func fit() {
    guard bytes.count > Self.noteLimit, let text = body?.unicodeScalars else { return }
    cut = true // first, as the mark takes room too
    let over = bytes.count - Self.noteLimit
    var left = body!.utf8.count - over, end = text.startIndex
    while end < text.endIndex, left >= UTF8.width(text[end]) { left -= UTF8.width(text[end]); end = text.index(after: end) }
    body = String(text[..<end])
  }

  /// Every value once, known, whole and in range. Anything else is nil.
  init?(_ bytes: [UInt8]) {
    guard bytes.count <= Self.askLimit else { return nil }
    var found: [Tag: ArraySlice<UInt8>] = [:]
    var i = 0
    while i < bytes.count {
      guard bytes.count - i >= 3, let tag = Tag(rawValue: bytes[i]), found[tag] == nil else { return nil }
      let length = Int(bytes[i + 1]) | Int(bytes[i + 2]) << 8
      guard bytes.count - i - 3 >= length else { return nil }
      found[tag] = bytes[(i + 3)..<(i + 3 + length)]
      i += 3 + length
    }
    var sound = true
    func text(_ tag: Tag, _ limit: Int) -> String? {
      guard let raw = found[tag] else { return nil }
      guard raw.count <= limit, let text = String(validating: raw, as: UTF8.self) else { sound = false; return nil }
      return text
    }
    func number(_ tag: Tag) -> UInt64? {
      guard let raw = found[tag] else { return nil }
      guard raw.count == 8 else { sound = false; return nil }
      return raw.reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }
    func byte(_ tag: Tag) -> UInt8? {
      guard let raw = found[tag] else { return nil }
      guard raw.count == 1 else { sound = false; return nil }
      return raw.first
    }
    func window(_ tag: Tag) -> Window? {
      guard let raw = found[tag] else { return nil }
      guard raw.count == 9, let used = raw.first, used <= 100 else { sound = false; return nil }
      return Window(used: used, resets: raw.dropFirst().reversed().reduce(0) { $0 << 8 | UInt64($1) })
    }
    guard let event = byte(.event).flatMap(ClaudeEvent.init), let session = text(.session, 128), !session.isEmpty,
          let at = number(.at), let pid = number(.pid).flatMap({ Int32(exactly: $0) }), pid > 1,
          let birth = number(.birth) else { return nil }
    self.init(event: event, session: session, at: at, pid: pid, birth: birth)
    agent = text(.agent, 128)
    project = text(.project, 1024)
    model = text(.model, 256)
    title = text(.title, 1024)
    use = text(.use, 128)
    action = text(.action, 1024)
    context = number(.context)
    contextUsed = number(.contextUsed)
    fiveHours = window(.fiveHours)
    sevenDays = window(.sevenDays)
    tool = text(.tool, 256)
    body = text(.body, Self.bodyLimit)
    note = text(.note, 1024)
    cut = byte(.cut) != nil
    background = byte(.background) != nil
    whole = byte(.partial) == nil
    folder = text(.folder, 4096)
    root = text(.root, 4096)
    reach = byte(.reach).flatMap(ClaudeReach.init)
    took = number(.took)
    if let tool = text(.ruleTool, 256), let content = text(.ruleContent, 1024),
       let place = byte(.rulePlace).flatMap(ClaudeRule.Place.init) {
      rule = ClaudeRule(tool: tool, content: content, place: place)
    } else if found[.ruleTool] != nil || found[.ruleContent] != nil || found[.rulePlace] != nil {
      return nil
    }
    guard sound, (event == .asks) == (tool != nil) else { return nil }
  }
}

/// The two private ways from the helper to the app, in one folder only this person can open.
/// Notes wait in the first until the app looks; a request has a connection of its own on the second.
enum ClaudeChannel {
  // Internal addresses, not names people see. They stay when the product's name changes.
  static let name = "com.sunnybagal.orbit.agents" // the folder, and the helper's signature

  static var folder: String? {
    guard let user = getpwuid(getuid()), let home = user.pointee.pw_dir else { return nil }
    return String(cString: home) + "/Library/Application Support/" + name
  }
  static func notes(in folder: String) -> String { folder + "/notes.sock" }
  static func requests(in folder: String) -> String { folder + "/ask.sock" }
}

extension Unicode.Scalar {
  /// Can't be seen, or changes how the text around it reads. A line break or a tab is neither.
  var isHidden: Bool {
    if self == "\n" || self == "\t" || (" "..."~").contains(self) { return false }
    if properties.isDefaultIgnorableCodePoint || value == 0x2800 || value == 0xFFFD { return true }
    switch properties.generalCategory {
    case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator, .spaceSeparator: return true
    default: return false
    }
  }
}
