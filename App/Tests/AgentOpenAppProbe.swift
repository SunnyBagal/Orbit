import AppKit
import Darwin

/// Open pane against a stand-in Herdr whose window has no bundle ID, and what is said when it stays behind.
/// Nothing real is raised: the last step, to the front, is a stand-in too. Synthetic processes and private sockets only.
@main
@MainActor
enum AgentOpenAppProbe {
  private static var passed = 0, missed = 0
  private static func check(_ name: String, _ ok: Bool, _ seen: @autoclosure () -> Any = "") {
    if ok { passed += 1 } else { missed += 1; print("MISS \(name) \(seen())") }
  }

  static func main() async throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    setvbuf(stdout, nil, _IOLBF, 0)
    signal(SIGPIPE, SIG_IGN)
    guard let folder = ProcessInfo.processInfo.environment["TMPDIR"], chdir(folder) == 0 else { throw CocoaError(.fileNoSuchFile) }
    await verifyFront()
    try verifyIdentity()
    await verifyPane()
    await verifyHost()
    print("CHECKS \(passed) passed, \(missed) missed")
    guard missed == 0 else { exit(1) }
    print("PASS open pane: the window's process, to the front, a notice when it stays behind, apps started through a link")
  }

  // MARK: Stand-ins

  private final class Shared<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
      get { lock.withLock { stored } }
      set { lock.withLock { stored = newValue } }
    }
  }

  /// Answers each connection with `reply`, or what `answers` makes of it, once it has read `lines` lines.
  private final class Server: @unchecked Sendable {
    private let path: String, lines: Int, listener: Int32
    private let answers: (@Sendable (String) -> String)?
    private let reply: Shared<String>, open = Shared<[Int32]>([])
    let heard = Shared<[String]>([])

    init(_ path: String, lines: Int, reply: String = "", answers: (@Sendable (String) -> String)? = nil) {
      (self.path, self.lines, self.reply, self.answers) = (path, lines, Shared(reply), answers)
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
        while true {
          let fd = accept(listener, nil, nil)
          guard fd >= 0 else { return }
          var text = [UInt8](), byte: UInt8 = 0
          while text.filter({ $0 == 10 }).count < lines, Darwin.read(fd, &byte, 1) == 1 { text.append(byte) }
          if !text.isEmpty { heard.value.append(String(decoding: text, as: UTF8.self)) }
          open.value.append(fd)
          let bytes = Array((self.answers?(String(decoding: text, as: UTF8.self)) ?? self.reply.value).utf8)
          _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        }
      }
    }
    func quit() { unlink(path); open.value.forEach { shutdown($0, SHUT_RDWR) } }
  }

  /// Herdr 0.1.21's window with made-up panes: t9 in front, t2 in the tab behind it. `ls` and `status` only tell. Every
  /// other line is kept in `did`, and only an `agent.focus` it takes moves anything.
  private final class HerdrWindow: @unchecked Sendable {
    private let front = Shared("t9"), refusal = Shared<String?>(nil)
    let did = Shared<[String]>([])
    func refuse(_ error: String) { refusal.value = error }
    func answer(_ line: String) -> String {
      let shown = front.value
      switch line {
      case "": return "" // a look at who listens
      case #"{"ls":true}"# + "\n":
        let tabs = ["t9", "t2"].map { #"{"id":"tab-\#($0)","name":"1","active":\#($0 == shown),"settled":false,"terminals":[{"terminal":"\#($0)","pane":"pane-\#($0)","status":"working","app":"claude-code","name":null,"sub_agents":[]}]}"# }
        return #"{"spaces":[{"id":"space-1","name":"Alpha","folder":"/tmp","machine":null,"active":true,"tabs":[\#(tabs.joined(separator: ","))]}],"recent":[]}"# + "\n"
      case #"{"status":true}"# + "\n":
        return #"{"zoom":1.0,"font_size":14.0,"ui_font_size":13.0,"space":"space-1","tab":"tab-\#(shown)","focused_pane":"pane-\#(shown)","layout":"main","agent":"\#(shown)","floats":{},"overlays":[],"errors":[]}"# + "\n"
      default:
        did.value.append(line)
        if let error = refusal.value { return #"{"error":"\#(error)"}"# + "\n" }
        for address in ["t2", "t9"] where line == #"{"do":"agent.focus","args":{"terminal":"\#(address)"}}"# + "\n" { front.value = address }
        return #"{"ok":true}"# + "\n"
      }
    }
  }

  private static func wait(_ hub: OrbitWorkspace? = nil, _ done: () -> Bool) async -> Bool {
    let end = Date(timeIntervalSinceNow: 5)
    while !done(), Date() < end { hub?.pollDiscovery(idle: false); try? await Task.sleep(for: .milliseconds(10)) }
    return done()
  }

  // MARK: To the front

  private static func verifyFront() async {
    /// `needs`: how many requests macOS wants before the app comes.
    func bring(needs: Int, there: Bool = true) async -> (came: Bool, asked: Int, insisted: Int) {
      let asked = Shared(0), insisted = Shared(0)
      let front = AppFront(ask: { _ in asked.value += 1; return there }, insist: { _ in insisted.value += 1 },
                           isFront: { _ in asked.value + insisted.value >= needs }, patience: .milliseconds(90))
      return (await front.bring(7), asked.value, insisted.value)
    }
    check("one request is enough", await bring(needs: 1) == (true, 1, 0))
    check("a second one, through Accessibility, when macOS ignores the first", await bring(needs: 2) == (true, 1, 1))
    check("an app that never comes isn't in front", await bring(needs: 9) == (false, 1, 1))
    check("no such app: nothing more is tried", await bring(needs: 1, there: false) == (false, 1, 0))
    let nobody = await AppFront(insist: { _ in check("never insists on a process that is no app", false) }, patience: .milliseconds(90)).bring(0)
    check("process 0 is no app", !nobody)
  }

  private static func verifyIdentity() throws {
    let app = URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/Made Up.app"), inside = app.appendingPathComponent("Contents")
    try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "example.made.up", "CFBundleName": "Made Up"], format: .xml, options: 0)
      .write(to: inside.appendingPathComponent("Info.plist"))
    let link = NSRunningApplication.identity(name: "made-up-link", id: nil, at: app)
    check("started through a link, it has its bundle's name and ID", link?.name == "Made Up" && link?.bundle == "example.made.up", link as Any)
    let usual = NSRunningApplication.identity(name: "Usual", id: "example.usual", at: app)
    check("an app with its own keeps them", usual?.name == "Usual" && usual?.bundle == "example.usual")
    check("a program without a bundle is no app", NSRunningApplication.identity(name: "tool", id: nil, at: nil) == nil)
  }

  // MARK: The pane

  private static func verifyPane() async {
    let birth = UInt64(Date().timeIntervalSince1970 - 900) * 1_000_000, now = Int(Date().timeIntervalSince1970 * 1000)
    let agent = AgentProcess(id: .init(pid: 20, birth: birth), parent: 1, terminal: 1, name: "claude")
    let greeting = #"{"jsonrpc":"2.0","id":1,"result":{"generation":1}}"# + "\n"
      + #"{"jsonrpc":"2.0","id":2,"result":{"channel":null,"seq":10,"terminals":[{"address":"t2","state":"live","pid":20,"cwd":"/","labels":{},"foreground":{"pid":20,"name":"claude","argv":[],"cwd":"/tmp/alpha"},"status":{"app":"claude-code","state":"working"},"status_ms":\#(now),"finished_ms":null}]}}"# + "\n"
    let core = Server("core.sock", lines: 2, reply: greeting)
    let raised = Shared<[pid_t]>([]), comes = Shared([true]), again = Shared(0)
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { projects in
      [HerdrAdapter(projects: projects, socket: "core.sock", window: "window.sock",
                    processes: HerdrProcesses(find: { $0 == 20 ? agent : nil }, group: { _ in [] }),
                    front: { window, late in
                      raised.value.append(window)
                      if late { again.value += 1 }
                      return comes.value.count > 1 ? comes.value.removeFirst() : comes.value[0]
                    })]
    })
    hub.connect(defaults: UserDefaults(suiteName: "orbit-agent-open-" + UUID().uuidString)!)
    var said: [PasteNotice] = []
    hub.onOpenFailed = { said.append($0) }
    hub.startDiscovery(pageOpen: { true }, paused: { false })
    guard await wait(hub, { hub.data.sessions.count == 1 }), let id = hub.data.sessions.first?.id else { return check("a row to open", false) }

    hub.returnToSource(id)
    check("no window: a notice", await wait { said.count == 1 } && said.last?.title == "Herdr has no window." && raised.value.isEmpty, said)

    let herdr = HerdrWindow(), window = Server("window.sock", lines: 1, answers: herdr.answer)
    hub.returnToSource(id)
    check("its window comes to the front, found by the process that listens", await wait { raised.value == [getpid()] }, raised.value)
    check("on that pane", herdr.did.value == [#"{"do":"agent.focus","args":{"terminal":"t2"}}"# + "\n"], herdr.did.value)
    try? await Task.sleep(for: .milliseconds(200))
    check("and nothing is said", said.count == 1, said)

    comes.value = [false, true]
    raised.value = []
    hub.returnToSource(id)
    check("it comes at the second, short try", await wait { raised.value.count == 2 } && again.value == 1, (raised.value, again.value))
    try? await Task.sleep(for: .milliseconds(200))
    check("the pane shows and Herdr is in front: nothing is said, and no third try", said.count == 1 && raised.value.count == 2, said)

    comes.value = [false]
    hub.returnToSource(id)
    check("it stays behind: a notice says so, never silence", await wait { said.count == 2 } && said.last == .stayedBehind("Herdr"), said)

    comes.value = [true]
    herdr.refuse("no running terminal")
    hub.returnToSource(id)
    check("no such pane: Herdr comes forward, and a notice", await wait { said.count == 3 } && said.last?.title == "Couldn’t open that pane.", said)
    window.quit()
    hub.stopDiscovery()
    core.quit()
  }

  /// No real app: it only has a name.
  private final class StandIn: NSRunningApplication, @unchecked Sendable {
    override var localizedName: String? { "Made Up" }
    override var bundleIdentifier: String? { "example.made.up" }
    override var processIdentifier: pid_t { 0 }
    override var isTerminated: Bool { false }
  }

  private static func verifyHost() async {
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [] })
    hub.connect(defaults: UserDefaults(suiteName: "orbit-agent-open-" + UUID().uuidString)!)
    var said: [PasteNotice] = []
    hub.onOpenFailed = { said.append($0) }
    hub.openHost(AgentHost(id: .init(pid: 0, birth: 1), name: "Editor", bundle: "example.editor"))
    check("an app that quit: a notice", said.count == 1 && said[0].title == "Editor isn’t running any more.", said)

    // A watch on an app: this process stands in for it.
    hub.front = AppFront(ask: { _ in false }, isFront: { _ in false }, runs: { _ in false }, patience: .milliseconds(40))
    let host = StandIn()
    hub.start(host, agent: nil)
    guard let id = hub.data.sessions.first?.id else { return check("a watch to open", false) }
    hub.returnToSource(id)
    check("its app has quit: that is said, not the Dock", await wait { said.count == 2 } && said.last == .quit("Made Up"), said)
    hub.front = AppFront(ask: { _ in true }, insist: { _ in }, isFront: { _ in false }, runs: { _ in true }, patience: .milliseconds(40))
    hub.returnToSource(id)
    check("it runs and stays behind: the Dock", await wait { said.count == 3 } && said.last == .stayedBehind("Made Up"), said)
  }
}
