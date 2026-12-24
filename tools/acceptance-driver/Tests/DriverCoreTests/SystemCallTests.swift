import Foundation
import Testing

/// The Swift runtime's own reader of the names it makes.
@_silgen_name("swift_demangle")
private func demangle(_ name: UnsafePointer<CChar>, _ length: UInt, _ buffer: UnsafeMutablePointer<CChar>?, _ size: UnsafeMutablePointer<UInt>?,
                      _ flags: UInt32) -> UnsafeMutablePointer<CChar>?

/// What the compiled driver asks of macOS, file by file. The compiler writes down every system function, class and method
/// a file uses, however the source words it: C functions, Objective-C classes and methods, and what Swift's own libraries add
/// to them. Only Outbox.swift may use one that isn't listed here, so only that file can send a key, a click, a script, a clip
/// or a launch. A new line in this list needs the question: can it send, write or open?
/// It covers every target in Package.swift and every file in it. It can't see what a text says (`ScratchScript`, `run.sh`):
/// those are fixed word for word in `ScratchWindowTests` and `scripts/test_started_programs.py`.
@Suite("The driver's system calls")
struct SystemCallTests {
  /// They read, compare, measure, wait, or make a value that goes nowhere by itself.
  static let functions = words("""
    arc4random_buf AXIsProcessTrusted AXUIElementCopyAttributeValue AXUIElementCopyAttributeValues AXUIElementCopyElementAtPosition
    AXUIElementCreateApplication AXUIElementCreateSystemWide AXUIElementGetAttributeValueCount AXUIElementGetPid
    AXUIElementIsAttributeSettable AXUIElementSetMessagingTimeout
    AXValueGetValue CFEqual CFMachPortCreateRunLoopSource CFMachPortInvalidate cfmakeraw CFRunLoopAddSource CFRunLoopGetMain CGBitmapContextCreate CGColorSpaceCreateWithName CGEventCreate
    CGEventGetFlags CGEventGetIntegerValueField CGEventGetLocation CGEventSourceSecondsSinceLastEventType CGEventTapEnable
    CGEventTapIsEnabled CGImageGetHeight CGImageGetWidth CGPreflightListenEventAccess CGPreflightPostEventAccess
    CGPreflightScreenCaptureAccess CGRectContainsPoint CGRectEqualToRect CGRectGetHeight CGRectGetMaxX CGRectGetMaxY CGRectGetMidX
    CGRectGetMidY CGRectGetMinX CGRectGetMinY CGRectGetWidth CGRectInset CGRectIntegral CGRectIntersection CGRectIsNull CGRectOffset
    CGWindowLevelForKey CGWindowListCopyWindowInfo close exit fstat geteuid getpwuid getuid kCFRunLoopCommonModes kCGColorSpaceSRGB
    kCGWindowBounds kCGWindowLayer kCGWindowNumber kCGWindowOwnerName kCGWindowOwnerPID NSDeviceRGBColorSpace
    NSFilePosixPermissions NSPasteboardTypePNG NSPasteboardTypeRTF NSPasteboardTypeString NSTemporaryDirectory
    NSWorkspaceDidActivateApplicationNotification poll pow proc_listallpids proc_pidfdinfo proc_pidinfo proc_pidpath read realpath
    sqlite3_bind_double sqlite3_bind_text sqlite3_busy_timeout sqlite3_close sqlite3_column_double sqlite3_column_int64 sqlite3_column_text
    sqlite3_finalize sqlite3_open_v2 sqlite3_prepare_v2 sqlite3_step tcgetattr tcsetattr
    """)
  static let classes = words("""
    NSArray NSBitmapImageRep NSBundle NSDictionary NSFileHandle NSFileManager NSISO8601DateFormatter NSLock NSNumber NSOperationQueue
    NSPasteboardItem NSProcessInfo NSPropertyListSerialization NSRunLoop NSRunningApplication NSScreen NSStatusBar NSWindow NSWorkspace
    SCContentFilter SCShareableContent SCStreamConfiguration SCWindow
    """)
  static let methods = words("""
    addObserverForName:object:queue:usingBlock: bitmapData booleanValue boolValue bundleIdentifier bundleURL closeAndReturnError:
    contentRect contentsAtPath: defaultManager descriptorAtIndex:
    executablePath fileExistsAtPath: frame frontmostApplication
    getShareableContentExcludingDesktopWindows:onScreenWindowsOnly:completionHandler: init
    initWithBitmapDataPlanes:pixelsWide:pixelsHigh:bitsPerSample:samplesPerPixel:hasAlpha:isPlanar:colorSpaceName:bytesPerRow:bitsPerPixel:
    initWithDesktopIndependentWindow: initWithURL: int32Value isEqual: isTerminated
    lastPathComponent lock mainBundle mainQueue mainRunLoop notificationCenter numberOfItems objectForInfoDictionaryKey: owningApplication
    pointPixelScale processID processIdentifier processInfo propertyListWithData:options:format:error: removeObserver:
    representationUsingType:properties: runningApplicationsWithBundleIdentifier: runningApplicationWithProcessIdentifier: runUntilDate:
    safeAreaInsets screens setColorSpaceName: setData:forType: setHeight:
    setShowsCursor: setString:forType: setWidth: sharedWorkspace stringByAppendingPathComponent: stringByStandardizingPath stringFromDate:
    stringValue systemStatusBar systemUptime thickness unlock URLForApplicationWithBundleIdentifier: visibleFrame
    windowNumberAtPoint:belowWindowWithWindowNumber: windows
    """)

