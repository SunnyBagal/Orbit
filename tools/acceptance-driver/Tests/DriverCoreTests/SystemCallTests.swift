import Foundation
import Testing

/// What the compiled driver asks of macOS, file by file. The compiler writes down every system function, class and method
/// a file uses, however the source words it. Only Outbox.swift may use one that isn't listed here, so only that file can
/// send a key, a click, a script, a clip or a launch. A new line in this list needs the question: can it send, write or open?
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
    kCGWindowBounds kCGWindowLayer kCGWindowNumber kCGWindowOwnerName kCGWindowOwnerPID mkdtemp NSDeviceRGBColorSpace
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
    contentRect contentsAtPath: createDirectoryAtURL:withIntermediateDirectories:attributes:error: defaultManager descriptorAtIndex:
    executablePath fileExistsAtPath: fileHandleWithStandardError frame frontmostApplication
    getShareableContentExcludingDesktopWindows:onScreenWindowsOnly:completionHandler: init
    initWithBitmapDataPlanes:pixelsWide:pixelsHigh:bitsPerSample:samplesPerPixel:hasAlpha:isPlanar:colorSpaceName:bytesPerRow:bitsPerPixel:
    initWithDesktopIndependentWindow: initWithFileDescriptor:closeOnDealloc: initWithURL: int32Value isEqual: isTerminated
    lastPathComponent lock mainBundle mainQueue mainRunLoop notificationCenter numberOfItems objectForInfoDictionaryKey: owningApplication
    pointPixelScale processID processIdentifier processInfo propertyListWithData:options:format:error: removeObserver:
    representationUsingType:properties: runningApplicationsWithBundleIdentifier: runningApplicationWithProcessIdentifier: runUntilDate:
    safeAreaInsets screens seekToOffset:error: setAttributes:ofItemAtPath:error: setColorSpaceName: setData:forType: setHeight:
    setShowsCursor: setString:forType: setWidth: sharedWorkspace stringByAppendingPathComponent: stringByStandardizingPath stringFromDate:
    stringValue systemStatusBar systemUptime thickness unlock URLForApplicationWithBundleIdentifier: visibleFrame
    windowNumberAtPoint:belowWindowWithWindowNumber: windows writeData:
    """)

  /// These change something, each in the one or two files that need it.
  static let inOneFile: [String: Set<String>] = [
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

  private static func words(_ text: String) -> Set<String> { Set(text.split(whereSeparator: \.isWhitespace).map(String.init)) }

  /// The memory and object upkeep the compiler adds, and Swift's own symbols, which are looked at by name below.
  private static func isRuntime(_ symbol: String) -> Bool {
    ["_$s", "_swift_", "__swift_", "___", "__Block_", "__NSConcrete", "__objc_empty", "_OBJC_CLASS_$__TtCs", "_OBJC_METACLASS_$__TtCs"].contains(where: symbol.hasPrefix)
      || (symbol.hasPrefix("_objc_") && !symbol.hasPrefix("_objc_msgSend")) || ["_memcpy", "_memset", "_memmove", "_bzero", "_malloc", "_free"].contains(symbol)
  }

  static func mayUse(_ symbol: String, in file: String) -> Bool {
    if let files = inOneFile[symbol] { return files.contains(file) }
    if isRuntime(symbol) { return true }
    for (start, list) in [("_OBJC_CLASS_$_", classes), ("_objc_msgSend$", methods)] where symbol.hasPrefix(start) { return list.contains(String(symbol.dropFirst(start.count))) }
    return functions.contains(String(symbol.dropFirst()).replacingOccurrences(of: "$DARWIN_EXTSN", with: ""))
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
      let found = arch.map { $0.appendingPathComponent((name as NSString).deletingPathExtension + ".o") }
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
    for target in ["DriverCore", "orbit-acceptance"] {
      for (source, object) in try Self.objects(target) where source != "Outbox.swift" {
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

  @Test("Two values can be set from anywhere: the run's Outbox and Ctrl-C. A new one has to be looked at here")
  func noSwitches() throws {
    var found: Set<String> = []
    for target in ["DriverCore", "orbit-acceptance"] {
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
