import AcceptanceChecks
import AppKit
@testable import DriverCore
@testable import orbit_acceptance
import Testing

/// The driver's own windows in TextEdit, Safari and Terminal, with every script answered by the test. None is sent.
@MainActor
@Suite("Scratch windows")
struct ScratchWindowTests {
  static let id = 31, pid: pid_t = 77

  /// A made-up desktop on which `target`'s scratch window exists and shows `shown`.
  private func targets(_ target: TargetApp, identity: String, shown: String?, sent: @escaping (ScratchScript) -> Void) -> Targets {
    var desktop = Desktop()
    desktop.bundle = { $0 == Self.pid ? target.bundleID : nil }
    desktop.run = { script, app in
      #expect(app == target)
      sent(script)
      switch script {
      case .exists: return NSAppleEventDescriptor(boolean: true)
      case .shown: return shown.map { NSAppleEventDescriptor(string: $0) } ?? .null()
      default: return .null()
      }
    }
    let window = ScratchWindow(target: target, pid: Self.pid, id: Self.id, quartzID: 5, identity: identity)
    return Targets(scratch: FileManager.default.temporaryDirectory.appendingPathComponent("t364-none"), desktop: desktop, windows: [target: window])
  }

  private func file(_ name: String) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("t364-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent(name)
    try Data().write(to: file)
    return file
  }

