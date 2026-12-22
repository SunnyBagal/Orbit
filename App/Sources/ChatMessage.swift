import Darwin

// The browser extension's messages, as BrowserExtension/README.md describes them. The app and its helper
// both compile this file, and both check every message. No Foundation, so the helper stays small.

enum ChatSite: String, CaseIterable, Sendable { case chatgpt, claude, gemini, grok, higgsfield }

struct ChatMessage: Equatable, Sendable {
  static let limit = 1024
  let site: ChatSite
  let open: Bool
  let tab: UInt64
  let time: Int

  /// Exactly the four values, each once. Anything else is nil.
  init?(_ bytes: [UInt8], now: Int) {
    var text = Reader(bytes: bytes)
    var site: ChatSite?, open: Bool?, tab: UInt64?, time: UInt64?, count = 0
    guard text.take("{") else { return nil }
    repeat {
      guard let key = text.word(), text.take(":") else { return nil }
      count += 1
      switch key {
      case "site" where site == nil: site = text.word().flatMap(ChatSite.init)
      case "state" where open == nil: open = text.word().flatMap { ["open": true, "closed": false][$0] }
      case "tab" where tab == nil: tab = text.number()
      case "time" where time == nil: time = text.number()
      default: return nil
      }
    } while text.take(",")
    guard text.take("}"), text.ended, count == 4, let site, let open, let tab, tab < 1 << 53,
          let time, time <= now + 60 else { return nil }
    (self.site, self.open, self.tab, self.time) = (site, open, tab, Int(time))
  }

  var bytes: [UInt8] {
    Array("{\"site\":\"\(site.rawValue)\",\"state\":\"\(open ? "open" : "closed")\",\"tab\":\(tab),\"time\":\(time)}".utf8)
  }

  /// Only the JSON a valid message can contain: plain lowercase words and whole numbers.
  private struct Reader {
    let bytes: [UInt8]
    var at = 0

    private mutating func skipSpace() {
      while at < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[at]) { at += 1 }
    }

    private mutating func run(of range: ClosedRange<UInt8>) -> String? {
      let start = at
      while at < bytes.count, range.contains(bytes[at]) { at += 1 }
      return (1...16).contains(at - start) ? String(decoding: bytes[start..<at], as: UTF8.self) : nil
    }

    mutating func take(_ character: Unicode.Scalar) -> Bool {
      skipSpace()
      guard at < bytes.count, bytes[at] == UInt8(ascii: character) else { return false }
      at += 1
      return true
    }

    mutating func word() -> String? {
      guard take("\""), let word = run(of: 0x61...0x7A), at < bytes.count, bytes[at] == 0x22 else { return nil }
      at += 1
      return word
    }

    mutating func number() -> UInt64? {
      skipSpace()
      guard let digits = run(of: 0x30...0x39), digits == "0" || !digits.hasPrefix("0") else { return nil }
      return UInt64(digits)
    }

    var ended: Bool {
      mutating get { skipSpace(); return at == bytes.count }
    }
  }
}

/// Splits a stream into messages: a 4-byte length in the Mac's byte order, then that many bytes.
struct ChatFrames {
  struct Refused: Error {}
  private var waiting: [UInt8] = []

  mutating func add(_ bytes: some Sequence<UInt8>) { waiting.append(contentsOf: bytes) }

  /// nil until a whole message is here. Throws on a length no message can have.
  mutating func next() throws(Refused) -> [UInt8]? {
    guard waiting.count >= 4 else { return nil }
    let length = waiting.prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }  // Macs are little-endian
    guard (1...ChatMessage.limit).contains(length) else { throw Refused() }
    guard waiting.count >= 4 + length else { return nil }
    defer { waiting.removeFirst(4 + length) }
    return Array(waiting[4..<(4 + length)])
  }

  static func frame(_ bytes: [UInt8]) -> [UInt8] {
    withUnsafeBytes(of: UInt32(bytes.count).littleEndian, Array.init) + bytes
  }
}

/// One connection's open chats. Past the limit a new chat is left out, not refused.
struct ChatSet {
  static let limit = 200
  private(set) var open: [UInt64: ChatMessage] = [:]

  /// True only when the message changed something.
  mutating func apply(_ message: ChatMessage) -> Bool {
    if !message.open { return open.removeValue(forKey: message.tab) != nil }
    guard open[message.tab] == nil, open.count < Self.limit else { return false }
    open[message.tab] = message
    return true
  }
}