  /// These change something, each in the one or two files that need it.
  static let inOneFile: [String: Set<String>] = [
    "_mkdtemp": ["ScratchFile.swift"],  // the run's own folder
    "_objc_msgSend$createDirectoryAtURL:withIntermediateDirectories:attributes:error:": ["ResultFiles.swift"],
    "_objc_msgSend$setAttributes:ofItemAtPath:error:": ["ResultFiles.swift"],
    "_objc_msgSend$fileHandleWithStandardError": ["main.swift"],
    "_objc_msgSend$writeData:": ["main.swift"],  // messages to the terminal
    "_objc_msgSend$initWithFileDescriptor:closeOnDealloc:": ["TerminalCounter.swift"],
    "_objc_msgSend$seekToOffset:error:": ["Targets.swift"],  // the byte counter
    "_CFPreferencesAppSynchronize": ["CopyPreferences.swift"],  // the one place that knows whose settings are read and written
    "_CFPreferencesCopyAppValue": ["CopyPreferences.swift"],
    "_CFPreferencesSetAppValue": ["CopyPreferences.swift"],
    "_CGEventTapCreate": ["Session.swift"],  // the paste guard
    "_OBJC_CLASS_$_SCScreenshotManager": ["OrbitPixels.swift"],
    "_objc_msgSend$captureImageWithFilter:configuration:completionHandler:": ["OrbitPixels.swift"],
    "_objc_msgSend$removeItemAtPath:error:": ["ScratchFile.swift"],
    "_objc_msgSend$removeItemAtURL:error:": ["Targets.swift"],  // the stop file in the scratch folder
    "_signal": ["Events.swift"],
  ]

  /// What Swift's own libraries add, by module: they read, compare or make a value.
  static let swift = words("""
    AppKit.NSScreen.auxiliaryTopLeftArea.getter AppKit.NSScreen.auxiliaryTopRightArea.getter CoreFoundation._CFObject.==
    CoreFoundation._CFObject.hash CoreFoundation._CFObject.hashValue.getter CoreGraphics.CGContextRef.draw
    CoreGraphics.CGRect.init CryptoKit.HashFunction.hash Darwin._convertDarwinBooleanToBool Darwin.errno.getter
    Darwin.S_IFMT.getter Darwin.S_IFREG.getter Foundation.__DataStorage._bytes.getter Foundation.__DataStorage._deallocator.getter
    Foundation.__DataStorage._length.getter Foundation.__DataStorage._offset.getter Foundation._convertNSErrorToError
    Foundation.Array._unconditionallyBridgeFromObjectiveC Foundation.CharacterSet.whitespaces.getter
    Foundation.Data._bridgeToObjectiveC Foundation.Data._Representation.init Foundation.Data._unconditionallyBridgeFromObjectiveC
    Foundation.Data.== Foundation.Data.init Foundation.Date. Foundation.Date._bridgeToObjectiveC
    Foundation.Date.addingTimeInterval Foundation.Date.init Foundation.Date.timeIntervalSince1970.getter
    Foundation.Dictionary._bridgeToObjectiveC Foundation.JSONDecoder.__allocating_init Foundation.JSONDecoder.decode
    Foundation.JSONEncoder.__allocating_init Foundation.JSONEncoder.encode
    Foundation.JSONEncoder.OutputFormatting.prettyPrinted.getter Foundation.JSONEncoder.outputFormatting.setter
    Foundation.JSONEncoder.OutputFormatting.sortedKeys.getter
    Foundation.JSONEncoder.OutputFormatting.withoutEscapingSlashes.getter
    Foundation.Notification._unconditionallyBridgeFromObjectiveC Foundation.String._bridgeToObjectiveC
    Foundation.String._unconditionallyBridgeFromObjectiveC Foundation.String.Encoding.utf8.getter Foundation.String.init
    Foundation.StringProtocol.contains Foundation.StringProtocol.padding Foundation.StringProtocol.replacingOccurrences
    Foundation.StringProtocol.trimmingCharacters Foundation.URL._bridgeToObjectiveC
    Foundation.URL._unconditionallyBridgeFromObjectiveC Foundation.URL.absoluteString.getter Foundation.URL.appendingPathComponent
    Foundation.URL.host Foundation.URL.init Foundation.URL.isFileURL.getter Foundation.URL.lastPathComponent.getter
    Foundation.URL.path Foundation.URL.path.getter Foundation.UUID.== Foundation.UUID.init Foundation.UUID.uuidString.getter
    ObjectiveC.NSObject.==
    """)

