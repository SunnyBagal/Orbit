import AcceptanceChecks
@testable import DriverCore
import Foundation
import Testing

/// The driver can only reach the test copy. Fake processes and made-up paths; no Orbit is started or read.
@Suite("Only the test copy")
struct TestCopyTests {
  static let place = TestCopy.Place(userHome: "/Users/someone")
  static let good = TestCopy.Facts(pid: 4242, bundleID: TestCopy.bundleID, bundlePath: place.app, executable: place.executable,
                                   openStores: [place.store], storeLinks: 1, otherOrbit: false, clipboardManager: false)

  private func refused(_ change: (inout TestCopy.Facts) -> Void) -> Bool {
    var facts = Self.good
    change(&facts)
    return TestCopy.refusal(facts, place: Self.place) != nil
  }

  @Test("The copy itself is accepted")
  func accepted() { #expect(TestCopy.refusal(Self.good, place: Self.place) == nil) }

  @Test("The installed Orbit is refused by its ID alone and by its path alone, however it is written")
  func installed() {
    #expect(refused { $0.bundleID = "com.sunnybagal.orbit" }, "real ID in the copy's folder")
    for app in ["/Applications/Orbit.app", "/applications/orbit.app", "/Applications/Utilities/Orbit.app", "/System/Volumes/Data/Applications/Orbit.app",
                "/Applications/../Applications/Orbit.app", "/Users/../Applications/Orbit.app"] {
      #expect(refused { $0.bundlePath = app }, "\(app)")
      #expect(refused { $0.executable = app + "/Contents/MacOS/Orbit" }, "\(app)")
      #expect(TestCopy.isInstalled(app), "\(app)")
    }
    #expect(!TestCopy.isInstalled(Self.place.app) && !TestCopy.isInstalled("/Users/someone/Applications/Orbit.app"))
  }

  @Test("Every single fact that is missing or different is a refusal")
  func eachFact() {
    #expect(refused { $0.pid = 0 } && refused { $0.pid = -1 })
    #expect(refused { $0.bundleID = nil } && refused { $0.bundleID = "com.sunnybagal.orbit.t268.main" })
    #expect(refused { $0.bundlePath = nil } && refused { $0.bundlePath = "/Users/someone/Desktop/Orbit Test Copy.app" })
    #expect(refused { $0.executable = nil } && refused { $0.executable = Self.place.app + "/Contents/MacOS/Other" })
    let real = "/Users/someone/Library/Application Support/Orbit/orbit.sqlite"
    #expect(refused { $0.openStores = nil } && refused { $0.openStores = [] })
    #expect(refused { $0.openStores = [real] } && refused { $0.openStores = [Self.place.store, real] })
    #expect(refused { $0.storeLinks = 2 } && refused { $0.storeLinks = 0 })
    #expect(refused { $0.otherOrbit = true })
    #expect(refused { $0.clipboardManager = true })
  }

  @Test("The copy's place, ID and settings domain are never the real ones")
  func constants() {
    #expect(TestCopy.bundleID != TestCopy.realBundleID && OrbitPreferences.domain == TestCopy.bundleID)
    #expect(TestCopy.Place.current.home.hasSuffix("/Projects/orbit-work/test-copy/home"))
    #expect(!TestCopy.Place.current.store.hasSuffix("/Library/Application Support/Orbit/orbit.sqlite")
            || TestCopy.Place.current.store.contains("/test-copy/home/"))
  }

