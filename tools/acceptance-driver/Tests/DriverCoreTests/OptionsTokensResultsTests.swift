import AcceptanceChecks
import DriverCore
import Foundation
import Testing

@Suite("Result files")
struct ResultTests {
  @Test("Writes <id>.json and run.json, owner-only")
  func writesFiles() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("acceptance-results-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try ResultWriter.write(.skipped("A002", "not built"), to: directory)
    try ResultWriter.write(RunInfo(driverRevision: "abc", orbitVersion: "0.0.1", startedAt: "now", screens: 1,
                                   hasNotchScreen: true, trialsPerApp: 50, clickTrials: 50), to: directory)
    for name in ["A002.json", "run.json"] {
      let path = directory.appendingPathComponent(name).path
      let attributes = try FileManager.default.attributesOfItem(atPath: path)
      #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }
    let folder = try FileManager.default.attributesOfItem(atPath: directory.path)
    #expect((folder[.posixPermissions] as? NSNumber)?.intValue == 0o700)
    #expect(ResultWriter.summaryLine(.skipped("A002", "not built")) == "A002  skipped not built")
  }
}

@Suite("Options")
struct OptionsTests {
  @Test("Defaults need 50 trials per app and 50 clicks, and the ⌃⌘V hotkey")
  func defaults() throws {
    let options = try Options.parse(["--out", "/tmp/x"])
    #expect(options.output == "/tmp/x")
    #expect(options.trialsPerApp == 50 && options.clickTrials == 50 && options.latencyTrials == 10)
    #expect(options.hotkey == Chord(keyCode: 0x09, modifiers: [.control, .command]))
    #expect(options.only == nil && !options.plainTextDefault)
    #expect(options.counts == TrialCounts(trialsPerApp: 50, clickTrials: 50, latencyTrials: 10))
  }

  @Test("Parses every flag")
  func parsesFlags() throws {
    let options = try Options.parse([
      "--out", "r", "--only", "a001,A004", "--trials-per-app", "5", "--click-trials", "6",
      "--latency-trials", "7", "--hotkey", "shift+cmd+c", "--plain-text-default", "--revision", "abc123",
    ])
    #expect(options.only == ["A001", "A004"])
    #expect(options.trialsPerApp == 5 && options.clickTrials == 6 && options.latencyTrials == 7)
    #expect(options.hotkey == Chord(keyCode: 0x08, modifiers: [.shift, .command]))
    #expect(options.plainTextDefault && options.revision == "abc123")
  }

  @Test("Rejects bad input", arguments: [
    [String](), ["--only", "A001"], ["--out"], ["--out", "r", "--only", "A099"], ["--out", "r", "--trials-per-app", "0"],
    ["--out", "r", "--hotkey", "shift+v"], ["--out", "r", "--hotkey", "cmd+F5"], ["--out", "r", "--bogus"],
  ])
  func rejects(_ arguments: [String]) {
    #expect(throws: Options.ParseError.self) { try Options.parse(arguments) }
  }

  @Test("Hotkey chords need ⌘ or ⌃, like Orbit's own setting")
  func chords() {
    #expect(Chord.parse("ctrl+cmd+v") == .orbitDefault)
    #expect(Chord.parse("⌃⌥+x") == nil)
    #expect(Chord.parse("control+option+x") == Chord(keyCode: 0x07, modifiers: [.control, .option]))
    #expect(Chord.parse("v") == nil)
    #expect(Set(Chord.ansiKeyCodes.values).count == Chord.ansiKeyCodes.count)
  }
}

@Suite("Synthetic tokens")
struct TokenTests {
  @Test("Each token has its own length, is ASCII, and carries a space-free search key")
  func distinctTokens() {
    var factory = TokenFactory(runTag: "abc234defg")
    let labels = ["pina", "pinb", "pinc", "newest", "slot1", "slot9", "paste TextEdit"]
    let tokens = labels.map { factory.make($0) }
    #expect(Set(tokens.map(\.count)).count == tokens.count)
    #expect(tokens.allSatisfy { $0.allSatisfy(\.isASCII) && $0.utf8.count == $0.count })
    #expect(tokens.allSatisfy { $0.count <= TokenFactory.maximumLength && !$0.contains("\n") })
    for (label, token) in zip(labels, tokens) {
      let key = TokenFactory.searchKey(runTag: "abc234defg", label: TokenFactory.safeLabel(label))
      #expect(!key.contains(" "))
      #expect(token.hasPrefix("orbit-acceptance \(key) "))
      #expect(tokens.filter { $0.contains(key + " ") }.count == 1)
    }
    #expect(TokenFactory.safeLabel("paste TextEdit") == "pastetextedit")
  }

  @Test("Random tags use lowercase letters and digits")
  func randomTags() {
    var generator = SystemRandomNumberGenerator()
    let tag = TokenFactory.randomTag(using: &generator)
    #expect(tag.count == 10)
    #expect(tag.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber) })
  }
}
