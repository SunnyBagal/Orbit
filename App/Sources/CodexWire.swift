import CryptoKit
import Foundation

/// One connection to a Codex server's control socket. It speaks WebSocket, one JSON message per frame.
/// Its adapter alone uses it. It never waits, except in `wait`, and closes itself at anything that isn't this protocol.
final class CodexPipe {
  /// A longer message is dropped as it comes in, never held.
  static let messageLimit = 1 << 20
  private static let headLimit = 16 << 10

  let fd: Int32
  private(set) var isOpen = true
  private var source: DispatchSourceRead?
  private var room: [UInt8] = [], at = 0
  private var part = [UInt8](repeating: 0, count: 64 << 10)
  private(set) var received = 0 // bytes, ever
  /// A message has begun and its end isn't here yet.
  var isPartway: Bool { skip > 0 || isPartial || !room.isEmpty }
  private var isUpgraded = false
  private var skip = 0, isPartial = false // what's left of a dropped message
  private let proof: String

  /// Nil when nobody listens there, or it isn't this person's own program.
  init?(_ path: String) {
    guard let fd = ChatChannel.open(path, with: { connect($0, $1, $2) }) else { return nil }
    self.fd = fd
    let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
    proof = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
    var user = uid_t.max, group = gid_t.max
    guard getpeereid(fd, &user, &group) == 0, user == getuid(),
          put(Array("GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n".utf8))
    else { close(); return nil }
  }

  deinit { close() }

  func close() {
    guard isOpen else { return }
    isOpen = false
    if let source { source.cancel() } else { Darwin.close(fd) }
  }

  /// Calls back whenever something waits. Without it, nothing that comes in wakes Orbit.
  func listen(on queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) {
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler(handler: handler)
    source.setCancelHandler { [fd] in Darwin.close(fd) }
    self.source = source
    source.activate()
  }

  /// True when something came within that time.
  static func wait(_ pipes: [CodexPipe], _ milliseconds: Int32) -> Bool {
    var all = pipes.filter(\.isOpen).map { pollfd(fd: $0.fd, events: Int16(POLLIN), revents: 0) }
    return poll(&all, nfds_t(all.count), milliseconds) > 0
  }

  // MARK: Out

  /// False when it wasn't sent whole, which also ends the connection.
  func send(_ text: [UInt8]) -> Bool { isUpgraded && frame(1, text) }

  private func frame(_ kind: UInt8, _ body: [UInt8]) -> Bool {
    var bytes: [UInt8] = [0x80 | kind]
    switch body.count {
    case ..<126: bytes.append(0x80 | UInt8(body.count))
    case ..<65_536: bytes += [0xFE] + withUnsafeBytes(of: UInt16(body.count).bigEndian, Array.init)
    default: bytes += [0xFF] + withUnsafeBytes(of: UInt64(body.count).bigEndian, Array.init)
    }
    let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
    bytes += mask
    for (i, byte) in body.enumerated() { bytes.append(byte ^ mask[i & 3]) }
    return put(bytes)
  }

