@testable import DriverCore
import AppKit
import Testing

/// What the proof reads about the Mac, from a made-up one: which facts are read, and that each is read every time.
@Suite("The facts behind the proof")
struct TestCopyFactsTests {
  static let place = TestCopy.Place(userHome: "/Users/someone")
  static let copy: pid_t = 4242

  /// A Mac where the test copy runs alone.
  static func mac(running: Set<String> = [], others: [pid_t: String] = [:], files: [String]? = [place.store], links: Int = 1) -> TestCopy.System {
    TestCopy.System(bundle: { $0 == copy ? (TestCopy.bundleID, place.app) : (nil, nil) },
                    executable: { $0 == copy ? place.executable : others[$0] },
                    openFiles: { $0 == copy ? files?.map { TestCopy.OpenFile(path: $0, links: links) } : nil },
                    runs: { running.contains($0) },
                    processes: { [copy, 1] + others.keys })
  }

  private func refusal(_ system: TestCopy.System) -> String? {
    TestCopy.refusal(TestCopy.facts(of: Self.copy, in: system), place: Self.place)
  }

  @Test("The test copy alone is accepted")
  func alone() { #expect(refusal(Self.mac()) == nil) }

  @Test("Maccy running is a refusal that names it; it is looked up by its bundle ID only")
  func maccy() {
    #expect(TestCopy.clipboardManagers == ["org.p0deje.Maccy"])
    #expect(refusal(Self.mac(running: ["org.p0deje.Maccy"])) == "refused: Maccy is running and would record the test clips; quit it first")
    #expect(refusal(Self.mac(running: ["com.apple.TextEdit"])) == nil)
  }

  @Test("Another Orbit is a refusal by its bundle ID, by its program, and when processes can't be listed")
  func otherOrbit() {
    let reason = "refused: another Orbit is running; quit it first"
    #expect(refusal(Self.mac(running: [TestCopy.realBundleID])) == reason)
    #expect(refusal(Self.mac(others: [77: "/Users/someone/Desktop/Other.app/Contents/MacOS/Orbit"])) == reason)
    #expect(refusal(Self.mac(others: [77: "/usr/bin/tail"])) == nil)
    var blind = Self.mac()
    blind.processes = { nil }
    #expect(refusal(blind) == reason)
  }

  @Test("Every open store counts, not only the first")
  func secondStore() {
    let real = "/Users/someone/Library/Application Support/Orbit/orbit.sqlite"
    for files in [[Self.place.store, real], [real, Self.place.store]] {
      #expect(TestCopy.facts(of: Self.copy, in: Self.mac(files: files)).openStores == [Self.place.store, real])
      #expect(refusal(Self.mac(files: files)) == "refused: the target does not have the test copy's own store open")
    }
  }

  @Test("A store that has a second name on disk is refused")
  func linkedStore() {
    #expect(refusal(Self.mac(links: 2)) == "refused: the test copy's store is linked to another file")
    #expect(refusal(Self.mac(links: 0)) != nil)
    var mac = Self.mac()
    for links in [[1, 2], [2, 1]] {
      mac.openFiles = { _ in links.map { TestCopy.OpenFile(path: Self.place.store, links: $0) } }
      #expect(refusal(mac) == "refused: the test copy's store is linked to another file", "opened twice: \(links)")
    }
  }

  @Test("The live reading: this process is listed, and running apps are found by their ID")
  func live() throws {
    let live = TestCopy.System.live
    #expect(try #require(live.processes()).contains(getpid()))
    #expect(live.executable(getpid()) != nil)
    for id in Set(NSWorkspace.shared.runningApplications.prefix(5).filter { !$0.isTerminated }.compactMap(\.bundleIdentifier)) {
      #expect(live.runs(id), "\(id)")
    }
    #expect(!live.runs("com.sunnybagal.orbit.t318.nothing"))
  }
}
