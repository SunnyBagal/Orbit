import Darwin
import Foundation
import ParityCore

// Owner-run only (issue 162): agents never run this against the real Orbit or Maccy stores.
// It prints fixed phrases, counts and the log path, never anything read from a store.

/// The only way this program writes to the terminal.
func say(_ message: String) { print(message) }
func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data(("parity-recorder: " + message + "\n").utf8))
  exit(2)
}
/// Notes go to stderr, so `summarize`'s output stays paste-safe.
func note(_ message: String) { FileHandle.standardError.write(Data(("parity-recorder: " + message + "\n").utf8)) }

let usage = """
  usage: parity-recorder --owner-run [--orbit-store DIR] [--maccy-store FILE] [--log FILE]
                         [--interval SECONDS] [--once] [--since SECONDS]
                         [--max-log-bytes N] [--keep-logs N]
         parity-recorder summarize [--log FILE]
  """

/// The parity log's default path; `--log` overrides it.
let defaultLogPath = FileManager.default.homeDirectoryForCurrentUser
  .appendingPathComponent("Projects/orbit-work/parity/parity.jsonl")
/// The default before issue 339. Only checked for existence: never opened, moved or deleted.
let oldLogPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/OrbitParity/parity.jsonl")

/// Says so when a log is still at the old default place and this run uses the new one.
func noteOldLog(using logPath: URL) {
  guard logPath == defaultLogPath, FileManager.default.fileExists(atPath: oldLogPath.path) else { return }
  note("an older log is still at ~/Library/Logs/OrbitParity/parity.jsonl; this run doesn't touch it.")
  note("to use that one, add: --log ~/Library/Logs/OrbitParity/parity.jsonl")
}

struct Options {
  var orbitStore: URL
  var maccyStore: URL
  var logPath: URL
  var interval: Double = 5
  var once = false
  var since: Double = 300
  var maxLogBytes = 5_000_000
  var keepLogs = 5
  var ownerRun = false

  static func parse(_ arguments: [String]) -> Options {
    let home = FileManager.default.homeDirectoryForCurrentUser
    var options = Options(
      orbitStore: home.appendingPathComponent("Library/Application Support/Orbit", isDirectory: true),
      maccyStore: home.appendingPathComponent(
        "Library/Containers/org.p0deje.Maccy/Data/Library/Application Support/Maccy/Storage.sqlite"),
      logPath: defaultLogPath)
    var rest = arguments[...]
    func value(_ flag: String) -> String {
      guard let next = rest.popFirst() else { fail("\(flag) needs a value\n\(usage)") }
      return next
    }
    func number(_ flag: String) -> Double {
      guard let parsed = Double(value(flag)), parsed > 0 else { fail("\(flag) takes a positive number\n\(usage)") }
      return parsed
    }
    while let flag = rest.popFirst() {
      switch flag {
      case "--owner-run": options.ownerRun = true
      case "--orbit-store": options.orbitStore = URL(fileURLWithPath: (value(flag) as NSString).expandingTildeInPath)
      case "--maccy-store": options.maccyStore = URL(fileURLWithPath: (value(flag) as NSString).expandingTildeInPath)
      case "--log": options.logPath = URL(fileURLWithPath: (value(flag) as NSString).expandingTildeInPath)
      case "--interval": options.interval = number(flag)
      case "--once": options.once = true
      case "--since": options.since = number(flag)
      case "--max-log-bytes": options.maxLogBytes = Int(number(flag))
      case "--keep-logs": options.keepLogs = max(1, Int(number(flag)))
      case "-h", "--help":
        say(usage)
        exit(0)
      default: fail("unknown option\n\(usage)")
      }
    }
    return options
  }
}

/// `summarize`: grouped counts of the log, safe to paste (issue 168). It reads the log files
/// only and never opens a store.
func summarize(_ arguments: [String]) -> Never {
  var logPath = defaultLogPath
  var rest = arguments[...]
  while let flag = rest.popFirst() {
    switch flag {
    case "--log":
      guard let next = rest.popFirst() else { fail("--log needs a value\n\(usage)") }
      logPath = URL(fileURLWithPath: (next as NSString).expandingTildeInPath)
    case "-h", "--help":
      say(usage)
      exit(0)
    default: fail("unknown option\n\(usage)")
    }
  }
  noteOldLog(using: logPath)
  let summary: LogSummary
  do { summary = try LogSummary(log: logPath) } catch { fail("the parity log: \(error)") }
  say(summary.report)
  exit(0)
}

nonisolated(unsafe) var stopRequested = false

func run() {
  let options = Options.parse(Array(CommandLine.arguments.dropFirst()))
  guard options.ownerRun else {
    fail("""
      nothing was started. Recording reads Orbit's and Maccy's live stores until Ctrl-C.
      To start it, add --owner-run. For counts from an existing log, use summarize.
      """)
  }
  umask(0o077)
  noteOldLog(using: options.logPath)
  let orbit: OrbitStore
  let maccy: MaccyStore
  let log: ParityLog
  let known: [String: Int]
  do { orbit = try OrbitStore(directory: options.orbitStore) } catch { fail("Orbit's store: \(error)") }
  do { maccy = try MaccyStore(file: options.maccyStore) } catch { fail("Maccy's store: \(error)") }
  guard orbit.isReadOnly, maccy.isReadOnly else { fail("a store did not open read-only; stopping") }
  do { log = try ParityLog(path: options.logPath, maxBytes: options.maxLogBytes, keep: options.keepLogs) }
  catch { fail("the parity log: \(error)") }
  do { known = try orbit.copyCounts() } catch { fail("Orbit's store: \(error)") }

  let now = Date().timeIntervalSince1970
  // A normal run records only copies made after it starts; --once looks back --since seconds.
  let start = options.once ? now - options.since : now
  let recorder = Recorder(ours: orbit, theirs: maccy, sink: log, since: start, knownCopies: known)
  for signalNumber in [SIGINT, SIGTERM, SIGHUP] { signal(signalNumber) { _ in stopRequested = true } }

  say("parity-recorder: recording to \(options.logPath.path) (Ctrl-C stops)")
  repeat {
    do { try recorder.pass(now: Date().timeIntervalSince1970) } catch { fail("a pass failed: \(error)") }
    if options.once { break }
    let wake = Date().addingTimeInterval(options.interval)
    while !stopRequested, Date() < wake { usleep(200_000) }
  } while !stopRequested
  if options.once {
    // Unpaired copies newer than the grace period wait for the next pass; finish them now.
    do { try recorder.pass(now: Date().timeIntervalSince1970 + recorder.grace + 1) } catch { fail("a pass failed: \(error)") }
  }
  say("parity-recorder: stopped; \(recorder.written) records written")
}

if CommandLine.arguments.dropFirst().first == "summarize" {
  summarize(Array(CommandLine.arguments.dropFirst(2)))
}
run()
