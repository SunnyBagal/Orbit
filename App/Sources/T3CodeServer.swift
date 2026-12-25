import Foundation

/// The T3 Code server on this Mac, as its own `server-runtime.json` describes it. T3 leaves that file
/// behind after a crash, so it counts only while the same process lives. No other file of T3's is read.
struct T3CodeServer: Equatable, Sendable {
  enum Found: Equatable, Sendable {
    case running(T3CodeServer)
    case gone // no server, or the file outlived it
    case remote // not on this Mac's loopback
    case unreadable // can't tell
  }
  typealias Process = @Sendable (pid_t) -> AgentProcess.ID?

  let process: AgentProcess.ID
  let origin: String // rebuilt from its parts, never copied from the file
  let started: Date

  static let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3/userdata")

  static func find(in folder: URL, process: Process = T3CodeServer.live) -> Found {
    let file = open(folder.appendingPathComponent("server-runtime.json").path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard file >= 0 else { return errno == ENOENT ? .gone : .unreadable }
    let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
    var info = stat()
    guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
          info.st_size > 0, info.st_size <= 65_536,
          let data = try? handle.read(upToCount: 65_536),
          let state = try? JSONDecoder().decode(State.self, from: data), state.version == 1,
          let started = T3CodeWire.date(state.startedAt) else { return .unreadable }
    // A process born after the file was written only has the old server's number. A minute allows for a clock change.
    guard let id = process(state.pid), Double(id.birth) / 1_000_000 <= started.timeIntervalSince1970 + 60 else { return .gone }
    guard let parts = URLComponents(string: state.origin), parts.scheme == "http", let host = parts.host,
          ["127.0.0.1", "localhost", "[::1]", "::1"].contains(host), parts.port == state.port,
          (1...65_535).contains(state.port), parts.user == nil, parts.password == nil,
          parts.path.isEmpty, parts.query == nil, parts.fragment == nil else { return .remote }
    return .running(.init(process: id, origin: "http://\(literal(host, id, state.port).rawValue):\(state.port)", started: started))
  }

  /// Always an address, never the name localhost, which can lead to either of the two. T3 also writes
  /// 127.0.0.1 when it listens on "::", so it's the one its process holds.
  private static func literal(_ host: String, _ process: AgentProcess.ID, _ port: Int) -> T3CodeSocket.Host {
    if host == "::1" || host == "[::1]" { return .six }
    return !T3CodeSocket.holds(process, .four, port) && T3CodeSocket.holds(process, .six, port) ? .six : .four
  }

  /// Whether a request to this address, sent now, reaches T3's own process.
  func answers(_ request: URLRequest) -> Bool {
    guard let url = request.url, url.absoluteString.hasPrefix(origin + "/"), let port = url.port,
          let host = [T3CodeSocket.Host.four, .six].first(where: { origin == "http://\($0.rawValue):\(port)" }) else { return false }
    return T3CodeSocket.holds(process, host, port)
  }

  /// This user's process with that number, if it lives.
  static func live(_ pid: pid_t) -> AgentProcess.ID? {
    guard pid > 1 else { return nil }
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
          info.pbi_uid == getuid(), info.pbi_status != SZOMB else { return nil }
    return .init(pid: pid, birth: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec)
  }

  private struct State: Decodable {
    let version: Int, pid: pid_t, port: Int
    let origin, startedAt: String
  }
}

enum T3CodeFailure: Error, Equatable {
  case refused // the sign-in is no longer good
  case outdated // no MCP events, so older than 0.1.12
  case unreachable // gone, broken off, too large or not understood
}

struct T3CodeReply: Sendable {
  let status: Int
  let body: AsyncThrowingStream<Data, any Error>
}

/// Everything Orbit sends to T3 goes through here, so a probe can stand in for the server.
protocol T3CodeTransport: Sendable {
  func open(_ request: URLRequest, stream: Bool) async throws -> T3CodeReply
  /// The only way the adapter sends. The real one sends nothing unless `server` holds the port.
  func open(_ request: URLRequest, stream: Bool, to server: T3CodeServer) async throws -> T3CodeReply
}

extension T3CodeTransport {
  /// For a stand-in, which has no port. `T3CodeWeb` has its own.
  func open(_ request: URLRequest, stream: Bool, to server: T3CodeServer) async throws -> T3CodeReply {
    try await open(request, stream: stream)
  }

