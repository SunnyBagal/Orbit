import AppKit
import ClipCore
import ClipCoreTestSupport

/// Someone copies and changes apps before the next poll. The copy belongs to the app it was made in:
/// never saved from an ignored app, always from any other. Synthetic text, private pasteboards, own stores.
@main @MainActor
enum CopySwitchAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  nonisolated static let secret = "org.example.secrets", editor = "org.example.editor", browser = "org.example.browser"

  final class Front: NSRunningApplication, @unchecked Sendable {
    nonisolated(unsafe) static var now = Front(editor)
    let bundle: String
    init(_ bundle: String) { self.bundle = bundle }
    override var bundleIdentifier: String? { bundle }
  }
  static func swapFrontmost() throws {
    guard let old = class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.frontmostApplication))
    else { throw Failure(what: "swizzle") }
    let block: @convention(block) (AnyObject) -> NSRunningApplication? = { _ in Front.now }
    method_setImplementation(old, imp_implementationWithBlock(block))
  }

  @MainActor final class Rig {
    let suite = "orbit-switch-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService
    init(in app: String, _ edit: @Sendable (inout Settings) -> Void = { $0.ignoredApps = [secret] }) throws {
      defaults = UserDefaults(suiteName: suite)!
      store = try ClipStore(directory: makeTemporaryStoreDirectory("switch"))
      try store.update(settings: edit)
      Front.now = Front(app)
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
      capture.start()
    }
    func copy(_ text: String) { board.clearContents(); board.setString(text, forType: .string) }
    /// `told: false`: the app in front has changed, but its notification isn't here yet.
    func go(to app: String, told: Bool = true) {
      Front.now = Front(app)
      if told { tell() }
    }
    func tell() {
      NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didActivateApplicationNotification,
        object: NSWorkspace.shared, userInfo: [NSWorkspace.applicationUserInfoKey: Front.now])
    }
    func look() async {
      capture.captureNow(); await capture.drain()
      try? await Task.sleep(for: .milliseconds(20)); await capture.drain()
    }
    var clips: [ItemSummary] { (try? store.page(.text, limit: 50).items) ?? [] }
    func end() { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  /// The main thread does nothing else for longer than the slowest poll.
  static func beBusy() { Thread.sleep(forTimeInterval: 2.6) }

  static func run() async throws {
    var rig = try Rig(in: secret)
    rig.copy("synthetic a"); await rig.look()
    check(rig.clips.isEmpty, "control: copied in an ignored app: not saved", "\(rig.clips.count) saved")
    rig.copy("synthetic b"); rig.go(to: editor); await rig.look()
    check(rig.clips.isEmpty, "copied in an ignored app, then another app: not saved", "\(rig.clips.count) saved")
    rig.go(to: secret); await rig.look()
    rig.copy("synthetic c"); rig.go(to: editor); rig.go(to: browser); await rig.look()
    check(rig.clips.isEmpty, "copied in an ignored app, then two apps: not saved", "\(rig.clips.count) saved")
    rig.go(to: secret); await rig.look()
    rig.copy("synthetic d"); rig.go(to: editor, told: false); await rig.look()
    check(rig.clips.isEmpty, "in doubt, because Orbit hasn’t heard of the change yet: not saved", "\(rig.clips.count) saved")
    rig.tell(); await rig.look()
    check(rig.clips.isEmpty, "…nor once it has", "\(rig.clips.count) saved")
    rig.copy("synthetic e"); await rig.look()
    check(rig.clips.map(\.title) == ["synthetic e"], "copied in the app after that: saved", "\(rig.clips.count) saved")
    rig.end()

    rig = try Rig(in: editor)
    rig.copy("synthetic f"); rig.go(to: secret); await rig.look()
    check(rig.clips.map(\.title) == ["synthetic f"], "copied in an ordinary app, then an ignored app: saved", "\(rig.clips.count) saved")
    check(rig.clips.first?.sourceApp == editor, "…as a copy from the ordinary app")
    rig.copy("synthetic g"); await rig.look()
    check(rig.clips.count == 1, "copied in the ignored app after that: not saved", "\(rig.clips.count) saved")
    rig.end()

    rig = try Rig(in: editor)
    rig.copy("synthetic h"); rig.go(to: browser); await rig.look()
    check(rig.clips.first?.sourceApp == editor, "copied, then another ordinary app: the clip names the app it came from",
          rig.clips.first?.sourceApp ?? "none")
    rig.end()

    // Orbit was busy across the change: it can't say in which of the two apps the copy was made.
    rig = try Rig(in: editor)
    await rig.look()
    beBusy()
    rig.copy("synthetic i"); rig.go(to: secret); await rig.look()
    check(rig.clips.isEmpty, "in doubt, because Orbit was busy across the change: not saved", "\(rig.clips.count) saved")
    rig.end()

    rig = try Rig(in: browser) { $0.ignoreAllAppsExceptListed = true; $0.ignoredApps = [editor] }
    rig.copy("synthetic j"); rig.go(to: editor); await rig.look()
    check(rig.clips.isEmpty, "only listed apps are saved: copied elsewhere, then a listed app: not saved", "\(rig.clips.count) saved")
    rig.copy("synthetic k"); rig.go(to: browser); await rig.look()
    check(rig.clips.count == 1, "…copied in the listed app, then elsewhere: saved", "\(rig.clips.count) saved")
    rig.end()

    rig = try Rig(in: editor)
    let runs = 2000, start = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<runs { rig.tell() }
    let each = Double(DispatchTime.now().uptimeNanoseconds - start) / 1000 / Double(runs)
    print("info a change of apps with nothing copied costs \(String(format: "%.1f", each)) µs, the post included")
    rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try swapFrontmost(); try await run() } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