  @Test("b11: a window is closed only while it still shows the scratch document; anyone else's stays open")
  func closing() throws {
    let scratch = try file("scratch.rtf"), letter = try file("letter.rtf")
    let cases: [(TargetApp, String, String?, Bool)] = [
      (.textEdit, scratch.path, scratch.path, true), (.textEdit, scratch.path, letter.path, false), (.textEdit, scratch.path, nil, false),
      (.safari, scratch.absoluteString, scratch.absoluteString, true), (.safari, scratch.absoluteString, "https://example.com" + scratch.path, false),
      (.safari, scratch.absoluteString, letter.absoluteString, false),
    ]
    for (target, identity, shown, closes) in cases {
      var sent: [ScratchScript] = []
      let targets = targets(target, identity: identity, shown: shown) { sent.append($0) }
      if closes { try targets.close(target) } else { #expect(throws: HarnessError.self, "\(shown ?? "nothing")") { try targets.close(target) } }
      #expect(sent == [.exists(window: Self.id), .shown(window: Self.id)] + (closes ? [.close(window: Self.id)] : []), "\(shown ?? "nothing")")
    }
  }

  @Test("b9: the scratch window counts as in front only when it is the front window of the front app")
  func inFront() {
    typealias Listed = (number: CGWindowID, layer: Int, bounds: CGRect)
    let window = ScratchWindow(target: .textEdit, pid: Self.pid, id: Self.id, quartzID: 5, identity: "x")
    func front(_ app: pid_t?, _ windows: [Listed]) -> Bool {
      var desktop = Desktop()
      desktop.frontApp = { app }
      desktop.windows = { $0 == Self.pid ? windows : [] }
      return Targets(scratch: URL(fileURLWithPath: "/nowhere"), desktop: desktop).isFront(window)
    }
    let own: Listed = (5, 0, .zero), other: Listed = (6, 0, .zero), palette: Listed = (7, 3, .zero)
    #expect(front(Self.pid, [own]) && front(Self.pid, [own, other]) && front(Self.pid, [palette, own]))
    #expect(!front(Self.pid, [other, own]) && !front(Self.pid, [other]) && !front(Self.pid, []) && !front(99, [own]) && !front(nil, [own]))
  }

  @Test("m17: of everyone's windows only the asked app's are taken, front to back; one that can't be read is left out")
  func ownWindows() {
    func listed(_ pid: NSObject?, _ number: Int, layer: Int = 0) -> [String: Any] {
      var info: [String: Any] = [kCGWindowNumber as String: number as NSNumber, kCGWindowLayer as String: layer as NSNumber,
                                 kCGWindowBounds as String: CGRect(x: number, y: 0, width: 10, height: 10).dictionaryRepresentation]
      info[kCGWindowOwnerPID as String] = pid
      return info
    }
    let list = [listed(NSNumber(99), 1), listed(NSNumber(77), 2, layer: 26), listed(nil, 3), listed("77" as NSString, 4), listed(NSNumber(1), 5),
                listed(NSNumber(77), 6), [kCGWindowOwnerPID as String: NSNumber(77)]]
    let found = orbit_acceptance.windows(of: 77, in: list)
    #expect(found.map(\.number) == [2, 6] && found.map(\.layer) == [26, 0] && found.map(\.bounds.minX) == [2, 6])
    #expect(orbit_acceptance.windows(of: 78, in: list).isEmpty)
  }

  /// Every script there is, word for word, with 4 for the window and made-up names. nil: that app has none.
  static let ticket = UUID(uuidString: "00000000-0000-0000-0000-000000000368")!
  static let texts: [(script: ScratchScript, textEdit: String?, safari: String?, terminal: String?)] = [
    (.launch, "launch", "launch", "launch"),
    (.activate, "activate", "activate", "activate"),
    (.windowIDs, "get id of every window", "get id of every window", "get id of every window"),
    (.open(file: "/f"), "open (POSIX file \"/f\")", nil, nil),
    (.newPage(address: "file:///p"), nil, "make new document with properties {URL:\"file:///p\"}", nil),
    (.countBytes(driver: "/d", folder: "/f", ticket: ticket), nil, nil, """
      set scratchTab to do script "exec '/d' --owner-run --terminal-receiver '/f' 00000000-0000-0000-0000-000000000368"
      set scratchTTY to tty of scratchTab
      repeat with candidate in windows
        if tty of selected tab of candidate is scratchTTY then return {id of candidate, scratchTTY}
      end repeat
      """),
    (.exists(window: 4), "return exists window id 4", "return exists window id 4", "return exists window id 4"),
    (.shown(window: 4), """
      if not (exists window id 4) then return missing value
      return path of document of window id 4
      """, """
      if not (exists window id 4) then return missing value
      if (count of tabs of window id 4) is not 1 then return missing value
      return URL of current tab of window id 4
      """, """
      if not (exists window id 4) then return missing value
      if (count of tabs of window id 4) is not 1 then return missing value
      return tty of selected tab of window id 4
      """),
    (.pageTitle(window: 4), nil, "get name of current tab of window id 4", nil),
    (.close(window: 4), "close document of window id 4 saving no", "close window id 4", "close window id 4"),
  ]

  @Test("m14, m15: every AppleScript, word for word. A new or changed one has to be looked at here")
  func everyScript() throws {
    for (script, textEdit, safari, terminal) in Self.texts {
      for (app, name, commands) in [(TargetApp.textEdit, "TextEdit", textEdit), (.safari, "Safari", safari), (.terminal, "Terminal", terminal)] {
        let whole = commands.map { "with timeout of 5 seconds\n  tell application id \"com.apple.\(name)\"\n    \($0)\n  end tell\nend timeout" }
        #expect(script.source(for: app) == whole, "\(script), \(name)")
      }
    }
    // No script that isn't in the table: its first words are the cases of `ScratchScript`, in order.
    let source = try #require(try PrivacyTests.sources("DriverCore").first { $0.name == "ScratchScript.swift" }?.text)
    let cases = source.components(separatedBy: "\n").filter { $0.hasPrefix("  case ") }
      .flatMap { line in line.contains("(") ? [String(line.dropFirst(7).prefix { $0 != "(" })] : line.dropFirst(7).components(separatedBy: ", ") }
    #expect(cases == Self.texts.map { String("\($0.script)".prefix { $0 != "(" }) })
    // And no other place makes one.
    for (name, text) in try PrivacyTests.sources("DriverCore") + PrivacyTests.sources("orbit-acceptance") where name != "ScratchScript.swift" {
      #expect(text.components(separatedBy: "NSAppleScript(").count == (name == "Outbox.swift" ? 2 : 1) && !text.contains("tell application"), "\(name)")
    }
  }

  @Test("The scripts: each app gets only its own, and a name can't break out of its quotes")
  func scripts() throws {
    let ticket = UUID()
    func body(_ script: ScratchScript, _ app: TargetApp) -> String? {
      script.source(for: app)?.components(separatedBy: "\n").dropFirst(2).dropLast(2).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "|")
    }
    #expect(ScratchScript.activate.source(for: .safari)?.components(separatedBy: "\n")[1].hasSuffix("tell application id \"com.apple.Safari\"") == true)
    #expect(body(.open(file: "/a \"b\\"), .textEdit) == "open (POSIX file \"/a \\\"b\\\\\")")
    #expect(body(.newPage(address: "file:///a"), .safari) == "make new document with properties {URL:\"file:///a\"}")
    #expect(body(.countBytes(driver: "/it's", folder: "/f", ticket: ticket), .terminal)?.hasPrefix(
      "set scratchTab to do script \"exec '/it'\\\\''s' --owner-run --terminal-receiver '/f' \(ticket.uuidString)\"|set scratchTTY") == true)
    #expect(body(.close(window: 4), .textEdit) == "close document of window id 4 saving no" && body(.close(window: 4), .terminal) == "close window id 4")
    #expect(body(.shown(window: 4), .terminal) == "if not (exists window id 4) then return missing value|"
            + "if (count of tabs of window id 4) is not 1 then return missing value|return tty of selected tab of window id 4")
    for (script, app) in [(.open(file: "/a"), .safari), (.newPage(address: "x"), .textEdit), (.countBytes(driver: "a", folder: "b", ticket: ticket), .safari),
                          (.pageTitle(window: 4), .terminal)] as [(ScratchScript, TargetApp)] {
      #expect(script.source(for: app) == nil)
      #expect(throws: HarnessError.self) { try Outbox.run(script, in: app) }
    }
  }
}
