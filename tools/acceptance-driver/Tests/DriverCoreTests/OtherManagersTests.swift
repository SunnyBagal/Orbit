@testable import DriverCore
import Foundation
import Testing

/// Clipboard managers besides Maccy, found by the app names of the running programs, as `scripts/day_guard.py` does.
@Suite("Other clipboard managers")
struct OtherManagersTests {
  private func refusal(_ programs: [String]) -> String? {
    let others = Dictionary(uniqueKeysWithValues: programs.enumerated().map { (pid_t(100 + $0.offset), $0.element) })
    return TestCopy.refusal(TestCopy.facts(of: TestCopyFactsTests.copy, in: TestCopyFactsTests.mac(others: others)), place: TestCopyFactsTests.place)
  }

  @Test("Each one is a refusal that names it", arguments: ["Raycast", "Alfred 5", "Alfred", "Flycut", "Clipy", "CopyClip 2", "Paste", "Pastebot",
                                                           "LaunchBar", "Keyboard Maestro Engine", "BetterTouchTool", "Copy 'Em"])
  func named(_ name: String) {
    let reason = "refused: \(name) is running and would record the test clips; quit it first"
    #expect(refusal(["/Applications/\(name).app/Contents/MacOS/\(name)"]) == reason)
    #expect(refusal(["/usr/bin/tail", "/Users/someone/Apps/\(name).app/Contents/Library/Helper"]) == reason, "a helper of it, elsewhere")
  }

  @Test("Other apps, macOS's own and names that only look alike are let through")
  func quiet() {
    #expect(refusal(["/Applications/Eclipse.app/Contents/MacOS/eclipse", "/Applications/Safari.app/Contents/MacOS/Safari",
                     "/System/Library/CoreServices/PasteboardThing.app/Contents/MacOS/PasteboardThing", "/usr/local/bin/clipper",
                     "/Users/someone/Raycast/notes"]) == nil)
  }

  @Test("The copy is not opened again while one runs")
  func reopen() {
    var mac = TestCopyFactsTests.mac(others: [77: "/Applications/Raycast.app/Contents/MacOS/Raycast"])
    mac.processes = { [77] }  // the copy itself is quit
    #expect(TestCopy.openRefusal(place: TestCopyFactsTests.place, in: mac) == "refused: Raycast is running and would record the test clips; quit it first")
  }

  @Test("Its verdict is that of scripts/day_guard.py, for each of these names")
  func sameNames() throws {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    let script = try String(contentsOf: root.appendingPathComponent("scripts/day_guard.py"), encoding: .utf8)
    let start = try #require(script.range(of: "MANAGERS = re.compile("))
    let end = try #require(script.range(of: ", re.IGNORECASE)", range: start.upperBound..<script.endIndex))
    // Python joins the r"…" pieces that stand after each other.
    let pieces = script[start.upperBound..<end.lowerBound].split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    try #require(pieces.count == 2 && pieces.allSatisfy { $0.hasPrefix("r\"") && $0.hasSuffix("\"") })
    let pattern = pieces.map { String($0.dropFirst(2).dropLast()) }.joined()

    // Every name the pattern spells out, so that one added there and not here is noticed.
    let spelled = try #require(pattern.range(of: "^(")).upperBound
    let words = pattern[spelled...].prefix { $0 != "$" }.dropLast().components(separatedBy: "|").map { $0.prefix { !"(?.".contains($0) } }.map(String.init)
    #expect(words.count == 12)
    let names = words + words.map { $0.uppercased() } + words.map { $0 + " Helper" } + words.map { "My " + $0 }
      + ["Alfred 5", "Alfred 12", "Alfred ", "Alfred Five", "Keyboard Maestro Engine", "Keyboard Maestro Editor", "Copy 'Em", "Copy Em", "Copy 'Em 2", "Copy That",
         "Clipy", "CopyClip 2", "iClip", "Paste", "Pastebot", "Eclipse", "eclipse clip", "ClipEclipse", "Toolpaste", "Safari", "Notes", "Orbit Test Copy", ""]
    for name in names {
      let theirs = name.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
      #expect(TestCopy.isManager(name) == theirs, "\(name)")
    }
  }
}
