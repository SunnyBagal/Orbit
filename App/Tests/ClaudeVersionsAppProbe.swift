import AppKit
import os

/// Every version of Claude Code on the list can be answered from Orbit, and a made-up one can't.
/// A made-up session on Orbit's own socket, in this run's folder. No Claude Code.
@main @MainActor
enum ClaudeVersionsAppProbe {
  static var passed = 0, failures = 0
  static func check(_ ok: Bool, _ what: String) {
    if ok { passed += 1 } else { failures += 1; print("MISS " + what) }
  }

  final class Box<Value: Sendable>: Sendable {
    private let held: OSAllocatedUnfairLock<Value>
    init(_ value: Value) { held = OSAllocatedUnfairLock(initialState: value) }
    var value: Value { get { held.withLock { $0 } } set { held.withLock { $0 = newValue } } }
  }

  static func wait(_ seconds: TimeInterval = 3, _ done: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: seconds)
    while !done(), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005)) }
    return done()
  }

  static func main() throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    signal(SIGPIPE, SIG_IGN)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    // Socket paths are short, so they are relative to this run's own folder.
    guard let own = ProcessInfo.processInfo.environment["TMPDIR"], chdir(own) == 0 else { throw CocoaError(.fileNoSuchFile) }
    check(ClaudeAdapter.tested.contains("2.1.358"), "2.1.358 is on the list")
    for version in ClaudeAdapter.tested.sorted() {
      let card = card(of: version)
      check(card?.answers == [.deny, .allow] && card?.place == nil, "\(version) can be answered")
    }
    let unknown = card(of: "2.1.999")
    check(unknown?.answers.isEmpty == true, "2.1.999 can't be answered")
    check(unknown?.place == "Soltro hasn’t been tried with Claude Code “2.1.999” yet, so you can only open this.", "and its card says why")
    print("CHECKS \(passed) passed, \(failures) missed")
    guard failures == 0 else { exit(1) }
    print("PASS only versions on the list can be answered")
  }

  /// The card for one harmless command, asked by a session of this version.
  static func card(of version: String) -> AgentRequest? {
    let folder = version, own = Box<OrbitWorkspace?>(nil), project = "/Users/x/storefront"
    mkdir(folder, 0o700)
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { nil } }), adapters: { projects in
      [ClaudeAdapter(projects: projects, wake: { Task { @MainActor in own.value?.ask(only: .claude) } }, folder: folder,
                     isHelper: { _ in true }, version: { _ in version })]
    }, usage: nil)
    own.value = hub
    hub.connect(defaults: UserDefaults(suiteName: "orbit-claude-versions-" + UUID().uuidString)!)
    hub.startDiscovery(pageOpen: { false }, paused: { false })
    defer { hub.stopDiscovery() }
    hub.pollDiscovery(idle: false)
    _ = wait { access(ClaudeChannel.requests(in: folder), F_OK) == 0 }
    var ask = ClaudeMessage(event: .asks, session: "one", at: UInt64(Date().timeIntervalSince1970 * 1_000_000), pid: getppid(), birth: ClaudeHelper.birth(getppid())!)
    (ask.tool, ask.body, ask.folder, ask.root) = ("Bash", "npm run build", project, project)
    guard let line = ChatChannel.open(ClaudeChannel.requests(in: folder), with: { connect($0, $1, $2) }) else { return nil }
    defer { close(line) }
    let frame = withUnsafeBytes(of: UInt32(ask.bytes.count).littleEndian, Array.init) + ask.bytes
    send(line, frame, frame.count, 0)
    _ = wait { hub.live?.requests.isEmpty == false }
    return hub.live?.requests.first
  }
}