  func read(_ request: URLRequest, limit: Int, from server: T3CodeServer) async throws -> Data {
    try await read(open(request, stream: false, to: server), limit)
  }

  func read(_ request: URLRequest, limit: Int) async throws -> Data {
    try await read(open(request, stream: false), limit)
  }

  /// A whole reply, unless it's larger than `limit`.
  private func read(_ reply: T3CodeReply, _ limit: Int) async throws -> Data {
    try T3CodeWire.check(reply.status)
    var data = Data()
    for try await part in reply.body {
      guard data.count + part.count <= limit else { throw T3CodeFailure.unreachable }
      data.append(part)
    }
    try Task.checkCancellation()
    return data
  }
}

/// Plain HTTP to this Mac: no proxy, cookies, cache or saved logins, and no redirects, which could
/// carry the token elsewhere. Each request has a session, and so a connection, of its own: a kept one
/// that broke would be opened again without a look at who holds the port now.
final class T3CodeWeb: T3CodeTransport {
  private let protocols: [AnyClass]?

  init(protocols: [AnyClass]? = nil) { self.protocols = protocols }

  private func session(quiet: TimeInterval, whole: TimeInterval) -> URLSession {
    let setup = URLSessionConfiguration.ephemeral
    setup.connectionProxyDictionary = [:]
    setup.httpCookieStorage = nil
    setup.urlCredentialStorage = nil
    setup.urlCache = nil
    setup.waitsForConnectivity = false
    setup.timeoutIntervalForRequest = quiet
    setup.timeoutIntervalForResource = whole
    if let protocols { setup.protocolClasses = protocols }
    return URLSession(configuration: setup)
  }

  func open(_ request: URLRequest, stream: Bool, to server: T3CodeServer) async throws -> T3CodeReply {
    try await open(request, stream: stream) { server.answers(request) }
  }

  func open(_ request: URLRequest, stream: Bool) async throws -> T3CodeReply {
    try await open(request, stream: stream) { true }
  }

  private func open(_ request: URLRequest, stream: Bool, if right: () -> Bool) async throws -> T3CodeReply {
    // Longer than two heartbeats, so only a dead stream runs out.
    let session = stream ? session(quiet: T3CodeWire.heartbeat * 2 + 60, whole: 7 * 86_400) : session(quiet: 10, whole: 20)
    defer { session.finishTasksAndInvalidate() }
    let task = session.dataTask(with: request)
    let exchange = Exchange()
    task.delegate = exchange
    // Last, so that as little as possible comes between the look and the connection.
    guard right() else { task.cancel(); throw T3CodeFailure.unreachable }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { exchange.start(task, $0) }
    } onCancel: { task.cancel() }
  }

  /// One request. The lock only covers the hand-over from the caller to the session's own queue.
  private final class Exchange: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var head: CheckedContinuation<T3CodeReply, any Error>?
    private let body = AsyncThrowingStream<Data, any Error>.makeStream()

    func start(_ task: URLSessionDataTask, _ head: CheckedContinuation<T3CodeReply, any Error>) {
      lock.withLock { self.head = head }
      body.continuation.onTermination = { _ in task.cancel() }
      task.resume()
    }

    private func takeHead() -> CheckedContinuation<T3CodeReply, any Error>? {
      lock.withLock { defer { head = nil }; return head }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
      completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      takeHead()?.resume(returning: T3CodeReply(status: status, body: body.stream))
      completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
      body.continuation.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
      takeHead()?.resume(throwing: error ?? T3CodeFailure.unreachable)
      body.continuation.finish(throwing: error)
    }
  }
}

/// T3's MCP messages. Only the fields Orbit uses are named, so titles, links, folders and questions
/// are dropped while decoding, and a field T3 adds later changes nothing.
enum T3CodeWire {
  static let heartbeat: TimeInterval = 300 // the longest T3 grants
  static let needsInput = "thread.needs_input", inputResolved = "thread.input_resolved"
  private static let version = "2026-07-28"

  static func check(_ status: Int) throws {
    switch status {
    case 200..<300: return
    case 401, 403: throw T3CodeFailure.refused
    case 400, 404, 405, 406: throw T3CodeFailure.outdated
    default: throw T3CodeFailure.unreachable
    }
  }

