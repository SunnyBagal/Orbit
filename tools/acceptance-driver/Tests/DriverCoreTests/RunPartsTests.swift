import AcceptanceChecks
import AppKit
@testable import DriverCore
@testable import orbit_acceptance
import Testing

/// The parts of a run around the checks: its folder, Ctrl-C and the way it begins. No check runs here.
@MainActor
@Suite("Around the run")
struct RunPartsTests {
  @Test("b8: at the end only the run's own folder is deleted, not the one above or a neighbour")
  func scratchFolder() throws {
    let files = FileManager.default
    let parent = files.temporaryDirectory.appendingPathComponent("t364-\(UUID().uuidString)")
    try files.createDirectory(at: parent.appendingPathComponent("neighbour"), withIntermediateDirectories: true)
    let first = try #require(ScratchFolder(in: parent.path)), second = try #require(ScratchFolder(in: parent.path))
    try Data().write(to: URL(fileURLWithPath: first.path + "/file"))
    #expect(first.path != second.path)
    #expect((try files.attributesOfItem(atPath: first.path)[.posixPermissions] as? NSNumber)?.intValue == 0o700)
    first.remove()
    #expect(try files.contentsOfDirectory(atPath: parent.path).sorted() == ["neighbour", (second.path as NSString).lastPathComponent].sorted())
    #expect(ScratchFolder(in: parent.path + "/missing") == nil)
  }

  @Test("b7: Ctrl-C, a closed terminal and kill are noticed", arguments: [SIGINT, SIGTERM, SIGHUP])
  func signals(_ number: Int32) {
    // Ignored first, so a driver that forgot one of them can't end the tests.
    for each in [SIGINT, SIGTERM, SIGHUP] { signal(each, SIG_IGN) }
    stopOnSignals()
    defer {
      for each in [SIGINT, SIGTERM, SIGHUP] { signal(each, SIG_DFL) }
      stopRequested = false
    }
    #expect(!stopRequested)
    raise(number)
    #expect(stopRequested)
  }

  @Test("k4x: a start that failed has no session, gives its reason and leaves nothing that could send")
  func refusedStart() throws {
    let bench = try Bench(), run = try DriverWiringTests.session(bench)
    Input.outbox = bench.outbox
    let start = RunStart(run) { throw HarnessError("refused: made up") }
    guard case .refused(let reason) = start else { Issue.record("it went on"); return }
    #expect(reason == "refused: made up" && start.session == nil && Input.outbox == nil)
    #expect(RunStart(run) {}.session === run)
  }
}
