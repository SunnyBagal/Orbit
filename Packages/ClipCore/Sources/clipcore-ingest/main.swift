import ClipCore
import ClipCoreTestSupport
import Foundation

// clipcore-ingest <fixture.json> --db <directory> [--json]
//
// Feeds a synthetic fixture through ClipStore.ingest and reports, per event, the
// outcome, which types were read (shape only) and how long ingest took.
// Exit codes: 0 = every event ingested, 1 = usage error, 2 = some events failed.

struct Options {
  var fixture: URL
  var db: URL
  var json: Bool
}

func parse(_ args: [String]) -> Options? {
  var fixture: URL?, db: URL?, json = false
  var i = 0
  while i < args.count {
    switch args[i] {
    case "--db":
      i += 1
      guard i < args.count else { return nil }
      db = URL(fileURLWithPath: args[i], isDirectory: true)
    case "--json": json = true
    case let arg where !arg.hasPrefix("-"): fixture = URL(fileURLWithPath: arg)
    default: return nil
    }
    i += 1
  }
  guard let fixture, let db else { return nil }
  return Options(fixture: fixture, db: db, json: json)
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "--bench-seed" {
  exit(await BenchmarkSeed.run(Array(arguments.dropFirst())))
}

guard let options = parse(arguments) else {
  FileHandle.standardError.write(Data("usage: clipcore-ingest <fixture.json> --db <directory> [--json]\n".utf8))
  exit(1)
}

func outcomeString(_ outcome: IngestOutcome) -> String {
  switch outcome {
  case .stored(let id): "stored:\(id)"
  case .merged(let id): "merged:\(id)"
  case .ownWriteTouched(let id): "own-write:\(id)"
  case .skipped(let reason): "skipped:\(reason.rawValue)"
  }
}

do {
  try FileManager.default.createDirectory(at: options.db, withIntermediateDirectories: true)
  let fixture = try Fixture.load(options.fixture)
  let store = try ClipStore(directory: options.db)
  var failures = 0
  for (index, (snapshot, context)) in fixture.snapshots().enumerated() {
    let start = DispatchTime.now().uptimeNanoseconds
    var record: [String: Any] = ["event": index + 1]
    do {
      record["outcome"] = outcomeString(try store.ingest(snapshot, context: context))
    } catch {
      failures += 1
      record["error"] = String(describing: error)
    }
    record["ms"] = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    record["reads"] = snapshot.reads.map { ["type": $0.type, "bytes": $0.byteCount ?? -1] }
    if options.json {
      let line = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
      FileHandle.standardOutput.write(line + Data("\n".utf8))
    } else {
      print("#\(index + 1) \(record["outcome"] ?? record["error"] ?? "?")  reads=\(snapshot.readTypes)")
    }
  }
  exit(failures == 0 ? 0 : 2)
} catch {
  FileHandle.standardError.write(Data("clipcore-ingest: \(error)\n".utf8))
  exit(2)
}
