import AppKit
import ClipCore
import ClipCoreTestSupport

/// A connected watch checks whose file it reads. One bad label drops the labels, not the request.
/// A private folder and an unused local socket stand in for the agent.
@main @MainActor
enum WatchChannelLabelAppProbe {
  static var failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if !ok { failures += 1 }
    print((ok ? "ok " : "FAIL ") + what)
  }

  static func main() async {
    do {
      try requireOrbitGuard()
      _ = NSApplication.shared
      NSApp.setActivationPolicy(.prohibited)
      LibraryWindow.benchOffscreen = true
      try await verify()
    } catch {
      print("FAIL setup: \(error)")
      exit(1)
    }
    if failures > 0 { exit(1) }
    print("A connected watch keeps its request when a label is bad")
  }

  /// Waits up to five seconds. Only a failure uses all of it.
  static func wait(_ done: () -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while !done() {
      guard ContinuousClock.now < deadline else { return false }
      try await Task.sleep(for: .milliseconds(10))
    }
    return true
  }

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("watch-channel")
    defer { try? FileManager.default.removeItem(at: folder) }
    let suite = "orbit-watch-channel-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let hub = OrbitWorkspace.shared
    hub.connect(defaults: defaults)
    guard chmod(folder.path, 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }

    // A socket path has room for 103 bytes, so the socket is bound by name and the folder reached by its ID.
    let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
    defer { close(fd) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: "orbit.sock".utf8) }
    let back = FileManager.default.currentDirectoryPath
    guard FileManager.default.changeCurrentDirectoryPath(folder.path) else { throw CocoaError(.fileNoSuchFile) }
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    _ = FileManager.default.changeCurrentDirectoryPath(back)
    var info = stat()
    guard bound == 0, stat(folder.path, &info) == 0 else { throw CocoaError(.fileWriteUnknown) }
    let mine = UUID(), file = URL(fileURLWithPath: "/.vol/\(info.st_dev)/\(info.st_ino)/status.json")
    func write(_ state: String, _ progress: Int, _ details: String) throws {
      try Data(#"{"state":"\#(state)","progress":\#(progress),"details":{\#(details)}}"#.utf8)
        .write(to: folder.appendingPathComponent("status.json"), options: .atomic)
    }
    let owner = #""session":"\#(mine.uuidString)""#
    try write("Watching", 10, owner + #","title":"Synthetic","open":true"#)
    guard let channel = AgentChannel(file, session: mine), let host = NSWorkspace.shared.runningApplications.first(where: {
      $0 != .current && !$0.isTerminated && $0.localizedName != nil && $0.bundleIdentifier != nil
    }) else { throw CocoaError(.fileNoSuchFile) }
    hub.start(host, agent: "Agent", status: file, channel: channel)
    let id = hub.data.sessions[0].id
    func session() -> WatchSession { hub.data.sessions.first { $0.id == id }! }
    check(try await wait { session().percent == 10 } && hub.canContact(id), "the connected watch reads its file")

    for (step, bad) in [#""title":"""#, #""title":7"#, #""input":-1"#, #""open":"yes""#].enumerated() {
      try write("Needs attention", 20 + step, owner + "," + bad)
      check(try await wait { session().state == .attention && session().percent == 20 + step }, "the request arrives with \(bad)")
      check(session().signalUnavailable != true, "and the file is not called unreadable")
      check(hub.agents.details[id] == nil && !hub.canContact(id), "but nothing can be sent without valid details")
      try write("Watching", 50 + step, owner + #","title":"Synthetic""#)
      check(try await wait { session().state == .running && session().percent == 50 + step } && hub.canContact(id), "good labels connect it again")
    }

    // The check on whose file it is holds, labels or not.
    for (step, other) in [#""session":"\#(UUID().uuidString)""#, #""session":"\#(UUID().uuidString)","title":"""#,
                          #""session":"wrong""#, #""title":"Synthetic""#].enumerated() {
      try write("Needs attention", 90, other)
      check(try await wait { session().signalUnavailable == true }, "case \(step): another session's file is refused")
      check(session().state == .running && session().percent != 90, "case \(step): and changes nothing")
      try write("Watching", 60 + step, owner + #","title":"Synthetic""#)
      check(try await wait { session().signalUnavailable == false && session().percent == 60 + step }, "case \(step): its own file is read again")
    }
    hub.stopAll()
  }
}
