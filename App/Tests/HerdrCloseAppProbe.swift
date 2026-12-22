import AppKit
import Darwin

/// Closing the Herdr adapter really hangs up, and nothing said late gets through.
/// A stand-in core on a private socket; processes, names and dates are made up.
@main @MainActor
enum HerdrCloseAppProbe {
  private static var passed = 0
  private static var failed: [String] = []

  private static func check(_ name: String, _ ok: Bool) {
    if ok { passed += 1 } else { failed.append(name); print("MISS " + name) }
  }

  /// Greets each connection with one working agent and notes when the other end hangs up.
  private final class Core: @unchecked Sendable {
    let path: String
    private let listener: Int32
    private let lock = NSLock()
    private var peers: [Int32] = [], over = 0
    var connections: Int { lock.withLock { peers.count } }
    var hungUp: Int { lock.withLock { over } }

    init(_ path: String) {
      self.path = path
      unlink(path)
      listener = socket(AF_UNIX, SOCK_STREAM, 0)
      var addr = sockaddr_un()
      addr.sun_family = sa_family_t(AF_UNIX)
      withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
      let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
      }
      precondition(bound == 0 && listen(listener, 8) == 0, "stand-in socket: errno \(errno)")
      Thread.detachNewThread { [self] in
        while case let fd = accept(listener, nil, nil), fd >= 0 {
          var on: Int32 = 1
          setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
          lock.withLock { peers.append(fd) }
          Thread.detachNewThread { [self] in
            var lines = 0, byte: UInt8 = 0
            while Darwin.read(fd, &byte, 1) == 1 {
              if byte == 10 { lines += 1 }
              if byte == 10, lines == 2 { send(Self.greeting) }
            }
            lock.withLock { over += 1 }
          }
        }
      }
    }

    func send(_ text: String) {
      let bytes = Array(text.utf8)
      guard let fd = lock.withLock({ peers.last }) else { return }
      _ = Darwin.write(fd, bytes, bytes.count)
    }

    static let greeting = #"{"jsonrpc":"2.0","id":1,"result":{"generation":1}}"# + "\n"
      + #"{"jsonrpc":"2.0","id":2,"result":{"channel":null,"seq":10,"terminals":[{"address":"t2","state":"live","pid":20,"foreground":{"pid":20,"cwd":"/work/alpha"},"status":{"app":"claude-code","state":"working"},"status_ms":1800000050000,"finished_ms":null}]}}"# + "\n"
    static let done = #"{"jsonrpc":"2.0","method":"event","params":{"seq":11,"type":"status","terminal":"t2","data":{"status":{"app":"claude-code","state":"done"},"status_ms":1800000060000}}}"# + "\n"
  }

  private static func until(_ ok: () -> Bool) async -> Bool {
    for _ in 0..<400 where !ok() { try? await Task.sleep(for: .milliseconds(5)) }
    return ok()
  }

  static func main() async throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    // A short relative name: a full path can be too long for a socket address.
    guard let folder = ProcessInfo.processInfo.environment["TMPDIR"], chdir(folder) == 0 else { throw CocoaError(.fileNoSuchFile) }

    let core = Core("close.sock")
    let claude = AgentProcess(id: .init(pid: 20, birth: 1_800_000_010_000_000), parent: 1, terminal: 1, name: "claude")
    func made() -> HerdrAdapter {
      HerdrAdapter(projects: { true }, socket: core.path, window: "no-window.sock",
                   processes: HerdrProcesses(find: { $0 == 20 ? claude : nil }, group: { _ in [] }), raise: {},
                   clock: { Date(timeIntervalSince1970: 1_800_000_100) })
    }

    let adapter = made()
    let first = await adapter.changes()
    check("one working agent", first.map { $0.state?.value } == [.working] && core.connections == 1 && core.hungUp == 0)
    core.send(Core.done) // waits in the socket
    await adapter.close()
    check("closing hangs up", await until { core.hungUp == 1 })
    let late = await adapter.changes(), all = await adapter.snapshot()
    check("a late word is dropped", late.isEmpty && all == nil)
    let session = AgentSession(id: UUID(), provider: "Claude", process: claude.id,
                               state: Fact(value: .working, source: .herdr, at: Date()), started: Fact(value: Date(), source: .herdr, at: Date()))
    let shown = await adapter.open(session)
    check("and Herdr is never called again", !shown && core.connections == 1)
    await adapter.close()
    check("closing twice is harmless", core.hungUp == 1)

    // As the workspace holds it.
    let other = made(), held: any AgentAdapter = other
    _ = await held.changes()
    check("a second one connects", core.connections == 2)
    await held.close()
    check("closed through the protocol too", await until { core.hungUp == 2 })
    let never = made()
    await never.close()
    let none = await never.changes()
    check("closed before its first call: no connection", none.isEmpty && core.connections == 2)
    print("CHECKS \(passed) passed, \(failed.count) missed")
    guard failed.isEmpty else { exit(1) }
    print("PASS Herdr adapter closes for good")
  }
}
