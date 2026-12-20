import Foundation
import Testing
import ParityCore

@Test("Custom pasteboard type names cannot reach disk or a report from an older log")
func privateTypes() throws {
  let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: folder) }
  let log = try ParityLog(path: folder.appendingPathComponent("test.jsonl"))
  let custom = "dyn./synthetic/private-title"
  let input = DiffRecord(eventID: "1000-1", stage: .types, uti: custom, ours: .present, theirs: .absent)
  try log.append(input)
  let text = try String(contentsOf: log.path, encoding: .utf8)
  #expect(!text.contains("private-title") && text.contains("\"uti\":\"unknown\""))
  let report = LogSummary(lines: [Substring(input.jsonLine)]).report
  #expect(!report.contains("private-title") && report.contains("unknown"))
  for name in OrbitTypes.images.union(OrbitTypes.text).union(OrbitTypes.markers).union([OrbitTypes.fileURL]) {
    let line = DiffRecord(eventID: "1000-2", stage: .types, uti: name, ours: .present, theirs: .absent)
    #expect(LogSummary(lines: [Substring(line.jsonLine)]).groups.first?.key.uti == name)
  }
}
