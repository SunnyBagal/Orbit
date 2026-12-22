import Foundation

/// The tokens of each request, as Claude Code's own telemetry reports them to this Mac and to nobody else.
/// Like the notes, they wait in a socket until Orbit's clipboard check: nothing here wakes it.
final class ClaudeTokens {
  /// Where Claude Code sends them, and the secret that comes with each report.
  struct Place: Equatable, Sendable {
    let port: UInt16
    let secret: String

    static let mark = "Authorization=Bearer orbit-"
    var url: String { "http://127.0.0.1:\(port)/v1/logs" }
    /// In the order they're written. Claude Code reads them once, when a session starts.
    var settings: [(String, String)] {
      [("CLAUDE_CODE_ENABLE_TELEMETRY", "1"), ("OTEL_LOGS_EXPORTER", "otlp"), ("OTEL_EXPORTER_OTLP_LOGS_PROTOCOL", "http/json"),
       ("OTEL_EXPORTER_OTLP_LOGS_ENDPOINT", url), ("OTEL_EXPORTER_OTLP_LOGS_HEADERS", "Authorization=Bearer " + secret)]
    }

    /// A free port and a new secret.
    static func new() -> Place? {
      let secret = "orbit-" + (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
      for _ in 0..<20 {
        let port = UInt16.random(in: 20_000..<48_000)
        if let fd = ClaudeTokens.bound(port) { Darwin.close(fd); return Place(port: port, secret: secret) }
      }
      return nil
    }
  }

  /// One request to the model.
  struct Request: Equatable, Sendable {
    var session = "", id = ""
    var input = 0, output = 0, cache = 0 // `input` is all that was read new, `cache` what was read from the cache
    var milliseconds = 0
    var isMain = false, isGuess = false

    /// Real output over the request's whole time. Nil when Claude Code only estimated it.
    var rate: Double? {
      let rate = Double(output) / Double(max(milliseconds, 1)) * 1000
      return isMain && !isGuess && output > 0 && milliseconds > 0 && rate <= 100_000 ? rate : nil
    }
  }

  private struct Caller { var bytes: [UInt8] = []; let since: Date }
  static let bodyLimit = 4 << 20, callerLimit = 32
  private static let headLimit = 16 << 10

  private let place: Place
  private let fd: Int32
  private var callers: [Int32: Caller] = [:]
  private var seen: Set<String> = [], order: [String] = []

  /// Nil while something else has the port. Only probes pass a socket of their own.
  init?(_ place: Place, on fd: Int32? = nil) {
    guard let fd = fd ?? Self.bound(place.port) else { return nil }
    guard Darwin.listen(fd, 64) == 0 else { Darwin.close(fd); return nil }
    (self.place, self.fd) = (place, fd)
  }

  deinit {
    callers.keys.forEach { Darwin.close($0) }
    Darwin.close(fd)
  }

