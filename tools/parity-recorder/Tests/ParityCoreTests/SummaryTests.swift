import Foundation
import Testing

@testable import ParityCore

/// `parity-recorder summarize` (issue 168) on synthetic logs: grouped counts, stage totals,
/// record count and days only; malformed lines counted, never echoed; the log only.
@Suite("Log summary")
struct SummaryTests {
  static func folder() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("parity-summary-\(UUID().uuidString)", isDirectory: true)
  }

  static func lines(_ records: [DiffRecord]) -> [Substring] { records.map { Substring($0.jsonLine) } }

  // 2026-12-06 and 2026-12-12, UTC.
  static let monday: Int64 = 1_796_515_200_000
  static let sunday: Int64 = 1_797_033_600_000 + 3_600_000

  @Test("Groups by stage, uti, ours, theirs and length-delta bucket, largest first; totals per stage; days")
  func grouping() {
    var records: [DiffRecord] = []
    for index in 0..<3 {
      records.append(DiffRecord(eventID: "\(Self.monday + Int64(index))-\(index)", stage: .representation, uti: "public.rtf",
                                ours: .stored, theirs: .stored, lenOurs: 100 + index, lenTheirs: 98 + index, firstDiffByte: 7,
                                sha256Prefix: "0123abcd"))
    }
    records.append(DiffRecord(eventID: "\(Self.sunday)-9", stage: .representation, uti: "public.rtf", ours: .stored,
                              theirs: .stored, lenOurs: 10, lenTheirs: 500, firstDiffByte: 0, sha256Prefix: "ffff0000"))
    records.append(DiffRecord(eventID: "\(Self.monday + 50)-1", stage: .keep, ours: .skipped, theirs: .kept, lenTheirs: 40))
    records.append(DiffRecord(eventID: "\(Self.monday + 60)-1", stage: .keep, ours: .skipped, theirs: .kept, lenTheirs: 41))
    records.append(DiffRecord(eventID: "\(Self.monday + 70)-1", stage: .dedup, ours: .count(2), theirs: .count(1)))
    let summary = LogSummary(lines: Self.lines(records))
    #expect(summary.recordCount == 7 && summary.malformedCount == 0)
    #expect(summary.groups.map(\.count) == [3, 2, 1, 1])
    #expect(summary.groups[0].key == .init(stage: .representation, uti: "public.rtf", ours: "stored", theirs: "stored",
                                           lengthDelta: "+1..3"))
    #expect(summary.groups[1].key == .init(stage: .keep, uti: "", ours: "skipped", theirs: "kept", lengthDelta: "-16..255"))
    // Ties go in stage order: keep, types, representation, dedup, position.
    #expect(summary.groups[2].key.stage == .representation && summary.groups[2].key.lengthDelta == "-256..")
    #expect(summary.groups[3].key.stage == .dedup && summary.groups[3].key.lengthDelta == "0")
    #expect(DiffRecord.Stage.allCases.map(summary.total) == [2, 0, 4, 1, 0])
    #expect(summary.firstDay == "2026-12-06" && summary.lastDay == "2026-12-12")

    let report = summary.report
    #expect(report.contains("parity log: 7 records in 1 file"))
    #expect(report.contains("first day 2026-12-06, last day 2026-12-12 (UTC)"))
    #expect(report.contains("malformed lines skipped: 0"))
    let rows = report.split(separator: "\n").map { $0.split(separator: " ").joined(separator: " ") }
    #expect(rows.contains("count stage uti ours theirs len_delta"))
    #expect(rows.contains("3 representation public.rtf stored stored +1..3"))
    #expect(rows.contains("2 keep - skipped kept -16..255"))
    #expect(rows.contains("1 dedup - 2 1 0"))
    #expect(rows.contains("4 representation") && rows.contains("0 position"))
  }

  @Test("Length deltas fall in sign-and-band buckets")
  func buckets() {
    let cases: [(Int, String)] = [(0, "0"), (1, "+1..3"), (3, "+1..3"), (4, "+4..15"), (15, "+4..15"), (16, "+16..255"),
                                  (255, "+16..255"), (256, "+256.."), (1_000_000, "+256.."), (-1, "-1..3"), (-4, "-4..15"),
                                  (-300, "-256..")]
    for (delta, label) in cases { #expect(LogSummary.bucket(delta) == label, "\(delta)") }
  }

  @Test("A group keeps only the five grouping fields")
  func keyShape() {
    let key = LogSummary.Key(stage: .types, uti: "public.png", ours: "absent", theirs: "present", lengthDelta: "0")
    #expect(Mirror(reflecting: key).children.map(\.label) == ["stage", "uti", "ours", "theirs", "lengthDelta"])
    #expect(Mirror(reflecting: LogSummary.Group(key: key, count: 1)).children.map(\.label) == ["key", "count"])
  }

  @Test("The report holds no event ID, hash prefix, first differing byte or exact length")
  func reportIsPasteSafe() throws {
    let folder = Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let log = try ParityLog(path: folder.appendingPathComponent("parity.jsonl"))
    let records = [
      DiffRecord(eventID: "1796515298765-4321", stage: .representation, uti: "public.html", ours: .stored, theirs: .stored,
                 lenOurs: 81_234, lenTheirs: 81_237, firstDiffByte: 64_021, sha256Prefix: "deadbeef"),
      DiffRecord(eventID: "1796515298766-4322", stage: .types, uti: "public.rtf", ours: .absent, theirs: .present,
                 lenTheirs: 77_719),
      DiffRecord(eventID: "1796515298767-4323", stage: .keep, ours: .kept, theirs: .skipped, lenOurs: 93_517),
    ]
    for record in records { try log.append(record) }
    let report = try LogSummary(log: log.path).report
    for banned in ["1796515298765", "1796515298766", "1796515298767", "4321", "4322", "4323", "deadbeef", "64021",
                   "81234", "81237", "77719", "93517", "event_id", "sha256", "first_diff", "len_ours", "len_theirs"] {
      #expect(!report.contains(banned), "\(banned) in the report")
    }
    #expect(report.contains("public.html") && report.contains("-1..3") && report.contains("-256..") && report.contains("+256.."))
  }

  @Test("Lines that aren't valid records are counted as malformed and never echoed")
  func malformed() {
    let secret = "QZXSYNTHMALFRM-r8kq2v-plmnbt"
    let good = DiffRecord(eventID: "1796515200000-1", stage: .dedup, ours: .count(3), theirs: .count(1)).jsonLine
    let fields = #""stage":"dedup","uti":"","ours":"3","theirs":"1","len_ours":0,"len_theirs":0,"first_diff_byte":null,"sha256_prefix":null"#
    let bad: [String] = [
      secret,
      "{\"text\":\"\(secret)\"}",
      String(good.dropLast(20)),  // truncated
      good.replacingOccurrences(of: "\"sha256_prefix\":null", with: "\"sha256_prefix\":null,\"text\":\"\(secret)\""),
      good.replacingOccurrences(of: "\"dedup\"", with: "\"\(secret)\""),
      good.replacingOccurrences(of: "\"ours\":\"3\"", with: "\"ours\":\"\(secret)\""),
      good.replacingOccurrences(of: "\"uti\":\"\"", with: "\"uti\":\"\(secret)\\n\""),
      good.replacingOccurrences(of: "\"uti\":\"\"", with: "\"uti\":\"\(secret)\\t\""),
      good.replacingOccurrences(of: "\"event_id\":\"1796515200000-1\"", with: "\"event_id\":\"\(secret)\""),
      good.replacingOccurrences(of: "\"sha256_prefix\":null", with: "\"sha256_prefix\":\"\(secret)\""),
      good.replacingOccurrences(of: "\"len_ours\":0", with: "\"len_ours\":true"),
      good.replacingOccurrences(of: "\"len_ours\":0", with: "\"len_ours\":-5"),
      good.replacingOccurrences(of: "\"len_ours\":0", with: "\"len_ours\":1.5"),
      good.replacingOccurrences(of: "\"first_diff_byte\":null", with: "\"first_diff_byte\":\"\(secret)\""),
      "{\"event_id\":\"1796515200000-1\",\"stage\":\"keep\",\"uti\":\"\",\"ours\":\"stored\",\"theirs\":\"kept\",\"len_ours\":0,"
        + "\"len_theirs\":0,\"first_diff_byte\":null,\"sha256_prefix\":null}",  // a word the stage doesn't use
      "{\"event_id\":\"1796515200000-1\",\(fields)",  // unterminated
      "[\"\(secret)\"]",
    ]
    let summary = LogSummary(lines: ([good] + bad + [good]).map { Substring($0) })
    #expect(summary.recordCount == 2)
    #expect(summary.malformedCount == bad.count)
    #expect(!summary.report.contains("QZXSYNTH") && !summary.report.contains("r8kq2v"))
    #expect(summary.report.contains("malformed lines skipped: \(bad.count)"))
  }

  @Test("Reads the live log and its rotated files only")
  func rotatedFiles() throws {
    let folder = Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let record = DiffRecord(eventID: "1796515200000-1", stage: .keep, ours: .kept, theirs: .skipped, lenOurs: 1)
    let lineBytes = record.jsonLine.utf8.count + 1
    let log = try ParityLog(path: folder.appendingPathComponent("parity.jsonl"), maxBytes: lineBytes * 2, keep: 3)
    for _ in 0..<7 { try log.append(record) }
    for name in ["parity.jsonl.bak", "parity.jsonl.1.tmp", "parity.jsonl.", "other.jsonl", "parity.jsonlx"] {
      try Data((record.jsonLine + "\n").utf8).write(to: folder.appendingPathComponent(name))
    }
    let files = try LogSummary.logFiles(for: log.path).map(\.lastPathComponent)
    #expect(files == ["parity.jsonl", "parity.jsonl.1", "parity.jsonl.2", "parity.jsonl.3"])
    let summary = try LogSummary(log: log.path)
    #expect(summary.recordCount == 7 && summary.fileCount == 4)
    #expect(summary.report.contains("parity log: 7 records in 4 files"))
  }

  @Test("Rotated files alone still count; no log at all is an error, not an empty report")
  func missingLog() throws {
    let folder = Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(throws: LogSummary.Failure.self) { try LogSummary(log: folder.appendingPathComponent("parity.jsonl")) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    #expect(throws: LogSummary.Failure.self) { try LogSummary(log: folder.appendingPathComponent("parity.jsonl")) }
    let record = DiffRecord(eventID: "1796515200000-1", stage: .position, ours: .count(0), theirs: .count(2))
    try Data((record.jsonLine + "\n").utf8).write(to: folder.appendingPathComponent("parity.jsonl.1"))
    #expect(try LogSummary(log: folder.appendingPathComponent("parity.jsonl")).recordCount == 1)
  }

  @Test("An empty log summarizes to no records")
  func empty() {
    let summary = LogSummary(lines: [])
    #expect(summary.recordCount == 0 && summary.firstDay == nil)
    #expect(summary.report.contains("no records") && !summary.report.contains("first day"))
  }

  @Test("End to end on synthetic stores: the summary of a real recorder log holds no content and no record-only fields")
  func endToEnd() throws {
    let fixtures = try Fixtures()
    let t0 = 1_800_000_000.0
    let secretOurs = "QZXSYNTHSUMOUR-kq7jw2-vbnhgf"
    let secretTheirs = "QZXSYNTHSUMTHR-p9xm4z-wcvdfr"
    fixtures.orbitItem("o1", at: t0, [("public.utf8-plain-text", secretOurs.bytes), ("com.example.x", secretOurs.bytes)])
    fixtures.maccyItem(at: t0 + 0.5, [("public.utf8-plain-text", secretTheirs.bytes + Data([0x0a])),
                                      ("com.example.y", secretTheirs.bytes)])
    fixtures.maccyItem(at: t0 + 50, [("public.utf8-plain-text", secretTheirs.bytes)])
    let (orbit, maccy) = try fixtures.stores()
    let log = try ParityLog(path: fixtures.folder.appendingPathComponent("logs/parity.jsonl"))
    let recorder = Recorder(ours: orbit, theirs: maccy, sink: log, since: t0 - 1)
    try recorder.pass(now: t0 + 500)
    #expect(recorder.written >= 4)

    let summary = try LogSummary(log: log.path)
    #expect(summary.recordCount == recorder.written && summary.malformedCount == 0)
    let report = summary.report
    for line in try String(contentsOf: log.path, encoding: .utf8).split(separator: "\n") {
      let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
      let eventID = try #require(object["event_id"] as? String)
      #expect(!report.contains(eventID) && !report.contains(String(eventID.split(separator: "-")[0])))
      if let prefix = object["sha256_prefix"] as? String { #expect(!report.contains(prefix)) }
    }
    for secret in [secretOurs, secretTheirs] {
      let characters = Array(secret)
      for start in 0...(characters.count - 6) {
        #expect(!report.contains(String(characters[start..<(start + 6)])), "content piece in the report")
      }
    }
    #expect(report.contains("representation") && report.contains("public.utf8-plain-text") && report.contains("-1..3"))
  }

  @Test("summarize reads the log only: no store, SQLite or write in its source, and it runs before any store opens")
  func logOnly() throws {
    let core = try PrivacyTests.sources("Sources/ParityCore")
    let summary = PrivacyTests.code(try #require(core.first { $0.name == "LogSummary.swift" }?.text))
    for banned in ["OrbitStore", "MaccyStore", "ReadOnlyDatabase", "ParityQueries", "sqlite", "Recorder", "ParityLog",
                   "write(", "createFile", "moveItem", "removeItem", "open("] {
      #expect(!summary.contains(banned), "\(banned) in LogSummary.swift")
    }
    let main = PrivacyTests.code(try #require(try PrivacyTests.sources("Sources/parity-recorder")
      .first { $0.name == "main.swift" }?.text))
    let start = try #require(main.range(of: "func summarize("))
    let end = try #require(main.range(of: "\n}\n", range: start.upperBound..<main.endIndex))
    let body = main[start.lowerBound..<end.upperBound]
    for banned in ["Store(", "Recorder(", "ParityLog(", "run()"] {
      #expect(!body.contains(banned), "\(banned) in summarize")
    }
    #expect(body.contains("LogSummary(log: logPath)") && body.contains("say(summary.report)") && body.contains("exit(0)"))
    let dispatch = try #require(main.range(of: "== \"summarize\""))
    let run = try #require(main.range(of: "\nrun()\n"))
    #expect(dispatch.lowerBound < run.lowerBound, "summarize is dispatched before the recorder runs")
  }
}
