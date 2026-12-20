import Darwin
import Foundation
import ParityCore

// Owner-run only (issue 162): agents never run this against the real Orbit or Maccy stores.
// It prints fixed phrases and counts, never anything read from a store.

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

let options = Start.parse(Array(CommandLine.arguments.dropFirst()))

func location(_ override: String?, fallback: URL) -> URL {
  guard let override else { return fallback }
  return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: false)
}

func selectedLog() -> URL {
  if options.log == nil, FileManager.default.fileExists(atPath: oldLogPath.path) {
    note("an older log is still at ~/Library/Logs/OrbitParity/parity.jsonl. This run leaves it alone.")
    note("To use that one, add --log ~/Library/Logs/OrbitParity/parity.jsonl")
  }
  return location(options.log, fallback: defaultLogPath)
}

func summarize(_ logPath: LogDestination) -> Never {
  let summary: LogSummary
  do { summary = try LogSummary(log: logPath) } catch { fail("the parity log could not be read safely") }
  say(summary.report)
  exit(0)
}

nonisolated(unsafe) var stopRequested = false

let home = FileManager.default.homeDirectoryForCurrentUser
let defaultOrbit = home.appendingPathComponent("Library/Application Support/Orbit", isDirectory: true)
let defaultMaccy = home.appendingPathComponent(
  "Library/Containers/org.p0deje.Maccy/Data/Library/Application Support/Maccy/Storage.sqlite", isDirectory: false)

func destination(orbit: URL, maccy: URL) -> LogDestination {
  var excluded = [defaultOrbit, defaultMaccy.deletingLastPathComponent(), orbit, maccy.deletingLastPathComponent()]
  if options.action == .record {
    excluded.append(maccy.resolvingSymlinksInPath().deletingLastPathComponent())
  }
  do { return try LogDestination(selectedLog(), excluding: excluded) }
  catch { fail("the log must be outside both store folders") }
}

func run() {
  umask(0o077)
  let orbitPath = location(options.orbitStore, fallback: defaultOrbit)
  let maccyPath = location(options.maccyStore, fallback: defaultMaccy)
  let logPath = destination(orbit: orbitPath, maccy: maccyPath)
  let orbit: OrbitStore
  let maccy: MaccyStore
  let log: ParityLog
  let known: [String: Int]
  do { orbit = try OrbitStore(directory: orbitPath) } catch { fail("Orbit's store could not be read") }
  do { maccy = try MaccyStore(file: maccyPath) } catch { fail("Maccy's store could not be read") }
  guard orbit.isReadOnly, maccy.isReadOnly else { fail("a store did not open read-only; stopping") }
  do { log = try ParityLog(destination: logPath, maxBytes: options.maxLogBytes, keep: options.keepLogs) }
  catch { fail("the parity log could not be opened safely") }
  do { known = try orbit.copyCounts() } catch { fail("Orbit's store could not be read") }

  let now = Date().timeIntervalSince1970
  // A normal run records only copies made after it starts; --once looks back --since seconds.
  let start = options.once ? now - Double(options.since) : now
  let recorder = Recorder(ours: orbit, theirs: maccy, sink: log, since: start, knownCopies: known)
  for signalNumber in [SIGINT, SIGTERM, SIGHUP] { signal(signalNumber) { _ in stopRequested = true } }

  say("parity-recorder: recording (Ctrl-C stops)")
  repeat {
    do { try recorder.pass(now: Date().timeIntervalSince1970) } catch { fail("a recording pass failed") }
    if options.once { break }
    let wake = Date().addingTimeInterval(Double(options.interval))
    while !stopRequested, Date() < wake { usleep(200_000) }
  } while !stopRequested
  if options.once {
    // Unpaired copies newer than the grace period wait for the next pass; finish them now.
    do { try recorder.pass(now: Date().timeIntervalSince1970 + recorder.grace + 1) } catch { fail("a recording pass failed") }
  }
  say("parity-recorder: stopped; \(recorder.written) records written")
}

if options.action == .help { say(usage); exit(0) }
if options.action.rawValue == "summarize" { summarize(destination(orbit: defaultOrbit, maccy: defaultMaccy)) }
guard options.action == .record else {
  fail("nothing was started. Recording reads both live stores until Ctrl-C and requires --owner-run. Check the options.\n" + usage)
}
run()
