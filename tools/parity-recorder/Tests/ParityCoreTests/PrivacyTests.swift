import Foundation
import Testing

@testable import ParityCore

/// Privacy rules for the recorder, checked in its source and on its output (CLAUDE.md
/// Privacy and Maccy is read-only; issue 162: content stays in memory, only record fields
/// leave, both stores read-only, tests never open a real store).
@Suite("Parity recorder privacy")
struct PrivacyTests {
  static let package = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()  // ParityCoreTests
    .deletingLastPathComponent()  // Tests
    .deletingLastPathComponent()  // parity-recorder

  static func sources(_ folder: String) throws -> [(name: String, text: String)] {
    let directory = package.appendingPathComponent(folder)
    return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      .filter { $0.pathExtension == "swift" }
      .map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
  }

  /// Source without `//` comment lines, so rules apply to code.
  static func code(_ text: String) -> String {
    text.split(separator: "\n", omittingEmptySubsequences: false)
      .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
  }

  @Test("The query list: reads only, no titles, apps, previews or search index; bytes only in the two content queries")
  func queries() {
    #expect(ParityQueries.all.count == Set(ParityQueries.all).count)
    for sql in ParityQueries.all {
      let lowered = sql.lowercased()
      #expect(lowered.hasPrefix("select "), "\(sql)")
      for banned in ["insert", "update", "delete", "replace", "create", "drop", "alter", "attach", "vacuum", "select *",
                     "title", "application", "sourceapp", "folded", "item_fts", "item_search", "contenthash", ";"] {
        #expect(!lowered.contains(banned), "\(banned) in \(sql)")
      }
      if lowered.contains("pragma") { #expect(sql == ParityQueries.columns, "only pragma_table_info, in \(sql)") }
      let readsBytes = lowered.contains(" data,") || lowered.contains("zvalue")
      #expect(readsBytes == ParityQueries.contentQueries.contains(sql), "content read outside contentQueries: \(sql)")
    }
  }

  @Test("Stores open read-only (mode=ro first, SQLITE_OPEN_READONLY) and run only ParityQueries")
  func readOnly() throws {
    let core = try Self.sources("Sources/ParityCore")
    let database = try #require(core.first { $0.name == "ReadOnlyDatabase.swift" }?.text)
    #expect(database.contains("file.absoluteString + \"?mode=ro\""))
    #expect(database.contains("SQLITE_OPEN_READONLY | SQLITE_OPEN_URI"))
    #expect(database.contains("precondition(ParityQueries.all.contains(sql)"))
    for (name, text) in core + (try Self.sources("Sources/parity-recorder")) {
      #expect(!text.contains("sqlite3_exec") && !text.contains("SQLITE_OPEN_READWRITE"), "write access in \(name)")
      #expect(name == "ReadOnlyDatabase.swift" || !text.contains("sqlite3_open"), "a store opened outside ReadOnlyDatabase (\(name))")
    }
  }

  @Test("Nothing but record fields leaves: no printing or logging in the core; only the log writes, only record lines")
  func output() throws {
    let core = try Self.sources("Sources/ParityCore")
    for (name, raw) in core {
      let text = Self.code(raw)
      for banned in ["print(", "NSLog", "os_log", "Logger(", "FileHandle", "fputs", "stdout", "stderr", "NSPasteboard",
                     "dump(", "debugPrint"] {
        #expect(!text.contains(banned), "\(banned) in \(name)")
      }
      let writes = ["write(", ".write(to", "createFile", "moveItem", "copyItem", "open("].filter { text.contains($0) }
      #expect(name == "ParityLog.swift" || writes.isEmpty, "\(writes) in \(name)")
    }
    let log = Self.code(try #require(core.first { $0.name == "ParityLog.swift" }?.text))
    #expect(log.contains("func append(_ record: DiffRecord) throws"))
    #expect(log.contains("let line = Array((record.jsonLine + \"\\n\").utf8)"))
    #expect(log.components(separatedBy: "Darwin.write(").count == 2, "one write call, of that line")
    #expect(log.contains("0o600") && log.contains("O_NOFOLLOW"))
  }

  @Test("The command line prints only fixed phrases, counts and the log path")
  func commandLine() throws {
    let main = Self.code(try #require(try Self.sources("Sources/parity-recorder").first { $0.name == "main.swift" }?.text))
    #expect(main.components(separatedBy: "print(").count == 2, "print only inside say(_:)")
    #expect(main.contains("func say(_ message: String) { print(message) }"))
    for banned in ["Representation", ".bytes", "representations(", "jsonLine", ".records"] {
      #expect(!main.contains(banned), "\(banned) in main.swift")
    }
    // Every interpolation in what it prints is one of these.
    let allowed: Set<String> = ["usage", "flag", "error", "options.logPath.path", "recorder.written"]
    let pattern = try NSRegularExpression(pattern: #"\\\(([^)]*)\)"#)
    for line in main.split(separator: "\n") where line.contains("say(") || line.contains("fail(") {
      let text = String(line)
      for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
        let name = String(text[Range(match.range(at: 1), in: text)!])
        #expect(allowed.contains(name), "\(name) printed in main.swift")
      }
    }
    // Errors are the stores' fixed phrases.
    let core = try Self.sources("Sources/ParityCore").map(\.text).joined()
    #expect(core.contains("public let reason: String") && !core.contains("reason: \"\\("))
  }

  @Test("Real store paths live only in the command line; no test opens a real store")
  func noRealStores() throws {
    for (name, raw) in try Self.sources("Sources/ParityCore") {
      let text = Self.code(raw)
      for banned in ["Library/Containers", "Application Support", "homeDirectory", "NSHomeDirectory"] {
        #expect(!text.contains(banned), "\(banned) in \(name)")
      }
    }
    for (name, text) in try Self.sources("Tests/ParityCoreTests") where name != "PrivacyTests.swift" {
      for banned in ["Library/Containers", "Application Support", "homeDirectory", "NSHomeDirectory", "org.p0deje"] {
        #expect(!text.contains(banned), "\(banned) in \(name)")
      }
    }
  }

  @Test("End to end on synthetic stores: the log holds none of the copies' content")
  func noContentInLog() throws {
    let fixtures = try Fixtures()
    let t0 = 1_800_000_000.0
    let secretOurs = "QZXSYNTHKVPLMW-kq7jw2-vbnhgf"
    let secretTheirs = "QZXSYNTHRTYUJB-p9xm4z-wcvdfr"
    let secretOnlyTheirs = "QZXSYNTHGHJKLN-t3yq8v-mnbvcx"
    fixtures.orbitItem("o1", at: t0, [("public.utf8-plain-text", secretOurs.bytes), ("com.example.x", secretOurs.bytes)])
    fixtures.maccyItem(at: t0 + 0.5, [("public.utf8-plain-text", secretTheirs.bytes), ("com.example.y", secretTheirs.bytes)])
    fixtures.maccyItem(at: t0 + 50, [("public.utf8-plain-text", secretOnlyTheirs.bytes)])
    let (orbit, maccy) = try fixtures.stores()
    let log = try ParityLog(path: fixtures.folder.appendingPathComponent("logs/parity.jsonl"))
    let recorder = Recorder(ours: orbit, theirs: maccy, sink: log, since: t0 - 1)
    try recorder.pass(now: t0 + 500)
    #expect(recorder.written >= 4)
    let written = try String(contentsOf: log.path, encoding: .utf8)
    for secret in [secretOurs, secretTheirs, secretOnlyTheirs] {
      let characters = Array(secret)
      for start in 0...(characters.count - 6) {
        let piece = String(characters[start..<(start + 6)])
        #expect(!written.contains(piece), "content piece in the log")
      }
      #expect(!written.contains(Data(secret.utf8).base64EncodedString().prefix(12)))
      let hex = Data(secret.utf8).map { String(format: "%02x", $0) }.joined()
      #expect(!written.contains(hex.prefix(12)))
    }
    for line in written.split(separator: "\n") {
      let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
      #expect(Set(object.keys) == ["event_id", "stage", "uti", "ours", "theirs", "len_ours", "len_theirs", "first_diff_byte",
                                   "sha256_prefix"])
      #expect(((object["sha256_prefix"] as? String)?.count ?? 0) <= 8)
    }
  }
}