  /// Swift's own ways to write a file, each in the files that need it: results, the scratch documents and the byte counter.
  static let swiftInOneFile: [String: Set<String>] = [
    "Foundation.Data.write": ["ResultFiles.swift", "Targets.swift"],
    "Foundation.StringProtocol.write": ["Targets.swift"],
    "Foundation.NSFileHandle.write": ["Targets.swift", "TerminalCounter.swift"],
    "Foundation.String.init(contentsOf:)": ["Targets.swift"],  // reads the byte counter; an address could also be a web page
    "Darwin.open": ["TerminalCounter.swift"],
    "Darwin.openat": ["TerminalCounter.swift"],
  ]

  private static func words(_ text: String) -> Set<String> { Set(text.split(whereSeparator: \.isWhitespace).map(String.init)) }

  /// The memory and object upkeep the compiler adds. Swift's symbols (`_$s`) are looked at by module below.
  private static func isRuntime(_ symbol: String) -> Bool {
    ["_swift_", "__swift_", "___", "__Block_", "__NSConcrete", "__objc_empty", "_OBJC_CLASS_$__TtCs", "_OBJC_METACLASS_$__TtCs"].contains(where: symbol.hasPrefix)
      || (symbol.hasPrefix("_objc_") && !symbol.hasPrefix("_objc_msgSend")) || ["_memcpy", "_memset", "_memmove", "_bzero", "_malloc", "_free"].contains(symbol)
  }

  static func mayUse(_ symbol: String, in file: String) -> Bool {
    if let files = inOneFile[symbol] { return files.contains(file) }
    if isRuntime(symbol) { return true }
    if symbol.hasPrefix("_$s") { return mayUseSwift(symbol, in: file) }
    for (start, list) in [("_OBJC_CLASS_$_", classes), ("_objc_msgSend$", methods)] where symbol.hasPrefix(start) { return list.contains(String(symbol.dropFirst(start.count))) }
    return functions.contains(String(symbol.dropFirst()).replacingOccurrences(of: "$DARWIN_EXTSN", with: ""))
  }

  /// Swift's plain names say which library a function comes from. The standard library alone can do nothing but print, and the
  /// driver's own code is read file by file. Descriptions of types (metadata and the like) do nothing by themselves.
  private static func mayUseSwift(_ symbol: String, in file: String) -> Bool {
    guard let name = plainName(symbol) else { return false }
    if ["metadata", "witness", "conformance", "descriptor for", "associated type", "default argument", "reflection"].contains(where: name.contains) { return true }
    guard let (module, what) = function(name) else { return false }
    if module == "Swift" || module == "AcceptanceChecks" || targets.contains(where: { $0.replacingOccurrences(of: "-", with: "_") == module }) { return true }
    return swift.contains(what) || swiftInOneFile[what]?.contains(file) == true
  }

  /// `static (extension in Foundation):Swift.String.write(to: …)` → ("Foundation", "Foundation.String.write").
  static func function(_ name: String) -> (module: String, what: String)? {
    var rest = Substring(name)
    for word in ["direct field offset for ", "enum case for ", "dispatch thunk of ", "static ", "class "] where rest.hasPrefix(word) { rest = rest.dropFirst(word.count) }
    var module: Substring?
    if rest.hasPrefix("(extension in ") {
      guard let end = rest.firstIndex(of: ")") else { return nil }
      module = rest[..<end].dropFirst("(extension in ".count)
      rest = rest[end...].dropFirst(2)
    }
    guard let dot = rest.firstIndex(of: ".") else { return nil }
    let found = String(module ?? rest[..<dot])
    let path = rest[dot...].prefix { !"(< ".contains($0) }
    // Making a value from an address opens it, so that is another function than making it from what is at hand.
    return (found, found + path + (path.hasSuffix(".init") && rest.contains("contentsOf: ") ? "(contentsOf:)" : ""))
  }