  @Test("No option points the driver at another app")
  func options() throws {
    #expect(throws: Options.ParseError.self) { try Options.parse(["--out", "r", "--app", "/Applications/Orbit.app"]) }
    // Every option there is. A new one has to be looked at here: it must not choose the target.
    let source = try String(contentsOf: PrivacyTests.package.appendingPathComponent("Sources/DriverCore/Options.swift"), encoding: .utf8)
    let options = source.components(separatedBy: "\n").filter { $0.contains("case \"--") }
      .flatMap { $0.components(separatedBy: "\"").filter { $0.hasPrefix("--") } }
    #expect(options == ["--out", "--only", "--trials-per-app", "--click-trials", "--latency-trials", "--hotkey",
                        "--plain-text-default", "--accessibility-denied", "--revision"])
  }

  @Test("Settings: only an allow-list holding nothing but the driver's own source will do")
  func settings() {
    let good: [String: Any] = ["ignoreAllAppsExceptListed": true, "ignoredApps": [TestCopy.clipSource]]
    #expect(TestCopy.settingsRefusal(good) == nil)
    #expect(TestCopy.settingsRefusal(nil) != nil && TestCopy.settingsRefusal([:]) != nil)
    for (key, value) in [("ignoreAllAppsExceptListed", false), ("ignoredApps", [TestCopy.clipSource, "com.apple.TextEdit"]), ("ignoredApps", [String]())] as [(String, Any)] {
      #expect(TestCopy.settingsRefusal(good.merging([key: value]) { $1 }) != nil, "\(key)")
    }
  }

  // MARK: Real processes that are not Orbit

  /// `/usr/bin/tail -f <file>`: a process that keeps the file open.
  private func holding(_ file: URL, _ body: (pid_t) throws -> Void) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: file)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
    process.arguments = ["-f", file.path]
    try process.run()
    defer { process.terminate(); process.waitUntilExit() }
    let wanted = TestCopy.realPath(file.path)
    for _ in 0..<200 where TestCopy.openFiles(of: process.processIdentifier)?.contains { $0.path == wanted } != true { usleep(10_000) }
    try body(process.processIdentifier)
  }

  @Test("The open store is read from the kernel, and a stand-in process is refused even with the right store")
  func fakeProcess() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("t311-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let place = TestCopy.Place(userHome: home.path)
    try holding(URL(fileURLWithPath: place.store)) { pid in
      let facts = TestCopy.facts(of: pid)
      #expect(facts.openStores == [place.store])
      #expect(facts.executable == "/usr/bin/tail" && facts.bundleID == nil)
      #expect(TestCopy.refusal(facts, place: place) != nil)
    }
    // The same file under the real store's name: only its link count tells.
    let real = home.appendingPathComponent("linked/orbit.sqlite")
    try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
    try holding(URL(fileURLWithPath: place.store)) { pid in
      #expect(TestCopy.facts(of: pid).storeLinks == 1)
      try FileManager.default.linkItem(at: URL(fileURLWithPath: place.store), to: real)
      var facts = TestCopy.facts(of: pid)
      #expect(facts.openStores == [place.store] && facts.storeLinks == 2)
      (facts.bundleID, facts.bundlePath, facts.executable) = (TestCopy.bundleID, place.app, place.executable)
      (facts.otherOrbit, facts.clipboardManager) = (false, false)
      #expect(TestCopy.refusal(facts, place: place) == "refused: the test copy's store is linked to another file")
    }
    let other = home.appendingPathComponent("Library/Application Support/Orbit/orbit.sqlite")
    try holding(other) { pid in
      var facts = TestCopy.facts(of: pid)
      #expect(facts.openStores == [TestCopy.realPath(other.path)])
      (facts.bundleID, facts.bundlePath, facts.executable) = (TestCopy.bundleID, place.app, place.executable)
      (facts.otherOrbit, facts.clipboardManager) = (false, false)
      #expect(TestCopy.refusal(facts, place: place) == "refused: the target does not have the test copy's own store open")
    }
  }

  @Test("A process that is gone, or whose files can't be read, is refused")
  func unreadable() {
    #expect(TestCopy.openFiles(of: 99_999_999) == nil && TestCopy.executable(of: 99_999_999) == nil)
    #expect(TestCopy.refusal(TestCopy.facts(of: 99_999_999), place: Self.place) != nil)
    #expect(TestCopy.openFiles(of: 1) == nil, "another user's process")
  }

  // MARK: The driver asks

  @Test("Every way to post an event asks for the proof first, and nothing else posts")
  func everyEventAsks() throws {
    let all = try PrivacyTests.sources("orbit-acceptance")
    func text(_ name: String) throws -> String { try #require(all.first { $0.name == name }?.text) }
    /// Between the start of a function and its first event there is a proof.
    func asks(_ body: String, before event: String) -> Bool {
      guard let first = body.range(of: event) else { return true }
      return body[..<first.lowerBound].contains("permit()")
    }
    let functions = try text("Events.swift").components(separatedBy: "static func ").dropFirst()
    let posting = functions.filter { $0.contains(".post") }
    #expect(posting.count == 7, "key, type, unicodeKey, aim, rightClick, click, movePointer")
    for body in posting { #expect(asks(body, before: ".post"), "\(body.prefix(30))") }
    for body in try text("OrbitMenus.swift").components(separatedBy: "static func ").dropFirst() {
      #expect(asks(body, before: "AXUIElementPerformAction(") && asks(body, before: "AXUIElementSetAttributeValue("), "\(body.prefix(30))")
    }
    let space = try #require(try text("Slice2Driver.swift").components(separatedBy: "func switchDesktopSpace(").last)
    #expect(asks(space, before: ".post"))
    #expect(try text("Events.swift").contains("static var permit: () throws -> Void = { throw DriverError("))
    let session = try text("Session.swift")
    #expect(session.components(separatedBy: "Input.permit = ").count == 2 && session.contains("Input.permit = { [unowned self] in try requireTestCopy() }"))
    #expect(session.contains("if let reason = TestCopy.refusal(TestCopy.facts(of: orbit.processIdentifier), place: place) { throw DriverError(reason) }"))
    for (name, text) in all where name != "Session.swift" { #expect(!text.contains("Input.permit = "), "\(name)") }
  }

  @Test("Every write to the pasteboard is proven first and names the driver as its source")
  func everyCopyAsks() throws {
    var writes = 0
    for (name, text) in try PrivacyTests.sources("orbit-acceptance") {
      for before in text.components(separatedBy: "ownChange = board.clearContents()").dropLast() {
        let near = before.suffix(420)
        if near.contains("func clearOwnClip()") { continue }
        writes += 1
        #expect(near.contains("try requireClosedCopy()") && near.contains("nameSource(item)"), "\(name)")
      }
    }
    #expect(writes == 4, "text, image, marked copy, large image")
  }

  @Test("The driver's source knows no other app, store or settings")
  func noOtherTarget() throws {
    for (name, text) in try PrivacyTests.sources("orbit-acceptance") {
      let code = text.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
      for banned in ["/Applications", "\"com.sunnybagal.orbit\"", "realBundleID", "applicationSupportDirectory", "ordinaryStore"] {
        #expect(!code.contains(banned), "\(banned) in \(name)")
      }
    }
    let main = try #require(try PrivacyTests.sources("orbit-acceptance").first { $0.name == "main.swift" }?.text)
    let proof = try #require(main.range(of: "TestCopy.refusal("))
    let store = try #require(main.range(of: "StoreProbe(place: place)"))
    let start = try #require(main.range(of: "made.start()"))
    #expect(proof.lowerBound < store.lowerBound && store.lowerBound < start.lowerBound)
  }

  @Test("The script that makes the copy and the driver agree on every name")
  func sameNames() throws {
    let script = PrivacyTests.package.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/prepare_test_copy.py")
    let text = try String(contentsOf: script, encoding: .utf8)
    for line in ["BUNDLE_ID = \"\(TestCopy.bundleID)\"", "CLIP_SOURCE = \"\(TestCopy.clipSource)\"", "APP_NAME = \"Orbit Test Copy.app\"",
                 "FOLDER = \"Projects/orbit-work/test-copy\""] {
      #expect(text.contains(line), "\(line)")
    }
  }

  @Test("How long one proof takes")
  func cost() {
    let clock = ContinuousClock()
    var times = (0..<300).map { _ in clock.measure { _ = TestCopy.refusal(TestCopy.facts(of: getpid()), place: Self.place) } }
    times.sort()
    print("T311 proof: median \(times[150]), p95 \(times[285]), worst \(times[299])")
    #expect(times[150] < .milliseconds(50))
  }
}
