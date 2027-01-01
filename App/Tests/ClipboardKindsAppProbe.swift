import AppKit
import ClipCore
import ClipCoreTestSupport

/// Soltro reads a copy's data past `NSPasteboard`, and has to get the same types and bytes as from it. That goes for
/// the UTF-8 text too, which `NSPasteboard` makes from UTF-16 and rich text. When that way fails, a copy is neither
/// saved empty nor given up. Synthetic content, private pasteboards, own stores and defaults.
@main @MainActor
enum ClipboardKindsAppProbe {
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String) {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name) | \(seen)")
  }

  static let plain = PasteboardTypes.plainText, utf16 = "public.utf16-plain-text", external = "public.utf16-external-plain-text"

  /// `makesText`: the UTF-8 text isn't in the copy, so it has to be made.
  static func same(_ name: String, makesText: Bool = false, _ fill: (NSPasteboard) -> Void) {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.clearContents()
    fill(board)
    let read = LivePasteboardSnapshot(board).items, wanted = board.pasteboardItems ?? []
    var wrong: [String] = [], count = 0
    for (item, want) in zip(read, wanted) {
      if item.types != want.types.map(\.rawValue) { wrong.append("types") }
      for type in want.types {
        count += 1
        if item.data(forType: type.rawValue) != want.data(forType: type) { wrong.append(type.rawValue) }
      }
    }
    let hasText = !makesText || read.first?.data(forType: plain)?.isEmpty == false
    check(read.count == wanted.count && count > 0 && wrong.isEmpty && hasText, name, "\(read.count) items, \(count) types, different: \(wrong)")
  }

  static func put(_ board: NSPasteboard, _ type: String, _ data: Data) { board.setData(data, forType: .init(type)) }
  static func bytes(_ text: String, big: Bool = false) -> Data {
    Data(text.utf16.flatMap { big ? [UInt8($0 >> 8), UInt8($0 & 255)] : [UInt8($0 & 255), UInt8($0 >> 8)] })
  }

  static func kinds() {
    let picture = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { NSColor.red.setFill(); $0.fill(); return true }
    let files = ["/usr/bin/true", "/usr/bin/false"].map { URL(fileURLWithPath: $0) as NSURL }
    let rich = NSAttributedString(string: "synthetic é\nnext"), all = NSRange(location: 0, length: rich.length)
    same("a text") { $0.setString("synthetic é 漢 😀\r\nnext", forType: .string) }
    same("rich text with its plain text") { $0.writeObjects([rich]) }
    same("rich text alone", makesText: true) { put($0, PasteboardTypes.rtf, rich.rtf(from: all, documentAttributes: [:])!) }
    same("HTML alone") { put($0, PasteboardTypes.html, Data("<b>synthetic</b>".utf8)) }
    same("a TIFF picture") { put($0, PasteboardTypes.tiff, picture.tiffRepresentation!) }
    same("a PNG picture") {
      put($0, PasteboardTypes.png, NSBitmapImageRep(data: picture.tiffRepresentation!)!.representation(using: .png, properties: [:])!)
    }
    same("two files") { $0.writeObjects(files) }
    same("a web link") { $0.writeObjects([NSURL(string: "https://example.com/a")!]) }
    same("marks and a custom type") {
      $0.setString("synthetic", forType: .string)
      for type in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"] { put($0, type, Data()) }
      put($0, PasteboardTypes.source, Data("com.example.app".utf8)); put($0, "com.example.own", Data([0, 1, 255]))
    }
    same("two items") {
      let items = ["one", "two"].map { text in let item = NSPasteboardItem(); item.setString(text, forType: .string); return item }
      $0.writeObjects(items)
    }
    same("old names") {
      $0.declareTypes([.init("NSStringPboardType"), .init("my own type")], owner: nil)
      $0.setString("synthetic", forType: .init("NSStringPboardType")); put($0, "my own type", Data("x".utf8))
    }
    for (name, text) in [("line feeds", "a\nb\n"), ("returns", "a\rb\r"), ("both", "a\r\nb\r\n"), ("separators", "a\u{2028}b\u{2029}c"), ("wide letters", "é 漢 😀 e\u{301}")] {
      same("UTF-16 alone, \(name)", makesText: true) { put($0, utf16, bytes(text)) }
      same("external UTF-16, big end first, \(name)", makesText: true) { put($0, external, Data([0xFE, 0xFF]) + bytes(text, big: true)) }
      same("external UTF-16, little end first, \(name)", makesText: true) { put($0, external, Data([0xFF, 0xFE]) + bytes(text)) }
    }
  }

  // MARK: The reference fails

  static let works = PasteboardData.create
  enum Fault: String, CaseIterable {
    case none = "no reference can be made", other = "the reference is another clipboard’s"
    @MainActor func plant() {
      PasteboardData.create = { _ in
        guard self == .other else { return nil }
        var board: Pasteboard?
        PasteboardCreate(nil, &board)
        return board
      }
    }
  }
  static func mend() { PasteboardData.create = works }

  @MainActor final class Rig {
    let suite = "orbit-clipboard-kinds-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService
    var told = 0
    init() throws {
      defaults = UserDefaults(suiteName: suite)!
      store = try ClipStore(directory: makeTemporaryStoreDirectory("clipboard-kinds"))
      capture = CaptureService(store: store, captureCurrentOnStart: false, defaults: defaults, pasteboard: board)
      capture.onSaveFailed = { [weak self] _ in self?.told += 1 }
      capture.start()
    }
    func copy(_ text: String) { board.clearContents(); board.setString("synthetic " + text, forType: .string) }
    func look() async { capture.captureNow(); await settle() }
    func settle() async { await capture.drain(); try? await Task.sleep(for: .milliseconds(20)); await capture.drain() }
    var titles: [String] { ((try? store.page(.text, limit: 20).items) ?? []).map(\.title).sorted() }
    func end() { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  /// A copy that can't be read isn't saved empty and isn't given up: the next look reads the same copy.
  static func broken(_ fault: Fault) async throws {
    let rig = try Rig(), name = fault.rawValue
    fault.plant()
    rig.copy("kept"); await rig.look()
    check(rig.titles.isEmpty && rig.told == 0, "\(name): nothing is saved, and nobody is told yet", "\(rig.titles.count) clips, told \(rig.told)")
    mend()
    await rig.look()
    check(rig.titles == ["synthetic kept"], "\(name): the next look saves the same copy", "\(rig.titles.count) clips")
    // Its app adds a format, and that can't be read at first.
    fault.plant()
    put(rig.board, PasteboardTypes.html, Data("<b>synthetic kept</b>".utf8)); await rig.look()
    mend()
    await rig.look()
    let types = try rig.store.page(.text, limit: 5).items.first.map { try rig.store.summary($0.id).representationTypes } ?? []
    check(rig.titles.count == 1 && types.contains(PasteboardTypes.html), "\(name): a format that came late is saved too", "\(rig.titles.count) clips, \(types.count) types")
    rig.end()
  }

  /// It doesn't get better: the user is told once, and the copy still isn't given up.
  static func brokenForLong() async throws {
    let rig = try Rig()
    Fault.none.plant()
    rig.copy("late")
    for _ in 0..<3 { await rig.look() }
    let early = rig.told
    for _ in 0..<3 { await rig.look() }
    check(early == 0 && rig.told == 1 && rig.titles.isEmpty, "it fails again and again: told once, after three looks", "told \(early), then \(rig.told)")
    mend()
    try await Task.sleep(for: .milliseconds(1_200)) // the pause that a refused copy gets
    await rig.look()
    check(rig.titles == ["synthetic late"], "…and saved once it works", "\(rig.titles.count) clips")
    rig.end()
  }

  /// Soltro writes over a copy that couldn't be read: it is read first.
  static func brokenBeforeWrite() async throws {
    let rig = try Rig()
    guard case .stored(let clip) = try rig.store.ingest(
      RecordingSnapshot(changeCount: 5_000_000, [(PasteboardTypes.plainText, .text("synthetic older"))]), context: CaptureContext()) else { return check(false, "an older clip", "not stored") }
    Fault.none.plant()
    rig.copy("overwritten"); await rig.look()
    mend()
    _ = await withCheckedContinuation { done in
      Paster.copy(clip, plainText: false, store: rig.store, pasteboard: rig.board) { done.resume(returning: $0) }
    }
    await rig.settle()
    let isWritten = rig.board.data(forType: .init(PasteboardTypes.orbitItemID)) == Data(clip.rawValue.utf8)
    check(isWritten && rig.titles.contains("synthetic overwritten"), "a write by Soltro reads it first", "written \(isWritten), \(rig.titles.count) clips")
    rig.end()
  }

  /// A mark is seen in the types, which don't need the reference.
  static func brokenSecret() async throws {
    let rig = try Rig()
    Fault.none.plant()
    rig.copy("secret"); put(rig.board, PasteboardTypes.concealed, Data())
    for _ in 0..<6 { await rig.look() }
    mend()
    await rig.look()
    check(rig.titles.isEmpty && rig.told == 0, "a secret copy: not saved, and nobody is told that it failed", "\(rig.titles.count) clips, told \(rig.told)")
    rig.end()
  }

  static func brokenDrop() async throws {
    let rig = try Rig(), geometry = NotchGeometry(screenFrame: CGRect(x: -30_000, y: -30_000, width: 1_512, height: 982), menuBarHeight: 37, notchWidth: 200)
    rig.capture.stop()
    for fault in [Fault.none, .other, nil] {
      let drops = DropToNotchController(
        store: rig.store, dragChangeCount: { 1 }, dragAdvertisedTypes: { [PasteboardTypes.plainText] },
        screenForPoint: { _ in DropToNotchController.ScreenTarget(geometry: geometry, hasPhysicalNotch: true) },
        isMouseButtonDown: { true }, watchdogInterval: 0)
      var told = 0
      drops.onSaveFailed = { _ in told += 1 }
      rig.copy("dropped")
      if let fault { fault.plant() }
      let dropped = LivePasteboardSnapshot(rig.board)
      mend()
      _ = drops.handleDrop(snapshot: dropped)
      await drops.drainForQuit()
      try await Task.sleep(for: .milliseconds(20))
      let clips = rig.titles.count
      if let fault { check(clips == 0 && told == 1, "a drop, \(fault.rawValue): nothing is saved, and Soltro says so", "\(clips) clips, told \(told)") }
      else { check(clips == 1 && told == 0, "control: a drop that can be read", "\(clips) clips, told \(told)") }
      drops.stopForQuit()
    }
    rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    _ = works // a static is made at its first use, which must not be after a fault is planted
    do {
      // First, while nothing is set up yet.
      for fault in Fault.allCases { try await broken(fault) }
      try await brokenForLong()
      try await brokenBeforeWrite()
      try await brokenSecret()
      try await brokenDrop()
    } catch { print("STOPPED \(error)"); exit(2) }
    kinds()
    guard bad == 0 else { print("FAIL ClipboardKindsAppProbe: \(bad) of \(good + bad) checks"); exit(1) }
    print("PASS ClipboardKindsAppProbe: \(good) checks")
  }
}
