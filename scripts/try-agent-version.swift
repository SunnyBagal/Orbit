// Orbit's own end of a permission request, without the app: built by try_agent_version.py from App/Sources.
//   claude FOLDER | codex HOME          Orbit's adapter and store. Reads "allow ID", "deny ID" and "always ID", prints a JSON line for each change.
//   connect SETTINGS HELPER             writes Orbit's hooks into a Claude Code settings file
//   orbit-hook | orbit-status COMMAND   what those hooks start: Orbit's helper
import AppKit

/// AgentTelemetry reads a watch file, which no trial has. The app's own type is in OrbitWorkspace.swift, with half the app behind it.
struct WatchSignal {
  let state: WatchSession.State
  let progress: Int?
  let details: AgentDetails?
  var session: UUID?
  static func read(_ url: URL) -> Self? { nil }
}

/// The scan for running agents asks for it, and a trial never scans. The app's own is in AppFront.swift.
extension NSRunningApplication {
  var identity: (name: String, bundle: String)? { nil }
}

func say(_ line: [String: Any]) {
  FileHandle.standardOutput.write(try! JSONSerialization.data(withJSONObject: line) + Data("\n".utf8))
}

@MainActor final class Desk {
  private let store = AgentLiveStore(nil)
  private var rows: [NativeKey: UUID] = [:]
  private var isBusy = false
  var adapter: (any AgentNewsAdapter)!

  init() {
    store.row = { [weak self] key in
      guard let self else { return nil }
      if rows[key] == nil { rows[key] = UUID() }
      return rows[key]
    }
    store.onRequests = { [weak self] in
      say(["cards": (self?.store.requests ?? []).map { ["id": $0.id.uuidString, "body": $0.body, "answers": $0.answers.map { "\($0)" }, "always": $0.always ?? ""] }])
    }
  }

  /// As the app does on its clipboard check, and when a request wakes it.
  func look() async {
    guard !isBusy else { return }
    isBusy = true
    defer { isBusy = false }
    _ = await adapter.changes()
    if let news = await adapter.news(commands: true) { store.take(news, from: adapter) }
  }

  func press(_ line: String) {
    let words = line.split(separator: " ").map(String.init)
    guard words.count == 2, let id = UUID(uuidString: words[1]), let answer = [AgentRequest.Answer.allow, .deny, .always].first(where: { "\($0)" == words[0] }) else { exit(2) }
    say(["answered": words[1], "sent": store.answer(id, answer)])
  }
}

@MainActor func serve(_ mode: String, _ folder: String) -> Never {
  let desk = Desk()
  let wake: @Sendable () -> Void = { Task { @MainActor in await desk.look() } }
  // The helper is this unsigned program, so only the check of its signature is left out.
  desk.adapter = mode == "claude" ? ClaudeAdapter(projects: { true }, wake: wake, folder: folder, isHelper: { _ in true })
    : CodexAdapter([folder], projects: { true }, wake: wake)
  Thread.detachNewThread {
    while let line = readLine() { DispatchQueue.main.async { desk.press(line) } }
    exit(0) // the trial is over
  }
  let timer = Timer(timeInterval: 0.5, repeats: true) { _ in Task { @MainActor in await desk.look() } }
  RunLoop.main.add(timer, forMode: .common)
  wake()
  RunLoop.main.run()
  exit(0)
}

let words = CommandLine.arguments
switch words.dropFirst().first {
case "orbit-hook", "orbit-status":
  ClaudeHelper.run(arguments: words, folder: getenv("ORBIT_TRY_FOLDER").map { String(cString: $0) }, isApp: { _ in true })
case "connect" where words.count == 4:
  let file = URL(fileURLWithPath: words[2])
  var settings = try ClaudeSettings(Data(contentsOf: file))
  try settings.connect(words[3])
  try Data(settings.bytes).write(to: file)
case "claude" where words.count == 3, "codex" where words.count == 3:
  serve(words[1], words[2])
default: exit(2)
}
