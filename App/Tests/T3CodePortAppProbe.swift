import AppKit
import CryptoKit
import os

/// Who really listens on T3's port. The sockets are real: this process and a copy of it open them. The
/// probe sandbox lets no request out, so a `URLProtocol` under the real `T3CodeWeb` answers for T3 and
/// counts what Orbit sent. No T3, no Keychain, no browser.
@main
@MainActor
enum T3CodePortAppProbe {
  private static var passed = 0
  private static var failed: [String] = []

  private static func check(_ name: String, _ ok: Bool) {
    if ok { passed += 1 } else { failed.append(name); print("MISS " + name) }
  }

  private static func part(_ name: String, _ body: () async throws -> Void) async {
    let before = passed
    do { try await body() } catch { check("\(name) threw \(error)", false) }
    print("PART \(name): \(passed - before) passed")
  }

  static func main() async throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    let arguments = CommandLine.arguments
    if arguments.count == 4, arguments[1] == "hold" { return hold(arguments[2], UInt16(arguments[3]) ?? 0) }
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    await part("right process") { try await verifyRight() }
    await part("another process") { try await verifyStranger() }
    await part("any address") { try await verifyAnyAddress() }
    await part("IPv6") { try await verifySix() }
    await part("taken between two calls") { try await verifyTaken() }
    await part("sign-in") { try await verifySignIn() }
    print("CHECKS \(passed) passed, \(failed.count) missed")
    guard failed.isEmpty else { exit(1) }
    print("PASS only T3's own listener is spoken to")
  }

  // MARK: Sockets

  /// Listens on 127.0.0.1, 0.0.0.0, ::1 or :: (both families), as Node does.
  private nonisolated static func listener(_ address: String, _ port: UInt16) -> (file: Int32, port: UInt16)? {
    let six = address.contains(":"), file = socket(six ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
    var on: Int32 = 1, off: Int32 = 0, bound: Int32
    setsockopt(file, SOL_SOCKET, SO_REUSEADDR, &on, 4)
    if six {
      setsockopt(file, IPPROTO_IPV6, IPV6_V6ONLY, &off, 4)
      var place = sockaddr_in6()
      place.sin6_family = sa_family_t(AF_INET6)
      place.sin6_port = port.bigEndian
      inet_pton(AF_INET6, address, &place.sin6_addr)
      bound = withUnsafePointer(to: &place) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(file, $0, 28) } }
    } else {
      var place = sockaddr_in()
      place.sin_family = sa_family_t(AF_INET)
      place.sin_port = port.bigEndian
      inet_pton(AF_INET, address, &place.sin_addr)
      bound = withUnsafePointer(to: &place) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(file, $0, 16) } }
    }
    guard bound == 0, listen(file, 8) == 0 else { close(file); return nil }
    var place = sockaddr_in6(), size = socklen_t(28) // the port sits in the same bytes for both families
    _ = withUnsafeMutablePointer(to: &place) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(file, $0, &size) } }
    return (file, UInt16(bigEndian: place.sin6_port))
  }

  /// The copy's whole life: listen, say on which port, stay until the pipe closes.
  private nonisolated static func hold(_ address: String, _ port: UInt16) {
    let mine = listener(address, port)
    FileHandle.standardOutput.write(Data("PORT \(mine?.port ?? 0)\n".utf8))
    _ = FileHandle.standardInput.readDataToEndOfFile()
  }

  private final class Copy {
    let process = Process(), input = Pipe()
    let port: UInt16

    init(_ address: String, _ port: UInt16 = 0) throws {
      let output = Pipe()
      process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
      process.arguments = ["hold", address, String(port)]
      process.standardInput = input
      process.standardOutput = output
      try process.run()
      var text = ""
      while !text.contains("PORT ") || !text.hasSuffix("\n") {
        let part = output.fileHandleForReading.availableData
        guard !part.isEmpty else { throw CocoaError(.fileReadUnknown) }
        text += String(decoding: part, as: UTF8.self)
      }
      self.port = UInt16(text.components(separatedBy: "PORT ")[1].prefix { $0.isNumber }) ?? 0
      guard self.port > 0 else { throw CocoaError(.fileReadUnknown) }
    }

    func end() {
      try? input.fileHandleForWriting.close()
      process.waitUntilExit()
    }
  }

  // MARK: Fixtures

  private struct Fixture {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let tokens = T3PortTokens(), door = T3PortDoor(), clock = T3PortClock()
    let adapter: T3CodeAdapter

    init(pid: pid_t, port: UInt16, host: String = "127.0.0.1", signedIn: Bool = true) throws {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let started = Date().addingTimeInterval(1).formatted(.iso8601)
      let text = #"{"version":1,"pid":\#(pid),"port":\#(port),"origin":"http://\#(host):\#(port)","startedAt":"\#(started)"}"#
      try Data(text.utf8).write(to: folder.appendingPathComponent("server-runtime.json"))
      if signedIn { try tokens.save(.init(value: "made-up-token", expires: .distantFuture), for: "env-1") }
      let door = door, clock = clock
      adapter = T3CodeAdapter(.init(folder: folder, web: T3CodeWeb(protocols: [T3PortStub.self]), tokens: tokens,
                                    door: { door }, now: { clock.now }, patience: .seconds(20))) {}
      T3PortStub.reset()
    }

    /// One sweep, a while after the one before.
    func sweep() async -> T3CodeAdapter.Status {
      clock.move(400)
      _ = await adapter.changes()
      return await adapter.status
    }
  }

  /// The adapter opens its two streams beside the sweep, so they can arrive after it. Only then is a count final.
  private static func settled() async throws -> Int {
    let deadline = ContinuousClock.now + .seconds(5)
    while T3PortStub.streams < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    check("both streams are open", T3PortStub.streams == 2)
    return T3PortStub.requests
  }

  // MARK: Cases

  private static func verifyRight() async throws {
    guard let mine = listener("127.0.0.1", 0) else { throw CocoaError(.featureUnsupported) }
    let test = try Fixture(pid: getpid(), port: mine.port)
    check("T3's own listener is spoken to", await test.sweep() == .connected && T3PortStub.tokens > 0)
    check("at the address that was checked", T3PortStub.hosts == ["127.0.0.1"])
    await test.adapter.close()

    // Another program's "any address" on the same port doesn't get what goes to 127.0.0.1.
    let copy = try Copy("0.0.0.0", mine.port)
    let shared = try Fixture(pid: getpid(), port: mine.port)
    check("a wider listener elsewhere takes nothing away", await shared.sweep() == .connected)
    await shared.adapter.close()
    copy.end()
    close(mine.file)
  }

  private static func verifyStranger() async throws {
    let copy = try Copy("127.0.0.1")
    let test = try Fixture(pid: getpid(), port: copy.port)
    check("another process on the port isn't T3", await test.sweep() == .unreachable)
    check("it got nothing at all", T3PortStub.requests == 0)
    let end = await test.adapter.signIn { _ in T3PortStub.shown.withLock { $0 += 1 } }
    check("no sign-in starts there", end == .failed && T3PortStub.requests == 0 && T3PortStub.shown.withLock { $0 } == 0)
    check("signing out sends it nothing", await test.adapter.signOut() && T3PortStub.requests == 0 && test.tokens.count == 0)

    // The other way round: T3's process lives, and its parent took the port.
    guard let mine = listener("127.0.0.1", 0) else { throw CocoaError(.featureUnsupported) }
    let parent = try Fixture(pid: copy.process.processIdentifier, port: mine.port)
    check("nor is T3's parent", await parent.sweep() == .unreachable && T3PortStub.requests == 0)
    let real = try Fixture(pid: copy.process.processIdentifier, port: copy.port)
    check("the copy is, for its own port", await real.sweep() == .connected)
    await real.adapter.close()
    copy.end()

    close(mine.file)
    let nobody = try Fixture(pid: getpid(), port: mine.port)
    check("a port nobody listens on", await nobody.sweep() == .unreachable && T3PortStub.requests == 0)
  }

  private static func verifyAnyAddress() async throws {
    guard let mine = listener("0.0.0.0", 0) else { throw CocoaError(.featureUnsupported) }
    let test = try Fixture(pid: getpid(), port: mine.port)
    check("any address is T3's too", await test.sweep() == .connected && T3PortStub.hosts == ["127.0.0.1"])
    // macOS lets another program of this user take the exact address, and it then gets every connection.
    let copy = try Copy("127.0.0.1", mine.port)
    let before = try await settled()
    check("until someone sits on the exact one", await test.sweep() == .unreachable && T3PortStub.requests == before)
    copy.end()
    check("and again once they're gone", await test.sweep() == .connected)
    await test.adapter.close()
    close(mine.file)
  }

  private static func verifySix() async throws {
    guard let mine = listener("::1", 0) else { throw CocoaError(.featureUnsupported) }
    var test = try Fixture(pid: getpid(), port: mine.port, host: "[::1]")
    check("::1", await test.sweep() == .connected && T3PortStub.hosts == ["[::1]"])
    await test.adapter.close()
    let copy = try Copy("127.0.0.1", mine.port)
    test = try Fixture(pid: getpid(), port: mine.port, host: "localhost")
    check("localhost is the address T3 holds, not a stranger's", await test.sweep() == .connected && T3PortStub.hosts == ["[::1]"])
    await test.adapter.close()
    copy.end()
    close(mine.file)

    // "::" takes IPv4 too, but another user could take that half unseen. So Orbit uses the IPv6 half.
    guard let both = listener("::", 0) else { throw CocoaError(.featureUnsupported) }
    test = try Fixture(pid: getpid(), port: both.port)
    check(":: is reached by IPv6", await test.sweep() == .connected && T3PortStub.hosts == ["[::1]"])
    await test.adapter.close()
    close(both.file)

    guard let four = listener("127.0.0.1", 0) else { throw CocoaError(.featureUnsupported) }
    test = try Fixture(pid: getpid(), port: four.port, host: "localhost")
    check("localhost on IPv4", await test.sweep() == .connected && T3PortStub.hosts == ["127.0.0.1"])
    await test.adapter.close()
    close(four.file)
  }

  private static func verifyTaken() async throws {
    guard let mine = listener("127.0.0.1", 0) else { throw CocoaError(.featureUnsupported) }
    let test = try Fixture(pid: getpid(), port: mine.port)
    check("connected", await test.sweep() == .connected)
    let before = try await settled()
    close(mine.file)
    let copy = try Copy("127.0.0.1", mine.port)
    check("the next call isn't sent", await test.sweep() == .unreachable && T3PortStub.requests == before)
    for _ in 0..<5 { _ = await test.sweep() }
    check("nor is any try after it", T3PortStub.requests == before)
    copy.end()

    // Taken inside one sweep: after T3 said who it is, before the token.
    guard let again = listener("127.0.0.1", 0) else { throw CocoaError(.featureUnsupported) }
    let quick = try Fixture(pid: getpid(), port: again.port)
    T3PortStub.after("/.well-known/t3/environment") { close(again.file) }
    check("nor the token in the same sweep", await quick.sweep() == .unreachable && T3PortStub.tokens == 0 && T3PortStub.requests == 1)
  }

  private static func verifySignIn() async throws {
    guard let mine = listener("127.0.0.1", 0) else { throw CocoaError(.featureUnsupported) }
    let test = try Fixture(pid: getpid(), port: mine.port, signedIn: false)
    let door = test.door
    let good = await test.adapter.signIn { door.approve($0) }
    check("sign-in at the right one", good == .done && test.tokens.count == 1)

    // The port changes hands while the page is open: the code stays here.
    let late = try Fixture(pid: getpid(), port: mine.port, signedIn: false), lateDoor = late.door
    let end = await late.adapter.signIn { close(mine.file); lateDoor.approve($0) }
    check("a port taken meanwhile gets no code", end == .failed && !T3PortStub.paths.contains("/oauth/mcp/token") && late.tokens.count == 0)
  }
}