  static func check(_ error: Problem?) throws {
    switch error?.code {
    case nil: return
    case -32_024: throw T3CodeFailure.refused
    case -32_601, -32_023, -32_022: throw T3CodeFailure.outdated // no such method, event or version
    default: throw T3CodeFailure.unreachable
    }
  }

  static func request(_ origin: String, _ path: String) throws -> URLRequest {
    guard let url = URL(string: origin + path) else { throw T3CodeFailure.unreachable }
    return URLRequest(url: url)
  }

  static func call(_ origin: String, token: String, method: String, _ params: [String: Any] = [:]) throws -> URLRequest {
    var request = try request(origin, "/mcp"), params = params
    params["_meta"] = [
      "io.modelcontextprotocol/protocolVersion": version,
      "io.modelcontextprotocol/clientCapabilities": ["extensions": ["io.modelcontextprotocol/events": [String: Any]()]],
      "io.modelcontextprotocol/clientInfo": ["name": "Soltro", "version": "1"]
    ] as [String: Any]
    request.httpMethod = "POST"
    request.httpBody = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version")
    request.setValue(method, forHTTPHeaderField: "Mcp-Method")
    if let name = params["name"] as? String { request.setValue(name, forHTTPHeaderField: "Mcp-Name") }
    return request
  }

  static func date(_ text: String?) -> Date? {
    guard let text else { return nil }
    return (try? Date(text, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)))
      ?? (try? Date(text, strategy: .iso8601))
  }

  struct Problem: Decodable { let code: Int }

  struct Environment: Decodable { let environmentId: String }

  struct Message<Result: Decodable>: Decodable {
    struct Params: Decodable { let truncated: Bool?, data: Event?, error: Problem? }
    let method: String?, params: Params?, result: Result?, error: Problem?
  }

  struct Nothing: Decodable {}

  struct Event: Decodable {
    let type: String
    let threadId, requestId, occurredAt: String?
  }

  struct Events: Decodable {
    struct Kind: Decodable { let name: String, delivery: [String]? }
    let events: [Kind]
  }

  struct Tool<Content: Decodable>: Decodable { let structuredContent: Content?, isError: Bool? }

  struct Page: Decodable { let threads: [Thread], nextCursor: Int?, total: Int }

  struct Thread: Decodable {
    let id, status: String
    let provider, model: String?
    let created: Date?
    let waiting: Bool
    let hidden: Bool // archived, or an old copy of a thread that moved

    private enum Key: String, CodingKey {
      case threadId, status, providerInstanceId, model, createdAt, waitingForInput, archivedAt, movedTo
    }

    init(from decoder: any Decoder) throws {
      let box = try decoder.container(keyedBy: Key.self)
      id = try box.decode(String.self, forKey: .threadId)
      status = try box.decode(String.self, forKey: .status)
      provider = try? box.decodeIfPresent(String.self, forKey: .providerInstanceId)
      model = (try? box.decodeIfPresent(String.self, forKey: .model)).flatMap { $0.isEmpty ? nil : String($0.prefix(100)) }
      created = T3CodeWire.date(try? box.decodeIfPresent(String.self, forKey: .createdAt))
      waiting = (try? box.decodeIfPresent(Bool.self, forKey: .waitingForInput)) ?? false
      hidden = try [Key.archivedAt, .movedTo].contains { try box.contains($0) && !box.decodeNil(forKey: $0) }
    }
  }

  /// Cuts a stream into its messages, wherever the network cut the bytes.
  struct Lines {
    static let limit = 262_144
    private var line = Data(), message = Data()

    mutating func add(_ part: Data) throws -> [Data] {
      var out: [Data] = [], rest = part[...]
      while let end = rest.firstIndex(of: 10) {
        line.append(rest[..<end])
        rest = rest[rest.index(after: end)...]
        if line.last == 13 { line.removeLast() }
        if line.isEmpty {
          if !message.isEmpty { out.append(message) }
          message = Data()
        } else if line.starts(with: Data("data:".utf8)) {
          let text = line.dropFirst(5)
          message.append(text.first == 32 ? text.dropFirst() : text)
          message.append(10)
        }
        line = Data()
        guard message.count <= Self.limit else { throw T3CodeFailure.unreachable }
      }
      line.append(rest)
      guard line.count <= Self.limit else { throw T3CodeFailure.unreachable }
      return out
    }
  }
}
