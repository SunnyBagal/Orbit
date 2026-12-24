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

  /// Every source file of a target, those in subfolders too (`More/File.swift`). A file that isn't Swift is an error:
  /// no test here could read it.
  static func sources(_ target: String) throws -> [(name: String, text: String)] {
    struct NotSwift: Error { let name: String }
    let directory = package.appendingPathComponent("Sources/\(target)")
    var found: [(name: String, text: String)] = []
    for name in try FileManager.default.subpathsOfDirectory(atPath: directory.path).sorted() {
      let file = directory.appendingPathComponent(name)
      let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
      if attributes[.type] as? FileAttributeType == .typeDirectory || file.lastPathComponent == ".DS_Store" { continue }
      guard name.hasSuffix(".swift"), attributes[.type] as? FileAttributeType == .typeRegular else { throw NotSwift(name: name) }
      found.append((name, try String(contentsOf: file, encoding: .utf8)))
    }
    return found
  }

  @Test("Store queries select IDs, times, counts, pins and sizes, never titles or bytes")
  func storeQueriesAreShapeOnly() {
    #expect(StoreQueries.all == StoreQueries.shapeQueries + StoreQueries.markerCounts)
    for sql in StoreQueries.shapeQueries {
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

  @Test("A023's marker queries only count rows matching the driver's own pattern")
  func markerQueriesCountOnly() {
    #expect(StoreQueries.markerCounts.count == 3)
    for sql in StoreQueries.markerCounts {
      let lowered = sql.lowercased()
      #expect(lowered.hasPrefix("select count(*) from "), "\(sql)")
      #expect(lowered.components(separatedBy: "select").count == 2, "one select in \(sql)")
      #expect(lowered.hasSuffix(" like ?1") || lowered.hasSuffix(" match ?1"), "one pattern parameter in \(sql)")
      for banned in ["data", "insert", "update", "delete", "pragma", "attach", "sourceapp", "group by", "length("] {
        #expect(!lowered.contains(banned), "\(banned) in \(sql)")
      }
    }
    // The patterns are the driver's own search key, quoted for FTS or wrapped for LIKE.
    #expect(MarkedCopies.likePattern("tag-label") == "%tag-label%" && MarkedCopies.ftsPhrase("tag-label") == "\"tag-label\"")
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
    for (name, text) in try Self.sources("orbit-acceptance") + Self.sources("DriverCore") {
      #expect(text.components(separatedBy: "data(forType:").count == (name == "Outbox.swift" ? 2 : 1), "one data read, the marker: \(name)")
    }
    let outbox = try #require(try Self.sources("DriverCore").first { $0.name == "Outbox.swift" }?.text)
    #expect(outbox.contains("data(forType: NSPasteboard.PasteboardType(PasteboardShape.marker))"))
  }

  @Test("Accessibility reads frames, roles, selection and sizes; text only for gated badges and menu labels")
  func accessibilityReads() throws {
    let all = try Self.sources("orbit-acceptance")
    for (name, text) in all {
      let titleReads = text.components(separatedBy: "kAXTitleAttribute").count - 1
      #expect(titleReads == (name == "OrbitMenus.swift" ? 1 : 0), "title read in \(name)")
      let descriptionReads = text.components(separatedBy: "kAXDescriptionAttribute").count - 1
      #expect(descriptionReads == (name == "OrbitMenus.swift" ? 1 : 0), "description read in \(name)")
      #expect(!text.contains("kAXSelectedTextAttribute"), "selected text read in \(name)")
      let valueReads = text.components(separatedBy: "kAXValueAttribute").count - 1
      #expect(valueReads == (name == "OrbitAX.swift" || name == "OrbitMenus.swift" ? 1 : 0), "value read in \(name)")
    }
    let ax = try #require(all.first { $0.name == "OrbitAX.swift" }?.text)
    #expect(ax.contains("frame.width <= 40, frame.height > 0, frame.height <= 24"))
    #expect(ax.contains("BadgeLabel.slot(value)"))
    // Menu labels: only items of a menu in Orbit's process, mapped to a fixed entry at once.
    let menus = try #require(all.first { $0.name == "OrbitMenus.swift" }?.text)
    #expect(menus.contains("AXUIElementCreateApplication(pid)") && menus.contains("kAXMenuItemRole"))
    #expect(menus.contains("MenuTitles.entry(title)") && menus.contains("StatusMenuTitles.entry(title)"))
    #expect(menus.contains("SettingsLabels.control(label(element)) == setting"))
    #expect(!menus.contains("print(") && !menus.contains("return title"))
    // Labels are read only through `label(_:)`, which only mapping code calls.
    #expect(menus.components(separatedBy: "private static func label(").count == 2)
    for line in menus.split(separator: "\n") where line.contains("label(") && !line.contains("func label(") {
      #expect(line.contains("Titles.entry(") || line.contains("SettingsLabels.") || line.contains("let title = label(item)"),
              "label used outside a mapping: \(line)")
    }
    // A control's value only from a mapped control, only as a bool or a number.
    #expect(menus.components(separatedBy: "mappedValue(").count - 1 == 3)
    #expect(menus.contains("(mappedValue(toggle) as? NSNumber)?.boolValue"))
    #expect(menus.contains("guard let text = mappedValue(field) as? String else { return nil }"))
  }

  @Test("Panel pixels stay in memory: captured in one file, never written or encoded, and never requested")
  func pixelsStayInMemory() throws {
    let all = try Self.sources("orbit-acceptance")
    for (name, text) in all {
      let captures = text.components(separatedBy: "SCScreenshotManager").count - 1
      #expect(captures == (name == "OrbitPixels.swift" ? 1 : 0), "screen capture in \(name)")
      #expect(!text.contains("CGRequestScreenCaptureAccess"), "the driver never asks for Screen Recording (\(name))")
    }
    let pixels = try #require(all.first { $0.name == "OrbitPixels.swift" }?.text)
    for banned in ["CGImageDestination", "representation(", "write(", "FileManager", "print(", "NSPasteboard"] {
      #expect(!pixels.contains(banned), "\(banned) in OrbitPixels.swift")
    }
  }

  @Test("A024 and A025 quit Orbit only through its menu, never with clear on quit on, and write settings only while it's quit")
  func quitAndRestoreSafety() throws {
    let all = try Self.sources("orbit-acceptance")
    let driver = try #require(all.first { $0.name == "Slice3Driver.swift" }?.text)
    let quit = try #require(driver.range(of: "func quitThroughMenu() throws -> Bool {"))
    let quitGuard = try #require(driver.range(of: "guard savedClearOnQuit() == false else {", range: quit.upperBound..<driver.endIndex))
    let quitPress = try #require(driver.range(of: "try chooseStatusMenu([.quit])", range: quit.upperBound..<driver.endIndex))
    #expect(quitGuard.lowerBound < quitPress.lowerBound)
    #expect(driver.components(separatedBy: "chooseStatusMenu([.quit])").count == 2, "one Quit, inside quitThroughMenu")

    let settings = try #require(all.first { $0.name == "Slice3Settings.swift" }?.text)
    let terminated = try #require(settings.range(of: "guard try quitThroughMenu(), orbit.isTerminated,"))
    let write = try #require(settings.range(of: "try outbox.putBack("))
    #expect(terminated.lowerBound < write.lowerBound, "settings are written only after Orbit quit")
    #expect(settings.contains("guard PersistedSetting.changed.contains(setting) else {"))
    // Typing into Settings only once the field has focus.
    let focus = try #require(settings.range(of: "guard OrbitMenus.focus(control) else { throw DriverError(\"the dwell field"))
    let typed = try #require(settings.range(of: "try Input.type(String(number), to: pid)"))
    #expect(focus.lowerBound < typed.lowerBound)
    let listFocus = try #require(settings.range(of: "guard OrbitMenus.focus(control) else { throw DriverError(\"the \\(setting.rawValue) field"))
    let listTyped = try #require(settings.range(of: "try Input.type(entry, to: pid)"))
    #expect(listFocus.lowerBound < listTyped.lowerBound)
  }

  @Test("Typing through the system needs a frontmost scratch window; Orbit's settings are only read")
  func slice2Safety() throws {
    let all = try Self.sources("orbit-acceptance")
    let driver = try #require(all.first { $0.name == "Slice2Driver.swift" }?.text)
    let guardIndex = try #require(driver.range(of: "guard let window = targets.windows[target], targets.isFront(window) else {"))
    let typeIndex = try #require(driver.range(of: "try Input.typeThroughSession(text, while: { targets.takesKeys(window, or: orbit.processIdentifier) })"))
    #expect(guardIndex.lowerBound < typeIndex.lowerBound)
    for (name, text) in all {
      #expect(!text.contains("defaults write"), "settings written in \(name)")
      let writes = text.components(separatedBy: "putBack(").count - 1
      #expect(writes == (name == "Slice3Settings.swift" ? 1 : 0) && !text.contains("CFPreferences"), "settings written in \(name)")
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
    #expect(session.contains("try Input.key(try key.keyCode, flags: modifiers.cgFlags, to: orbit.processIdentifier)"))
  }
}
