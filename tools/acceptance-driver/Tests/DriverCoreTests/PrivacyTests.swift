import DriverCore
import Foundation
import Testing

/// Privacy and safety rules for the driver, checked in its source (CLAUDE.md: Privacy,
/// Maccy is read-only; issue 138: synthetic content only, results record shape only).
@Suite("Driver privacy and safety")
struct PrivacyTests {
  static let package = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()  // DriverCoreTests
    .deletingLastPathComponent()  // Tests
    .deletingLastPathComponent()  // acceptance-driver

  static func sources(_ target: String) throws -> [(name: String, text: String)] {
    let directory = package.appendingPathComponent("Sources/\(target)")
    return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      .filter { $0.pathExtension == "swift" }
      .map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
  }

  @Test("Store queries select IDs, times, counts, pins and sizes, never titles or bytes")
  func storeQueriesAreShapeOnly() {
    for sql in StoreQueries.all {
      let lowered = sql.lowercased()
      for banned in ["title", "folded", "item_search", "item_fts", "select *", ".*", "insert", "update", "delete", "pragma",
                     "attach", "sourceapp", "contenthash", "blobhash ="] {
        #expect(!lowered.contains(banned), "\(banned) in \(sql)")
      }
      let withoutLength = lowered.replacingOccurrences(of: "length(data)", with: "")
      #expect(!withoutLength.contains("data"), "representation bytes selected in \(sql)")
      #expect(lowered.hasPrefix("select"))
    }
  }

  @Test("The driver opens Orbit's store read-only and runs only StoreQueries")
  func storeIsReadOnly() throws {
    let probe = try #require(try Self.sources("orbit-acceptance").first { $0.name == "StoreProbe.swift" }?.text)
    #expect(probe.contains("?mode=ro\""))
    #expect(probe.contains("SQLITE_OPEN_READONLY"))
    #expect(probe.contains("precondition(StoreQueries.all.contains(sql)"))
    #expect(!probe.contains("sqlite3_exec"))
    #expect(!probe.contains("sqlite3_column_blob"))
  }

  @Test("No clipboard text is read back: the pasteboard gives type lists and the item-id marker only")
  func pasteboardReads() throws {
    for (name, text) in try Self.sources("orbit-acceptance") {
      for banned in ["string(forType", "readObjects", "propertyList(forType", "stringForType", "NSPasteboard.general.data"] {
        #expect(!text.contains(banned), "\(banned) in \(name)")
      }
    }
    let session = try #require(try Self.sources("orbit-acceptance").first { $0.name == "Session.swift" }?.text)
    #expect(session.components(separatedBy: "data(forType:").count == 2, "one data read: the marker")
    #expect(session.contains("data(forType: marker)"))
  }

  @Test("Accessibility reads frames, roles, selection and sizes; text only for gated badges and menu labels")
  func accessibilityReads() throws {
    let all = try Self.sources("orbit-acceptance")
    for (name, text) in all {
      let titleReads = text.components(separatedBy: "kAXTitleAttribute").count - 1
      #expect(titleReads == (name == "OrbitMenus.swift" ? 1 : 0), "title read in \(name)")
      #expect(!text.contains("kAXDescriptionAttribute"), "description read in \(name)")
      #expect(!text.contains("kAXSelectedTextAttribute"), "selected text read in \(name)")
      let valueReads = text.components(separatedBy: "kAXValueAttribute").count - 1
      #expect(valueReads == (name == "OrbitAX.swift" ? 1 : 0), "value read in \(name)")
    }
    let ax = try #require(all.first { $0.name == "OrbitAX.swift" }?.text)
    #expect(ax.contains("frame.width <= 40, frame.height > 0, frame.height <= 24"))
    #expect(ax.contains("BadgeLabel.slot(value)"))
    // Menu labels: only items of a menu in Orbit's process, mapped to a fixed entry at once.
    let menus = try #require(all.first { $0.name == "OrbitMenus.swift" }?.text)
    #expect(menus.contains("AXUIElementCreateApplication(pid)") && menus.contains("kAXMenuItemRole"))
    #expect(menus.contains("MenuTitles.entry(title)"))
    #expect(!menus.contains("print(") && !menus.contains("return title"))
  }

  @Test("Typing through the system needs a frontmost scratch window; Orbit's settings are only read")
  func slice2Safety() throws {
    let all = try Self.sources("orbit-acceptance")
    let driver = try #require(all.first { $0.name == "Slice2Driver.swift" }?.text)
    let guardIndex = try #require(driver.range(of: "guard let window = targets.windows[target], targets.isFront(window) else {"))
    let typeIndex = try #require(driver.range(of: "try Input.typeThroughSession(text)"))
    #expect(guardIndex.lowerBound < typeIndex.lowerBound)
    for (name, text) in all {
      #expect(!text.contains("CFPreferencesSetAppValue") && !text.contains("defaults write"), "settings written in \(name)")
      #expect(text.components(separatedBy: "typeThroughSession(").count - 1 == (name == "Slice2Driver.swift" ? 1 : name == "Events.swift" ? 1 : 0),
              "system typing in \(name)")
    }
    #expect(driver.contains("throw DriverError(\"could not confirm the clicked row is the driver's item\")"),
            "menu Pin and Delete act only on a confirmed driver row")
    let events = try #require(all.first { $0.name == "Events.swift" }?.text)
    #expect(events.contains("guard scalar.isASCII, scalar.properties.isLowercase else"))
  }

  @Test("Output never prints or stores text from outside the driver")
  func noContentInOutput() throws {
    for (name, text) in try Self.sources("orbit-acceptance") {
      #expect(!text.contains("print(token"), "token printed in \(name)")
      #expect(!text.contains("os_log") && !text.contains("NSLog"), "logging in \(name)")
    }
    let files = try #require(try Self.sources("DriverCore").first { $0.name == "ResultFiles.swift" }?.text)
    #expect(files.contains("posixPermissions: 0o600") && files.contains("posixPermissions: 0o700"))
  }

  @Test("Scratch windows are closed by reference, Terminal input is never saved, Maccy is never named")
  func safety() throws {
    for (name, text) in try Self.sources("orbit-acceptance") {
      #expect(!text.contains("close document 1"), "TextEdit cleanup must hold a scratch reference (\(name))")
      #expect(!text.contains("close front window") && !text.contains("close current tab of front window"))
      #expect(!text.contains("cat >>"), "Terminal input must not be written to disk (\(name))")
      #expect(!text.lowercased().contains("maccy"), "the driver never touches Maccy (\(name))")
      #expect(!text.contains("features.json"), "the driver never flips features.json (\(name))")
      #expect(!text.contains("terminate()") && !text.contains("forceTerminate"), "the driver quits no app (\(name))")
    }
  }

  @Test("Every Orbit ⌘V is counted and guarded; panel keys go to Orbit's process only")
  func guarded() throws {
    let session = try #require(try Self.sources("orbit-acceptance").first { $0.name == "Session.swift" }?.text)
    #expect(session.contains("if type == .keyDown { orbitPasteKeyDowns += 1 }"))
    #expect(session.contains("targets.isFront(armed.window)"))
    #expect(session.contains("CFEqual(focused, armed.field)"))
    #expect(session.contains("try Input.key(try key.keyCode, flags: modifiers.cgFlags, to: orbit.processIdentifier)"))
  }
}
