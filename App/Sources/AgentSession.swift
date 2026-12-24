import Darwin
import Foundation

/// Where a value came from. The agent itself is the session's `provider`.
enum AgentSource: Sendable {
  case scan, herdr, t3code, claude, codex
  /// The agent's own word, which knows when a session began. The others know only its process or its thread.
  var isAgent: Bool { self == .claude || self == .codex }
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

/// What a host passes on of the agent's own words. In memory only: never saved, never logged, and Privacy mode hides it.
/// Whoever fills it has cleaned every text with `clean`.
struct AgentSaid: Equatable, Sendable {
  enum Ask: String, Sendable { case permission, question, auth }
  var place: String? // the host's own short name for the place, such as t7
  var name, title, words: String? // the place's name, the session's title, and what the agent says it does
  var ask: Ask?
  var failed = false
  var progress: Int?
  var jobs = 0 // background jobs that still work
  var job: String? // the newest of them
  var since: Date? // when its state last changed

  /// One line of at most 120 characters with nothing hidden in it, or nil.
  static func clean(_ text: String?) -> String? {
    guard let text else { return nil }
    let line = ClaudeInput.line(String(text.unicodeScalars.prefix(2_000))).trimmingCharacters(in: .whitespaces)
    return line.isEmpty ? nil : line
  }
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
  var said: AgentSaid? {
    get { if case .words(let said) = apart { said } else { nil } }
    set { apart = newValue.map { .words($0) } }
  }
  /// The words stand apart from the record: most sessions have none, and lists of records are copied often.
  indirect enum Apart: Equatable, Sendable { case words(AgentSaid) }
  var apart: Apart?

  /// When this session began, only if the agent itself said so. A process start is no such thing.
  var began: Date? { started.source.isAgent && !started.estimated ? started.value : nil }
  /// Its turn is over, but jobs it started still work.
  var awaitsJobs: Bool { state.value == .yourTurn && (said?.jobs ?? 0) > 0 }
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
  /// All its source passes on now, in place of what it passed on before. Nil leaves that as it was.
  var said: AgentSaid?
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

/// What became of one reply.
enum AgentReply: Equatable, Sendable {
  enum Refusal: Sendable {
    case text // empty, too long, or not plain text
    case agent // only Claude Code can have one
    case command // Claude Code would run it and not read it: it starts with / or !, or is only a word such as exit
    case busy // another reply is still on its way
    case gone // that session isn't there any more
    case asks // it shows a permission question or another one
    case notYourTurn // it is working, in trouble, or doesn't say
    case moved // it had another turn, or changed its word, since `session` was read
    case unsure // its turn is over, but a helper still works and could wake it
    case silent // its host didn't answer
  }
  case sent // the text went in, which never means the agent accepted it
  case refused(Refusal) // nothing was typed
  case unknown // it may have gone in, so only the person can decide to try again

  static let limit = 4000
  /// Alone in a text, and spelled just so, these end a Claude Code session. Found by trying.
  private static let ending: Set = ["exit", "quit", ":q", ":q!", ":wq", ":wq!"]

  /// The text as it may be sent, with plain line feeds. Nil when it may not be.
  static func text(_ raw: String) -> String? {
    let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
    guard text.unicodeScalars.count <= limit, !text.allSatisfy(\.isWhitespace),
          text.unicodeScalars.allSatisfy({
            $0 == "\n" || !($0.properties.generalCategory == .control || $0.properties.isBidiControl
              || $0 == "\u{2028}" || $0 == "\u{2029}")
          }) else { return nil }
    return text
  }

  /// Why this text can't go to that session, whatever the session does now. Nil when it can.
  static func refusal(_ text: String, for session: AgentSession) -> Refusal? {
    guard session.provider == ClaudeAdapter.name else { return .agent }
    guard let text = Self.text(text) else { return .text }
    // Sign by sign: to Swift "!" and a mark on it are one other character, to Claude Code it's still a command.
    guard let first = text.unicodeScalars.first(where: { $0 != " " && $0 != "\n" }) else { return .text }
    let seen = String(String.UnicodeScalarView(text.unicodeScalars.filter { !$0.isHidden }))
    if first == "/" || first == "!" || ending.contains(seen.trimmingCharacters(in: .whitespacesAndNewlines)) { return .command }
    // Claude Code keeps these in its input line, where the next text would join them. A sign first that can't be seen is
    // taken out and what is behind it waits, and a stroke at the end turns the Return into a new line.
    return first.isHidden || seen.utf8.last == UInt8(ascii: "\\") ? .text : nil
  }
}

/// An adapter that can hand a session its next message.
///
/// Only Claude Code sessions have replies. Its prompt keeps a text that comes at the wrong moment as text. In the other
/// agents nobody has tried what a text does to a question that opens just then: Enter could say yes to it.
protocol AgentReplying: Sendable {
  /// Sends `text` once, for one press of the person's own. Never kept, repeated or sent later.
  func reply(_ text: String, to session: AgentSession) async -> AgentReply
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

  /// What its app shows it in, in the words of a button and a notice.
  var place: String { reporter == .t3code ? "thread" : "pane" }

  /// Its state in the words of every page. Running says only that nobody reports more.
  var word: String {
    let word = switch state.value {
    case .running: "Running"
    case .working: "Working"
    case .waiting: "Needs you"
    case .yourTurn: awaitsJobs ? "Waiting" : "Your turn"
    case .ended: "Ended"
    }
    let guess = state.estimated && ended == nil && state.value != .running
    return guess ? "Likely " + word.lowercased() : word
  }
}