// MARK: Stand-ins

private final class T3PortClock: Sendable {
  private let time = OSAllocatedUnfairLock(initialState: Date())
  var now: Date { time.withLock { $0 } }
  func move(_ seconds: Double) { time.withLock { $0 += seconds } }
}

private final class T3PortTokens: T3CodeTokens, Sendable {
  private let kept = OSAllocatedUnfairLock(initialState: [String: T3CodeToken]())
  var count: Int { kept.withLock { $0.count } }
  func read(_ environment: String) throws -> T3CodeToken? { kept.withLock { $0[environment] } }
  func save(_ token: T3CodeToken, for environment: String) throws { kept.withLock { $0[environment] = token } }
  func remove(_ environment: String?) throws {
    kept.withLock { if let environment { $0[environment] = nil } else { $0 = [:] } }
  }
}

private final class T3PortDoor: T3CodeDoor, Sendable {
  private let answer = OSAllocatedUnfairLock<(@Sendable (String) -> String?)?>(initialState: nil)
  func open(_ answer: @escaping @Sendable (String) -> String?) async throws -> UInt16 {
    self.answer.withLock { $0 = answer }
    return 50_123
  }
  func close() {}

  /// The browser comes back from T3's page.
  func approve(_ page: URL) {
    let items = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let state = items.first { $0.name == "state" }?.value ?? "", port = page.port ?? 0
    _ = answer.withLock { $0 }?("GET /callback?code=code-1&state=\(state)&iss=http%3A%2F%2F127.0.0.1%3A\(port) HTTP/1.1")
  }
}

