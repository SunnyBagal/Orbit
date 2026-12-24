import AcceptanceChecks
import AppKit
@testable import DriverCore
@testable import orbit_acceptance
import Testing

/// The first scratch window in TextEdit or Safari, while the app opens other windows too. Every script is answered by the test.
@MainActor
@Suite("Opening a scratch window beside someone's own")
struct OpeningScratchTests {
  /// An app with some windows of its own. `opens` says what appears when it is asked for the scratch document.
  @MainActor
  final class App {
    static let pid: pid_t = 77
    let target: TargetApp
    /// What each window shows, by the app's own number; nil: nothing that has a file.
    var shows: [Int: String?] = [1: "/nowhere/letter.rtf"]
    /// On screen, front to back.
    var screen: [CGWindowID] = [101]
    var runs = true
    var tab: Bool? = false
    var opens: (App, String) -> Void = { app, file in app.shows[2] = file; app.screen.insert(102, at: 0) }
    var openFails = false
    private(set) var sent: [ScratchScript] = []
    private(set) var targets: Targets!

    init(_ target: TargetApp = .textEdit) throws {
      self.target = target
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent("t372-\(UUID().uuidString)")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      var desktop = Desktop()
      desktop.frontApp = { Self.pid }
      desktop.running = { [unowned self] in $0 == target.bundleID && runs ? Self.pid : nil }
      desktop.bundle = { [unowned self] in $0 == Self.pid && runs ? target.bundleID : nil }
      desktop.windows = { [unowned self] in $0 == Self.pid ? screen.map { ($0, 0, .zero) } : [] }
      desktop.isTab = { [unowned self] _, _ in tab }
      desktop.pause = { _ in }
      desktop.run = { [unowned self] script, _ in
        sent.append(script)
        switch script {
        case .windowIDs:
          let list = NSAppleEventDescriptor.list()
          for id in shows.keys.sorted() { list.insert(NSAppleEventDescriptor(int32: Int32(id)), at: 0) }
          return list
        case .open(let file), .newPage(let file):
          opens(self, file)
          if openFails { throw HarnessError("it took too long") }
        case .exists(let id): return NSAppleEventDescriptor(boolean: shows[id] != nil)
        case .shown(let id): return (shows[id] ?? nil).map { NSAppleEventDescriptor(string: $0) } ?? .null()
        case .close(let id): shows[id] = nil
        default: break
        }
        return .null()
      }
      targets = Targets(scratch: folder, desktop: desktop)
    }

    var closed: [Int] { sent.compactMap { if case .close(let id) = $0 { id } else { nil } } }
  }

  static let scratch = "TextEdit, \"TextEdit scratch.rtf\""

  @Test("One new window that shows the scratch file is taken, and closed at the end; the other stays")
  func usual() throws {
    let app = try App()
    let window = try app.targets.window(.textEdit)
    #expect(window.id == 2 && window.quartzID == 102 && app.targets.isFront(window))
    #expect(app.targets.closeAll() && app.closed == [2] && app.targets.stillOpen.isEmpty)
  }

  @Test("Two at once: the run doesn't use either, closes its own at the end and leaves the other alone")
  func two() throws {
    for own in [2, 3] {
      let app = try App()
      app.opens = { app, file in
        app.shows[own] = file
        app.shows[5 - own] = .some("/nowhere/restored.rtf")
        app.screen = [102, 103, 101]
      }
      #expect(throws: HarnessError(Targets.several)) { try app.targets.window(.textEdit) }
      #expect(throws: HarnessError.self, "nor later in the run") { try app.targets.window(.textEdit) }
      #expect(app.targets.all.allSatisfy { !app.targets.isFront($0) }, "so nothing is typed")
      #expect(app.targets.closeAll() && app.closed == [own] && app.targets.stillOpen.isEmpty)
      #expect(app.shows.count == 2)
    }
  }

  @Test("Two at once and none shows the file yet: the end looks again, closes it, or names it")
  func unknown() throws {
    for appears in [true, false] {
      let app = try App()
      var file = ""
      app.opens = { app, asked in
        file = asked
        app.shows[2] = .some(nil)
        app.shows[3] = .some(nil)
      }
      #expect(throws: HarnessError(Targets.several)) { try app.targets.window(.textEdit) }
      #expect(app.targets.all.isEmpty)
      if appears { app.shows[3] = file }
      #expect(app.targets.closeAll() == appears)
      #expect(app.closed == (appears ? [3] : []) && app.targets.stillOpen == (appears ? [] : [Self.scratch]))
    }
  }

  @Test("Only someone's own window appears: it is never taken for the scratch one, and the end names the scratch document")
  func onlyTheOther() throws {
    let app = try App()
    app.opens = { app, _ in app.shows[2] = "/nowhere/restored.rtf"; app.screen.insert(102, at: 0) }
    #expect(throws: HarnessError.self) { try app.targets.window(.textEdit) }
    #expect(app.targets.all.isEmpty && !app.targets.closeAll() && app.closed.isEmpty && app.targets.stillOpen == [Self.scratch])
  }

  @Test("TextEdit answers too late but opened the document: the end finds and closes it. If TextEdit has quit, nothing is asked")
  func tooLate() throws {
    for quits in [false, true] {
      let app = try App()
      app.openFails = true
      #expect(throws: HarnessError.self) { try app.targets.window(.textEdit) }
      if quits { app.runs = false }
      let asked = app.sent.count
      #expect(app.targets.closeAll() && app.targets.stillOpen.isEmpty && app.closed == (quits ? [] : [2]))
      #expect(!quits || app.sent.count == asked, "a script would open TextEdit again")
    }
  }

  @Test("The scratch document as a tab, or when that can't be read: it stops before anything is typed and closes only its own")
  func tabs() throws {
    for tab in [true, nil] as [Bool?] {
      let app = try App()
      app.tab = tab
      #expect(throws: HarnessError(Targets.tabbed)) { try app.targets.window(.textEdit) }
      #expect(app.targets.all.allSatisfy { !app.targets.isFront($0) })
      #expect(app.targets.closeAll() && app.closed == [2] && app.shows.count == 1)
    }
  }

  @Test("Safari opens two at once: the scratch page is still closed at the end")
  func safari() throws {
    let app = try App(.safari)
    app.opens = { app, address in app.shows[2] = address; app.shows[3] = "https://example.com/" }
    #expect(throws: HarnessError.self) { try app.targets.window(.safari) }
    #expect(app.targets.closeAll() && app.closed == [2])
  }
}
