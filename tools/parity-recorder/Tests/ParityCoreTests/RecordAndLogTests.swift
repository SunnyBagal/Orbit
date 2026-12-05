import Foundation
import Testing

@testable import ParityCore

@Suite("Records and the log")
struct RecordAndLogTests {
  @Test("A record is one JSON line with the SPEC's nine keys, in order")
  func jsonLine() {
    let record = DiffRecord(eventID: "1800000000000-1", stage: .representation, uti: "public.rtf", ours: .stored, theirs: .stored,
                            lenOurs: 10, lenTheirs: 11, firstDiffByte: 8, sha256Prefix: "0123456789abcdef")
    #expect(record.jsonLine == """
      {"event_id":"1800000000000-1","stage":"representation","uti":"public.rtf","ours":"stored","theirs":"stored",\
      "len_ours":10,"len_theirs":11,"first_diff_byte":8,"sha256_prefix":"01234567"}
      """)
    let keep = DiffRecord(eventID: "e", stage: .keep, ours: .skipped, theirs: .kept, lenTheirs: 3)
    #expect(keep.jsonLine.hasSuffix("\"first_diff_byte\":null,\"sha256_prefix\":null}"))
    let quoted = DiffRecord(eventID: "e", stage: .types, uti: "odd\"type\\\n", ours: .absent, theirs: .present)
    #expect(quoted.jsonLine.contains("\"uti\":\"odd\\\"type\\\\\\u000a\""))
    let object = try? JSONSerialization.jsonObject(with: Data(record.jsonLine.utf8)) as? [String: Any]
    #expect(object?.count == 9)
  }

  @Test("A record has exactly the nine fields; outcomes come from a fixed vocabulary or are counts")
  func shape() {
    let labels = Mirror(reflecting: DiffRecord(eventID: "e", stage: .dedup, ours: .count(2), theirs: .count(1))).children.map(\.label)
    #expect(labels == ["eventID", "stage", "uti", "ours", "theirs", "lenOurs", "lenTheirs", "firstDiffByte", "sha256Prefix"])
    let words = [DiffRecord.Outcome.kept, .skipped, .present, .absent, .stored].map(\.description)
    #expect(words == ["kept", "skipped", "present", "absent", "stored"] && DiffRecord.Outcome.count(12).description == "12")
    #expect(DiffRecord.Stage.allCases.map(\.rawValue) == ["keep", "types", "representation", "dedup", "position"])
  }

  @Test("First differing byte and the 8-hex SHA-256 prefix")
  func diffAndHash() {
    #expect(DiffRecord.firstDifference("abc".bytes, "abc".bytes) == nil)
    #expect(DiffRecord.firstDifference("abc".bytes, "abd".bytes) == 2)
    #expect(DiffRecord.firstDifference("ab".bytes, "abc".bytes) == 2)
    #expect(DiffRecord.firstDifference(Data(), "a".bytes) == 0)
    #expect(DiffRecord.firstDifference(Data("xabc".utf8).dropFirst(), "abd".bytes) == 2, "slices keep their own indices")
    #expect(DiffRecord.shaPrefix("abc".bytes) == "ba7816bf")
  }

  @Test("The log is 0600 in a 0700 folder and holds only record lines")
  func modes() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("parity-log-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let log = try ParityLog(path: folder.appendingPathComponent("logs/parity.jsonl"))
    let record = DiffRecord(eventID: "e1", stage: .dedup, ours: .count(2), theirs: .count(1))
    try log.append(record)
    try log.append(record)
    let attributes = try FileManager.default.attributesOfItem(atPath: log.path.path)
    #expect((attributes[.posixPermissions] as? Int) == 0o600)
    let folderMode = try FileManager.default.attributesOfItem(atPath: log.path.deletingLastPathComponent().path)[.posixPermissions] as? Int
    #expect(folderMode == 0o700)
    #expect(try String(contentsOf: log.path, encoding: .utf8) == record.jsonLine + "\n" + record.jsonLine + "\n")
  }

  @Test("An existing looser log is tightened to 0600")
  func tightens() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("parity-log-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let path = folder.appendingPathComponent("parity.jsonl")
    FileManager.default.createFile(atPath: path.path, contents: Data(), attributes: [.posixPermissions: 0o644])
    _ = try ParityLog(path: path)
    #expect((try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int) == 0o600)
  }

  @Test("Rotation by size keeps the newest files, each 0600, and drops the oldest")
  func rotation() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("parity-log-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let record = DiffRecord(eventID: "e", stage: .keep, ours: .kept, theirs: .skipped, lenOurs: 1)
    let lineBytes = record.jsonLine.utf8.count + 1
    let log = try ParityLog(path: folder.appendingPathComponent("parity.jsonl"), maxBytes: lineBytes * 2, keep: 2)
    for _ in 0..<9 { try log.append(record) }
    let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    #expect(names == ["parity.jsonl", "parity.jsonl.1", "parity.jsonl.2"])
    for index in 0...2 {
      let size = try FileManager.default.attributesOfItem(atPath: log.file(index).path)[.size] as? Int
      #expect((size ?? 0) <= lineBytes * 2)
      #expect((try FileManager.default.attributesOfItem(atPath: log.file(index).path)[.posixPermissions] as? Int) == 0o600)
    }
  }
}