/// Answers as T3 0.1.17 does, and remembers what arrived.
private final class T3PortStub: URLProtocol, @unchecked Sendable {
  private struct Seen {
    var requests: [(host: String, path: String, token: Bool)] = []
    var streams = 0
    var after: [String: @Sendable () -> Void] = [:]
  }
  private static let seen = OSAllocatedUnfairLock(uncheckedState: Seen())
  static let shown = OSAllocatedUnfairLock(initialState: 0)
  static var requests: Int { seen.withLockUnchecked { $0.requests.count } }
  static var tokens: Int { seen.withLockUnchecked { $0.requests.count { $0.token } } }
  static var streams: Int { seen.withLockUnchecked { $0.streams } }
  static var hosts: Set<String> { seen.withLockUnchecked { Set($0.requests.map(\.host)) } }
  static var paths: [String] { seen.withLockUnchecked { $0.requests.map(\.path) } }
  static func reset() { seen.withLockUnchecked { $0 = Seen() }; shown.withLock { $0 = 0 } }
  static func after(_ path: String, _ act: @escaping @Sendable () -> Void) { seen.withLockUnchecked { $0.after[path] = act } }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    let url = request.url!, path = url.path, method = request.value(forHTTPHeaderField: "Mcp-Method")
    let host = String(url.absoluteString.dropFirst("http://".count).prefix { $0 != "/" }.replacing(/:[0-9]+$/, with: ""))
    let act = Self.seen.withLockUnchecked { seen in
      seen.requests.append((host, path, request.value(forHTTPHeaderField: "Authorization") != nil))
      if method == "events/stream" { seen.streams += 1 }
      return seen.after.removeValue(forKey: path)
    }
    let json: String? = switch (path, method) {
    case ("/.well-known/t3/environment", _): #"{"environmentId":"env-1"}"#
    case ("/oauth/mcp/register", _): #"{"client_id":"client.1"}"#
    case ("/oauth/mcp/token", _): #"{"access_token":"granted-1","token_type":"Bearer","expires_in":2592000,"scope":"orchestration:read"}"#
    case ("/mcp", "events/list"): #"{"result":{"events":[{"name":"thread.needs_input"},{"name":"thread.input_resolved"}]}}"#
    case ("/mcp", "tools/call"): #"{"result":{"structuredContent":{"threads":[],"nextCursor":null,"total":0}}}"#
    case ("/mcp", "events/stream"): nil // stays open
    default: "{}"
    }
    let head = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: head, cacheStoragePolicy: .notAllowed)
    act?()
    guard let json else { return }
    client?.urlProtocol(self, didLoad: Data(json.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}