  private func put(_ bytes: [UInt8]) -> Bool {
    guard isOpen else { return false }
    var sent = 0
    while sent < bytes.count {
      let count = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress! + sent, bytes.count - sent, 0) }
      if count > 0 { sent += count; continue }
      if count < 0, errno == EINTR { continue }
      // The server reads at once. One that hasn't for a moment is stuck, and half a message is no message.
      var room = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
      guard count < 0, errno == EAGAIN, poll(&room, 1, 20) > 0, room.revents & Int16(POLLOUT) != 0 else { close(); return false }
    }
    return true
  }

  // MARK: In

  /// Every whole message that waits now, or that came in the first megabyte of more.
  func read() -> [[UInt8]] {
    var messages: [[UInt8]] = []
    let start = received
    while isOpen, received - start < 1 << 20 {
      let count = Darwin.read(fd, &part, part.count)
      if count < 0, errno == EINTR { continue }
      if count < 0, errno == EAGAIN { break }
      guard count > 0 else { close(); break }
      received += count
      room += part.prefix(count)
      take(&messages)
      room.removeFirst(at)
      at = 0
    }
    return messages
  }

  private func take(_ messages: inout [[UInt8]]) {
    if !isUpgraded { guard upgrade() else { return } }
    while isOpen {
      let step = min(skip, room.count - at)
      (skip, at) = (skip - step, at + step)
      guard skip == 0, room.count - at >= 2 else { return }
      let first = room[at], second = room[at + 1], kind = first & 0x0F, isLast = first & 0x80 != 0
      // Nothing was agreed about the other bits, and a server never masks.
      guard first & 0x70 == 0, second & 0x80 == 0 else { return close() }
      let extra = second == 126 ? 2 : second == 127 ? 8 : 0
      guard room.count - at >= 2 + extra else { return }
      let size = extra == 0 ? UInt64(second) : room[(at + 2)..<(at + 2 + extra)].reduce(0) { $0 << 8 | UInt64($1) }
      guard size < 1 << 40 else { return close() }
      let start = at + 2 + extra, length = Int(size)
      switch kind {
      case 1 where !isPartial, 0 where isPartial:
        // Only a message far over the limit comes in parts.
        guard kind == 1, isLast, length <= Self.messageLimit else {
          (isPartial, skip, at) = (!isLast, length, start)
          continue
        }
      case 8...10: guard isLast, length < 126 else { return close() }
      default: return close()
      }
      guard room.count - start >= length else { return }
      let body = Array(room[start..<(start + length)])
      at = start + length
      switch kind {
      case 1: messages.append(body)
      case 8: return close()
      case 9: _ = frame(10, body)
      default: break
      }
    }
  }

  private func upgrade() -> Bool {
    guard let end = room.firstRange(of: Array("\r\n\r\n".utf8)) else {
      if room.count > Self.headLimit { close() }
      return false
    }
    let lines = String(decoding: room[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
    guard lines[0].hasPrefix("HTTP/1.1 101"), lines.contains(where: {
      let parts = $0.split(separator: ":", maxSplits: 1)
      return parts.count == 2 && parts[0].lowercased() == "sec-websocket-accept" && parts[1].trimmingCharacters(in: .whitespaces) == proof
    }) else { close(); return false }
    (isUpgraded, at) = (true, end.upperBound)
    return true
  }
}

/// What Orbit takes from one message of the server. The names are those of `codex app-server generate-ts`, 0.179.0.
/// Everything else is stepped over: prompts, replies, reasoning, output and the contents of files are never decoded.
struct CodexMessage {
  enum ID: Hashable, Sendable {
    case number(Int), text(String)
    var json: String {
      switch self {
      case .number(let number): String(number)
      case .text(let text): CodexMessage.json(text)
      }
    }
  }
  enum Status: Equatable, Sendable { case idle, active(waits: Bool), failed, unloaded }
  struct Thread: Sendable {
    var id = "", parent, name, model, folder: String?
    var created: Double?, status: Status?
    var isPassing = false // never written to disk, like a side question
  }
  struct Action: Sendable { var type = "", name: String? }
  struct Change: Equatable, Sendable { var path = "", kind = "", to: String?, isCut = false }
  struct Item: Sendable {
    var id = "", type = "", status, source, tool: String?
    var command: ClaudeInput.Text?
    var actions: [Action] = [], changes: [Change] = []
  }
  struct Count: Equatable, Sendable { var all = 0, input = 0, cached = 0, output = 0 }
  struct Window: Equatable, Sendable { var used: Double?, minutes, resets: Int? }
  enum Offer: Equatable, Sendable { case accept, decline, cancel, rule([String]), other }

  var id: ID?, method: String?
  var failed = false
  // From either side of the protocol. No two messages use one of these names for different things.
  var thread: Thread?, status: Status?, item: Item?, changes: [Change]?
  var threadID, turnID, itemID, name, model, agent, home: String?
  var loaded: [String]?
  var total, last: Count?, room: Int?
  var limit: String?, windows: [Window] = []
  var started, completed: Int?
  // Only a request has these.
  var command: ClaudeInput.Text?, folder: ClaudeInput.Text?, reason, kind, place: String?
  var offers: [Offer]?, resolved: ID?
  /// Values of a request that Orbit doesn't know, so its card can't say all of it.
  var others: Set<String> = []

  static let bodyLimit = 8192

  init?(_ bytes: [UInt8]) {
    var input = ClaudeInput(bytes)
    guard (try? read(&input)) == true else { return nil }
  }

  private mutating func read(_ input: inout ClaudeInput) throws -> Bool {
    let isObject = try input.object { input, key in
      switch key {
      case "id": id = try Self.id(&input)
      case "method": method = try input.text(200)?.value
      case "params", "result": _ = try input.object { input, key in try field(&input, key) }
      case "error": (failed, _) = (true, try input.skip())
      default: try input.skip()
      }
    }
    try input.finish()
    return isObject && (id != nil || method != nil)
  }

  private mutating func field(_ input: inout ClaudeInput, _ key: String) throws {
    switch key {
    case "thread": thread = try Self.thread(&input)
    case "threadId": threadID = try input.text(128)?.value
    case "turnId": turnID = try input.text(128)?.value
    case "itemId": itemID = try input.text(256)?.value
    case "requestId": resolved = try Self.id(&input)
    case "status": status = try Self.status(&input)
    case "threadName": name = try input.text(400)?.value
    case "threadSettings": _ = try input.object { input, key in
      if key == "model" { model = try input.text(256)?.value } else { try input.skip() }
    }
    case "item": item = try Self.item(&input)
    case "changes": changes = try Self.changes(&input)
    case "tokenUsage": _ = try input.object { input, key in
      switch key {
      case "total": total = try Self.count(&input)
      case "last": last = try Self.count(&input)
      case "modelContextWindow": room = try Self.whole(&input)
      default: try input.skip()
      }
    }
    case "rateLimits": _ = try input.object { input, key in
      switch key {
      case "limitId": limit = try input.text(64)?.value
      case "primary", "secondary": if let window = try Self.window(&input) { windows.append(window) }
      default: try input.skip()
      }
    }
    case "data":
      var all: [String] = []
      _ = try input.array { input in if let id = try input.text(128)?.value { all.append(id) } }
      loaded = all
    case "userAgent": agent = try input.text(400)?.value
    case "codexHome": home = try input.text(4096)?.value
    case "startedAtMs": started = try Self.whole(&input)
    case "completedAtMs": completed = try Self.whole(&input)
    case "command": command = try input.text(Self.bodyLimit)
    case "cwd": folder = try input.text(4096)
    case "reason": reason = try input.text(500)?.value
    case "kind": kind = try input.text(64)?.value
    case "environmentId": place = try input.text(128)?.value
    case "availableDecisions": offers = try Self.offers(&input)
    case "commandActions", "proposedExecpolicyAmendment": try input.skip() // a friendlier view, and what the offers say again
    default:
      if !Self.isNull(input) { others.insert(key) }
      try input.skip()
    }
  }

  // MARK: Parts

  private static func isNull(_ input: ClaudeInput) -> Bool {
    var word = input, text = input
    return (try? word.plain(8)) == "null" && ((try? text.text(8)) ?? nil) == nil
  }

  private static func whole(_ input: inout ClaudeInput) throws -> Int? {
    if let value = try input.digits() { return value }
    return try input.plain(40).flatMap(Double.init).flatMap { Int(exactly: $0) }.flatMap { (0...4_000_000_000_000_000).contains($0) ? $0 : nil }
  }

  /// A number stays one and a text stays one: the server would not know the other.
  private static func id(_ input: inout ClaudeInput) throws -> ID? {
    var copy = input
    if let text = try copy.text(256) {
      input = copy
      return text.cut ? nil : .text(text.value)
    }
    return try input.plain(40).flatMap(Int.init).map(ID.number)
  }

  private static func status(_ input: inout ClaudeInput) throws -> Status? {
    var type: String?, waits = false
    _ = try input.object { input, key in
      switch key {
      case "type": type = try input.text(64)?.value
      case "activeFlags": _ = try input.array { input in if try input.text(64) != nil { waits = true } }
      default: try input.skip()
      }
    }
    switch type {
    case "idle": return .idle
    case "active": return .active(waits: waits)
    case "systemError": return .failed
    case "notLoaded": return .unloaded
    default: return nil
    }
  }

  /// `preview` is the person's first message, so it's skipped like the turns.
  private static func thread(_ input: inout ClaudeInput) throws -> Thread? {
    var thread = Thread()
    _ = try input.object { input, key in
      switch key {
      case "id": thread.id = try input.text(128)?.value ?? ""
      case "parentThreadId": thread.parent = try input.text(128)?.value
      case "name": thread.name = try input.text(400)?.value
      case "model": thread.model = try input.text(256)?.value
      case "cwd": thread.folder = try input.text(4096)?.value
      case "createdAt": thread.created = try input.plain(40).flatMap(Double.init)
      case "status": thread.status = try status(&input)
      case "ephemeral": thread.isPassing = try input.plain(8) == "true"
      default: try input.skip()
      }
    }
    return thread.id.isEmpty ? nil : thread
  }

  private static func item(_ input: inout ClaudeInput) throws -> Item? {
    var item = Item()
    _ = try input.object { input, key in
      switch key {
      case "id": item.id = try input.text(256)?.value ?? ""
      case "type": item.type = try input.text(64)?.value ?? ""
      case "command": item.command = try input.text(Self.bodyLimit)
      case "status": item.status = try input.text(64)?.value
      case "source": item.source = try input.text(64)?.value
      case "tool": item.tool = try input.text(200)?.value
      case "commandActions": _ = try input.array { input in
        var action = Action()
        _ = try input.object { input, key in
          switch key {
          case "type": action.type = try input.text(64)?.value ?? ""
          case "name": action.name = try input.text(400)?.value
          default: try input.skip()
          }
        }
        item.actions.append(action)
      }
      case "changes": item.changes = try changes(&input)
      default: try input.skip()
      }
    }
    return item.id.isEmpty ? nil : item
  }

  private static func changes(_ input: inout ClaudeInput) throws -> [Change] {
    var all: [Change] = []
    _ = try input.array { input in
      var change = Change()
      _ = try input.object { input, key in
        switch key {
        case "path":
          let path = try input.text(4096)
          (change.path, change.isCut) = (path?.value ?? "", change.isCut || path?.cut != false)
        case "kind": _ = try input.object { input, key in
          switch key {
          case "type": change.kind = try input.text(64)?.value ?? ""
          case "move_path":
            let path = try input.text(4096)
            (change.to, change.isCut) = (path?.value, change.isCut || path?.cut == true)
          default: try input.skip()
          }
        }
        default: try input.skip()
        }
      }
      all.append(change)
    }
    return all
  }

  private static func count(_ input: inout ClaudeInput) throws -> Count? {
    var count = Count(), known = 0
    _ = try input.object { input, key in
      func number() throws -> Int { if let value = try whole(&input) { known += 1; return value } else { return 0 } }
      switch key {
      case "totalTokens": count.all = try number()
      case "inputTokens": count.input = try number()
      case "cachedInputTokens": count.cached = try number()
      case "outputTokens": count.output = try number()
      default: try input.skip()
      }
    }
    return known == 4 && count.cached <= count.input ? count : nil
  }

  private static func window(_ input: inout ClaudeInput) throws -> Window? {
    var window = Window()
    _ = try input.object { input, key in
      switch key {
      case "usedPercent": window.used = try input.plain(40).flatMap(Double.init)
      case "windowDurationMins": window.minutes = try whole(&input)
      case "resetsAt": window.resets = try whole(&input)
      default: try input.skip()
      }
    }
    return window.used == nil ? nil : window
  }

  private static func offers(_ input: inout ClaudeInput) throws -> [Offer] {
    var offers: [Offer] = []
    let isList = try input.array { input in
      var copy = input
      if let word = try copy.text(64) {
        input = copy
        offers.append(["accept": .accept, "decline": .decline, "cancel": .cancel][word.value] ?? .other)
        return
      }
      var tokens: [String]?, odd = false
      _ = try input.object { input, key in
        guard key == "acceptWithExecpolicyAmendment" else { odd = true; return try input.skip() }
        _ = try input.object { input, key in
          guard key == "execpolicy_amendment" else { odd = true; return try input.skip() }
          var all: [String] = []
          let isList = try input.array { input in
            guard let token = try input.text(1000), !token.cut else { odd = true; return }
            all.append(token.value)
          }
          tokens = isList ? all : nil
        }
      }
      offers.append(odd ? .other : tokens.map { $0.isEmpty ? .other : .rule($0) } ?? .other)
    }
    return isList ? offers : [.other]
  }

  // MARK: Out

  static func json(_ text: String) -> String { String(decoding: (try? JSONEncoder().encode(text)) ?? Data("\"\"".utf8), as: UTF8.self) }
  static func json(_ list: [String]) -> String { "[" + list.map(json).joined(separator: ",") + "]" }

  /// Everything the server can announce in 0.179.0 and 0.180.0, except the few that Orbit uses.
  /// Among them are all the streams of text, and `turn/completed`, which carries the last reply.
  static let unwanted = """
    account/gatewayOAuth/changed account/login/completed account/updated app/list/updated autoApprovalReview/strictReviewRequired
    command/exec/outputDelta configWarning deprecationNotice error externalAgentConfig/import/completed externalAgentConfig/import/progress
    fs/changed fuzzyFileSearch/sessionCompleted fuzzyFileSearch/sessionUpdated guardianWarning hook/completed hook/started
    item/agentMessage/delta item/autoApprovalReview/completed item/autoApprovalReview/started item/commandExecution/outputDelta
    item/commandExecution/terminalInteraction item/fileChange/outputDelta item/mcpToolCall/progress item/plan/delta
    item/reasoning/summaryPartAdded item/reasoning/summaryTextDelta item/reasoning/textDelta mcpServer/event/stream/notification
    mcpServer/oauthLogin/completed mcpServer/startupStatus/updated model/rerouted model/safetyBuffering/updated model/verification
    modelProvider/authRecoveryCompleted modelProvider/authRecoveryStarted process/exited process/outputDelta project/changed
    rawResponse/completed rawResponseItem/completed remoteControl/status/changed skills/changed thread/archived thread/attachment/updated
    thread/compacted thread/environment/connected thread/environment/disconnected thread/goal/cleared thread/goal/updated
    thread/prediction/updated thread/project/updated thread/queue/changed thread/readState/changed thread/realtime/closed
    thread/realtime/error thread/realtime/item/completed thread/realtime/item/started thread/realtime/item/transcript/delta
    thread/realtime/itemAdded thread/realtime/outputAudio/delta thread/realtime/sdp thread/realtime/started
    thread/realtime/transcript/delta thread/realtime/transcript/done thread/reverted thread/sample/textDelta thread/search/partial
    thread/section/changed thread/unarchived turn/completed turn/diff/updated turn/moderationMetadata turn/plan/updated turn/started
    warning windows/worldWritableWarning windowsSandbox/setupCompleted
    """.split(whereSeparator: \.isWhitespace).map(String.init)
  /// What the facts come from. The second connection, the only one that wakes Orbit, refuses these too.
  static let wanted = ["thread/started", "thread/status/changed", "thread/closed", "thread/deleted", "thread/name/updated", "thread/settings/updated",
                       "thread/tokenUsage/updated", "item/started", "item/completed", "item/fileChange/patchUpdated", "account/rateLimits/updated"]
}