  private static func plainName(_ symbol: String) -> String? {
    guard let text = demangle(String(symbol.dropFirst()), UInt(symbol.utf8.count - 1), nil, nil, 0) else { return nil }
    defer { free(text) }
    return String(cString: text)
  }

  // MARK: What there is to read

  /// Every target of the package but the tests, from Package.swift.
  static let targets: [String] = {
    let text = (try? String(contentsOf: PrivacyTests.package.appendingPathComponent("Package.swift"), encoding: .utf8)) ?? ""
    return text.matches(of: /\.(\w*[tT]arget|macro|plugin|systemLibrary)\(\s*name:\s*"([^"]+)"/).filter { $0.1 != "testTarget" }.map { String($0.2) }
  }()

  @Test("m1, m2: Package.swift builds two targets from two folders of plain Swift, and nothing beside them")
  func package() throws {
    let text = try String(contentsOf: PrivacyTests.package.appendingPathComponent("Package.swift"), encoding: .utf8)
      .components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
    // A new target is read like the others. It has to be looked at here, too: what it is made of and what it is for.
    #expect(Self.targets == ["DriverCore", "orbit-acceptance"])
    #expect(try FileManager.default.contentsOfDirectory(atPath: PrivacyTests.package.appendingPathComponent("Sources").path).filter { $0 != ".DS_Store" }.sorted() == Self.targets)
    // One package from outside, whose checks have rules of their own, and no settings that could bring in other code.
    #expect(text.components(separatedBy: ".package(").count == 2 && text.contains(".package(path: \"../../AcceptanceTests\")"))
    #expect(text.components(separatedBy: "path:").count == 2)
    for other in ["Settings", "plugins:", "binaryTarget", "systemLibrary", "sources:", "exclude:", "resources:", "macro", "append", "+="] { #expect(!text.contains(other), "\(other)") }
    for target in Self.targets { #expect(try PrivacyTests.sources(target).count > 10, "\(target)") }
  }

  // MARK: Reading the compiled files

  private final class Here {}

  /// Each source file's newest object file, beside the tests that were just built. Both of SwiftPM's build systems.
  private static func objects(_ target: String) throws -> [(source: String, object: URL)] {
    var products = Bundle(for: Here.self).bundleURL
    while products.pathExtension == "xctest" || products.path.contains(".xctest/") { products.deleteLastPathComponent() }
    let made = products.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Intermediates.noindex/acceptance-driver.build")
      .appendingPathComponent(products.lastPathComponent)
    let folders = (try? FileManager.default.contentsOfDirectory(at: made, includingPropertiesForKeys: nil)) ?? []
    let arch = folders.filter { $0.lastPathComponent.hasPrefix(target + "-") }.map { $0.appendingPathComponent("Objects-normal") }
      .flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
    func date(_ file: URL) -> Date? { try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date }
    return try PrivacyTests.sources(target).map { name, _ in
      let found = arch.map { $0.appendingPathComponent(((name as NSString).lastPathComponent as NSString).deletingPathExtension + ".o") }
        + [products.appendingPathComponent("\(target.replacingOccurrences(of: "-", with: "_")).build/\(name).o")]
      let newest = found.compactMap { file in date(file).map { (file, $0) } }.max { $0.1 < $1.1 }
      return (name, try #require(newest?.0, "no compiled \(name) found"))
    }
  }

  private static func symbols(_ object: URL, _ options: [String]) throws -> [String] {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/nm")
    process.arguments = options + [object.path]
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    return text.split(separator: "\n").compactMap { $0.split(separator: " ").last.map(String.init) }
  }

  @Test("No file but Outbox.swift uses anything of macOS that isn't on the list, in any wording")
  func onlyOutbox() throws {
    for target in Self.targets {
      for (source, object) in try Self.objects(target) where (target, source) != ("DriverCore", "Outbox.swift") {
        let used = try Self.symbols(object, ["-u"])
        #expect(!used.isEmpty, "\(source) was not read")
        #expect(used.filter { !Self.mayUse($0, in: source) } == [], "\(source)")
        // The sender itself is Outbox.swift's own; nobody else makes one or calls it.
        #expect(used.filter { $0.contains("LiveWire") } == [], "\(source)")
      }
    }
  }

  @Test("The list would notice: Outbox.swift itself uses each known way out, and none of them is allowed elsewhere")
  func listWorks() throws {
    let outbox = try #require(try Self.objects("DriverCore").first { $0.source == "Outbox.swift" }?.object)
    let used = Set(try Self.symbols(outbox, ["-u"]))
    for way in ["_CGEventPost", "_CGEventPostToPid", "_AXUIElementPerformAction", "_AXUIElementSetAttributeValue", "_OBJC_CLASS_$_NSAppleScript",
                "_OBJC_CLASS_$_NSPasteboard", "_objc_msgSend$clearContents", "_objc_msgSend$writeObjects:",
                "_objc_msgSend$openApplicationAtURL:configuration:completionHandler:"] {
      #expect(used.contains(way) && !Self.mayUse(way, in: "Targets.swift"), "\(way)")
    }
    for other in ["_dlsym", "_NSClassFromString", "_NSSelectorFromString", "_objc_msgSend", "_system", "_posix_spawn", "_OBJC_CLASS_$_NSTask",
                  "_CGWarpMouseCursorPosition", "_CGEventTapPostEvent", "_AESendMessage", "_objc_msgSend$performSelector:"] {
      #expect(!Self.mayUse(other, in: "Session.swift"), "\(other)")
    }
  }

  @Test("m3: Swift's own ways to write a file or to read an address are known by name, and only where they are needed")
  func swiftWays() throws {
    let write = "Foundation.Data.write(to: Foundation.URL, options: __C.NSDataWritingOptions) throws -> ()"
    #expect(try #require(Self.function(write)) == ("Foundation", "Foundation.Data.write"))
    #expect(try #require(Self.function("static (extension in Foundation):Swift.String.init(contentsOf: Foundation.URL) -> Swift.String")) == ("Foundation", "Foundation.String.init(contentsOf:)"))
    let ways = ["_$s10Foundation4DataV5write2to7optionsyAA3URLV_So20NSDataWritingOptionsVtKF", "_$sSy10FoundationE5write2to10atomically8encodingyAA3URLV_SbSSAAE8EncodingVtKF"]
    for way in ways {
      #expect(Self.mayUse(way, in: "Targets.swift"), "\(way)")
      #expect(!Self.mayUse(way, in: "Session.swift") && !Self.mayUse(way, in: "More/Targets.swift"), "\(way)")
    }
    // What nobody has listed is refused, whatever library it is from.
    for other in ["_$s10Foundation4DataV10contentsOf7optionsAcA3URLV_So20NSDataReadingOptionsVtKcfC", "_$s6System14FileDescriptorV", "_$s10Foundation"] {
      #expect(!Self.mayUse(other, in: "Targets.swift"), "\(other)")
    }
  }

  @Test("Two values can be set from anywhere: the run's Outbox and Ctrl-C. A new one has to be looked at here")
  func noSwitches() throws {
    var found: Set<String> = []
    for target in Self.targets {
      for (_, object) in try Self.objects(target) { found.formUnion(try Self.symbols(object, ["-U"]).compactMap(Self.settable)) }
    }
    #expect(found == ["Input.outbox", "stopRequested"])
  }

  /// The static variable whose setter `symbol` is (`…vsZ`), or the variable outside any type that it is (`…vp`), by the
  /// names in Swift's mangling: module, types (C, V, O after each), variable.
  private static func settable(_ symbol: String) -> String? {
    let isStatic = symbol.hasSuffix("vsZ")
    guard symbol.hasPrefix("_$s"), isStatic || symbol.hasSuffix("vp") else { return nil }
    var rest = symbol.dropFirst(3), names: [String] = [], inType = false
    while true {
      let digits = rest.prefix { $0.isNumber }
      guard let length = Int(digits), length > 0, rest.count > digits.count + length else { break }
      names.append(String(rest.dropFirst(digits.count).prefix(length)))
      rest = rest.dropFirst(digits.count + length)
      if names.count == 1 { continue }
      guard let kind = rest.first, "CVO".contains(kind) else { break }
      inType = true
      rest = rest.dropFirst()
    }
    return isStatic || !inType ? names.dropFirst().joined(separator: ".") : nil
  }
}
