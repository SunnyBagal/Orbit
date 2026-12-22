import Darwin
import Foundation

/// Where a value came from. The agent itself is the session's `provider`.
enum AgentSource: Sendable {
  case scan, herdr, t3code, claude
  /// The agent's own word, which knows when a session began. The others know only its process or its thread.
  var isAgent: Bool { self == .claude }
}

/// A value with its source, its time and whether it's an estimate. No fact shows as "not available".
struct Fact<Value: Equatable & Sendable>: Equatable, Sendable {
  let value: Value
  let source: AgentSource
  let at: Date
  var estimated = false
}

/// One session as its agent names it, with no readable ID, folder or profile name.
struct NativeKey: Hashable, Sendable {
  let provider: String
  let digest: String // SHA-256 of provider, profile folder and session ID
}

/// One agent session, in memory only. Never make it Codable: it must not reach the saved record.
struct AgentSession: Identifiable, Equatable, Sendable {
  enum State: Sendable { case running, working, waiting, yourTurn, ended }
  let id: UUID // Orbit's own, so the row never changes identity
  let provider: String
  var key: NativeKey?
  var process: AgentProcess.ID?
  var host: AgentHost?
  var reporter: AgentSource? // the first adapter that knew it, which can also show it
  var terminal: dev_t?
  var state: Fact<State>
  var started: Fact<Date>
  var turnStarted, ended: Fact<Date>?
  var project, model, version: Fact<String>?
  var children: Fact<Int>?
}

/// What one source says about one session. Nil means the source doesn't say.
/// `provider` must be the name the scan uses (`AgentProcess.agent`), or the two never join.
/// A report needs at least one fact, which gives its time and source, and a key or its own process.
struct AgentReport: Sendable {
  var provider: String
  var key: NativeKey?
  var process: AgentProcess.ID?
  var sharedProcess = false // a server's process, which says nothing about one session
  var state: Fact<AgentSession.State>?
  var started, turnStarted, ended: Fact<Date>?
  var project, model, version: Fact<String>?
  var children: Fact<Int>?
  /// The source can't vouch for this session any more, which isn't an end. Its row goes until the source is back.
  var withdrawn = false
}

protocol AgentAdapter: Sendable {
  var source: AgentSource { get }
  /// All that's true now. Nil means it couldn't tell, empty means there are none.
  func snapshot() async -> [AgentReport]?
  /// Changes since the last call, oldest first. An adapter has no timer of its own.
  func changes() async -> [AgentReport]
  /// Agents were switched off: hang up, and answer nothing from now on.
  /// No default here. In async code an empty one would win over an adapter's own `close()` that isn't async.
  func close() async
}

/// What became of showing a session where it runs.
enum AgentShown: Sendable { case front, behind, missing }

/// An adapter that can tell its app's window from the session in it.
protocol AgentWindowed: Sendable {
  /// `behind`: the session shows, but its window didn't come to the front.
  func show(_ session: AgentSession) async -> AgentShown
  /// One more short try after `behind`. False when the window is still not in front.
  func nudge() async -> Bool
  func hasWindow() async -> Bool
}

/// An adapter that can show a session where it runs.
protocol AgentJumping: Sendable {
  /// Shows that session's own place. False when it couldn't.
  func open(_ session: AgentSession) async -> Bool
  /// Brings the app to the front as it is. False when it has no window or stayed behind.
  func bringForward() async -> Bool
}

extension AgentSession {
  /// The app the row names: the one that reports the session, or else the one the scan found around it.
  var app: (name: String, bundle: String)? {
    switch reporter {
    case .herdr: (name: "Herdr", bundle: "dev.herdr.app")
    case .t3code: (name: "T3 Code", bundle: "com.t3tools.t3code")
    default: host.map { (name: $0.name, bundle: $0.bundle) }
    }
  }

  /// Its state in the words of every page. Running says only that nobody reports more.
  var word: String {
    let word = switch state.value {
    case .running: "Running"
    case .working: "Working"
    case .waiting: "Needs you"
    case .yourTurn: "Your turn"
    case .ended: "Ended"
    }
    let guess = state.estimated && ended == nil && state.value != .running
    return guess ? "Likely " + word.lowercased() : word
  }
}
