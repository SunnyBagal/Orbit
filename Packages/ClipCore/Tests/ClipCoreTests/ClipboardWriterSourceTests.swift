import Foundation
import Testing

/// The app empties the clipboard in one place, which first makes sure that what is on it is saved.
@Suite struct ClipboardWriterSourceTests {
  @Test func onlyTheDoorEmptiesTheClipboard() throws {
    let app = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../../App/Sources").standardizedFileURL
    let files = try FileManager.default.contentsOfDirectory(at: app, includingPropertiesForKeys: nil)
      .filter { $0.pathExtension == "swift" }
    #expect(files.count > 10)
    let calls = ["clearContents(", "declareTypes(", "prepareForNewContents("]
    let writers = try files.filter { file in
      let text = try String(contentsOf: file, encoding: .utf8)
      return calls.contains(where: text.contains)
    }.map(\.lastPathComponent)
    #expect(writers == ["ClipboardDoor.swift"], "Write through ClipboardDoor.write")
  }
}