  /// Only this Mac can reach it.
  private static func bound(_ port: UInt16) -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, 4)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
    let joined = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard joined == 0 else { Darwin.close(fd); return nil }
    ChatChannel.prepare(fd)
    return fd
  }

  /// Everything that waits, each request once. It never waits itself.
  func drain(at now: Date) -> [Request] {
    for _ in 0..<64 {
      let caller = Darwin.accept(fd, nil, nil)
      guard caller >= 0 else { break }
      ChatChannel.prepare(caller)
      if callers.count >= Self.callerLimit, let oldest = callers.min(by: { $0.value.since < $1.value.since })?.key { drop(oldest) }
      callers[caller] = Caller(since: now)
    }
    var requests: [Request] = []
    for caller in Array(callers.keys) {
      let isOpen = read(caller)
      switch Self.body(callers[caller]!.bytes, place) {
      case .whole(let body):
        reply(caller, "200 OK")
        requests += ((try? Self.requests(ClaudeInput(body))) ?? []).filter(isNew)
      case .refused(let why): reply(caller, why)
      case .partial: if !isOpen || now > callers[caller]!.since + 10 || now < callers[caller]!.since { drop(caller) }
      }
    }
    return requests
  }

  private func read(_ caller: Int32) -> Bool {
    var room = [UInt8](repeating: 0, count: 64 << 10)
    while callers[caller]!.bytes.count <= Self.headLimit + Self.bodyLimit {
      let count = Darwin.read(caller, &room, room.count)
      if count < 0, errno == EINTR { continue }
      if count < 0 { return errno == EAGAIN }
      guard count > 0 else { return false }
      callers[caller]!.bytes += room.prefix(count)
    }
    return true
  }

  private func reply(_ caller: Int32, _ status: String) {
    let text = Array("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}".utf8)
    _ = send(caller, text, text.count, 0)
    drop(caller)
  }

  private func drop(_ caller: Int32) {
    callers[caller] = nil
    Darwin.close(caller)
  }

  /// Claude Code sends a report again when it didn't get the reply.
  private func isNew(_ request: Request) -> Bool {
    guard seen.insert(request.id).inserted else { return false }
    order.append(request.id)
    if order.count > 4096 {
      order.prefix(2048).forEach { seen.remove($0) }
      order.removeFirst(2048)
    }
    return true
  }

  // MARK: Reading

  enum Body: Equatable { case partial, whole([UInt8]), refused(String) }

  /// The body of one HTTP request, once the secret in its head is right.
  static func body(_ bytes: [UInt8], _ place: Place) -> Body {
    let limit = min(bytes.count, headLimit)
    guard let end = (0..<max(0, limit - 3)).first(where: { bytes[$0] == 13 && bytes[$0 + 1] == 10 && bytes[$0 + 2] == 13 && bytes[$0 + 3] == 10 }) else {
      return bytes.count >= headLimit ? .refused("431 Request Header Fields Too Large") : .partial
    }
    guard let head = String(validating: bytes[..<end], as: UTF8.self) else { return .refused("400 Bad Request") }
    let lines = head.components(separatedBy: "\r\n")
    guard lines[0] == "POST /v1/logs HTTP/1.1" else { return .refused("404 Not Found") }
    var fields: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { return .refused("400 Bad Request") }
      let name = line[..<colon].lowercased()
      guard fields[name] == nil else { return .refused("400 Bad Request") }
      fields[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    guard isSame(fields["authorization"] ?? "", "Bearer " + place.secret) else { return .refused("401 Unauthorized") }
    guard fields["content-encoding"] ?? "identity" == "identity" else { return .refused("415 Unsupported Media Type") }
    let rest = bytes[(end + 4)...]
    if let coding = fields["transfer-encoding"] {
      guard coding.lowercased() == "chunked", fields["content-length"] == nil else { return .refused("400 Bad Request") }
      return chunks(rest)
    }
    guard let text = fields["content-length"], text.allSatisfy({ $0.isASCII && $0.isNumber }), let length = Int(text) else { return .refused("411 Length Required") }
    guard length <= bodyLimit else { return .refused("413 Content Too Large") }
    guard rest.count <= length else { return .refused("400 Bad Request") }
    return rest.count == length ? .whole(Array(rest)) : .partial
  }

  private static func chunks(_ bytes: ArraySlice<UInt8>) -> Body {
    var at = bytes.startIndex, body: [UInt8] = []
    while true {
      guard let end = bytes[at...].prefix(20).firstIndex(of: 10) else { return bytes.endIndex - at >= 20 ? .refused("400 Bad Request") : .partial }
      guard end > at, bytes[end - 1] == 13, let size = Int(String(decoding: bytes[at..<(end - 1)], as: UTF8.self), radix: 16), size >= 0 else { return .refused("400 Bad Request") }
      guard body.count + size <= bodyLimit else { return .refused("413 Content Too Large") }
      let next = end + 1 + size + 2
      guard bytes.endIndex >= next else { return .partial }
      guard bytes[next - 2] == 13, bytes[next - 1] == 10 else { return .refused("400 Bad Request") }
      if size == 0 { return next == bytes.endIndex ? .whole(body) : .refused("400 Bad Request") }
      body += bytes[(end + 1)..<(next - 2)]
      at = next
    }
  }

  /// Takes the same time wherever they differ.
  private static func isSame(_ one: String, _ other: String) -> Bool {
    let (one, other) = (Array(one.utf8), Array(other.utf8))
    return one.count == other.count && zip(one, other).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
  }

  /// Of all that telemetry holds, only `api_request` counts, and of that only the values named here.
  static func requests(_ input: ClaudeInput) throws -> [Request] {
    var input = input, requests: [Request] = []
    func inside(_ input: inout ClaudeInput, _ name: String, _ each: (inout ClaudeInput) throws -> Void) throws {
      _ = try input.object { input, key in
        if key == name { _ = try input.array(each) } else { try input.skip() }
      }
    }
    try inside(&input, "resourceLogs") { try inside(&$0, "scopeLogs") { try inside(&$0, "logRecords") { input in
      var values: [String: String] = [:]
      try inside(&input, "attributes") { input in
        var name: String?
        _ = try input.object { input, key in
          switch key {
          case "key": name = try input.text(64)?.value
          case "value":
            guard let name, wanted.contains(name) else { return try input.skip() }
            _ = try input.object { input, _ in values[name] = try input.plain(128) }
          default: try input.skip()
          }
        }
      }
      if let request = request(values) { requests.append(request) }
    } } }
    try input.finish()
    return requests
  }

  private static let wanted: Set<String> = ["event.name", "session.id", "event.sequence", "event.timestamp", "request_id", "input_tokens", "output_tokens",
                                            "cache_read_tokens", "cache_creation_tokens", "duration_ms", "query_source", "request_status", "agent_id"]

  private static func request(_ values: [String: String]) -> Request? {
    func count(_ name: String) -> Int? { values[name].flatMap(Double.init).flatMap { (0...100_000_000).contains($0) ? Int($0) : nil } }
    guard values["event.name"] == "api_request", let session = values["session.id"], !session.isEmpty,
          let input = count("input_tokens"), let output = count("output_tokens") else { return nil }
    var request = Request()
    request.session = session
    request.id = ["event.sequence", "event.timestamp", "request_id"].reduce(session) { $0 + "\n" + (values[$1] ?? "") }
    (request.input, request.output) = (input + (count("cache_creation_tokens") ?? 0), output)
    request.cache = count("cache_read_tokens") ?? 0
    request.milliseconds = count("duration_ms") ?? 0
    request.isMain = values["agent_id"] == nil && values["query_source"]?.hasPrefix("repl_main_thread") == true
    request.isGuess = values["request_status"] != nil
    return request
  }
}
