import AppKit
import ClipCore
import ClipCoreTestSupport

/// Ignore Next Copy is meant for what the person copies next, often a password. A new text that Orbit
/// writes itself, such as several clips joined, must not use it up: it is saved as usual, and the switch
/// stays on for the copy after it. Synthetic text, private pasteboards, own stores and defaults.
@main @MainActor
enum IgnoreNextOwnTextAppProbe {
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(ok || seen.isEmpty ? "" : " | " + seen)")
  }

  @MainActor final class Rig {
    let suite = "orbit-own-text-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService
    init() throws {
      defaults = UserDefaults(suiteName: suite)!
      store = try ClipStore(directory: makeTemporaryStoreDirectory("own-text"))
      capture = CaptureService(store: store, captureCurrentOnStart: false, defaults: defaults, pasteboard: board)
      capture.start()
    }
    /// As another app copies.
    func copy(_ text: String) { board.clearContents(); board.setString(text, forType: .string) }
    /// As Orbit copies a text that is new to the history.
    func write(_ text: String) -> Bool { Paster.textCopy(to: board)(text) == .copied }
    func look() async {
      capture.captureNow(); await capture.drain()
      try? await Task.sleep(for: .milliseconds(20)); await capture.drain()
    }
    var titles: [String] { ((try? store.page(.text, limit: 50).items) ?? []).map(\.title).sorted() }
    var isArmed: Bool { store.settings.ignoreNextCopy }
    func end() { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  static func run() async throws {
    var rig = try Rig()
    try rig.store.update { $0.ignoreNextCopy = true }
    check(rig.write("synthetic joined"), "control: Orbit writes a new text")
    await rig.look()
    check(rig.titles == ["synthetic joined"], "Orbit's own new text is saved while Ignore Next Copy is on", "\(rig.titles.count) saved")
    check(rig.isArmed, "…and doesn't use it up")
    rig.copy("synthetic password"); await rig.look()
    check(!rig.titles.contains("synthetic password"), "the copy after it is ignored")
    check(!rig.isArmed, "…and that one uses it up")
    rig.copy("synthetic later"); await rig.look()
    check(rig.titles == ["synthetic joined", "synthetic later"], "control: the next one is saved", "\(rig.titles.count) saved")
    rig.end()

    // Both wait in line to be saved.
    rig = try Rig()
    try rig.store.update { $0.ignoreNextCopy = true }
    let hold = DispatchSemaphore(value: 0)
    rig.capture.workQueue.async { hold.wait() }
    _ = rig.write("synthetic joined"); rig.capture.captureNow()
    // Read right away, before the copy behind it is on the clipboard.
    try await Task.sleep(for: .milliseconds(100))
    rig.copy("synthetic password"); rig.capture.captureNow()
    hold.signal()
    await rig.look()
    check(rig.titles == ["synthetic joined"] && !rig.isArmed, "the same while the store is busy", "\(rig.titles.count) saved, armed \(rig.isArmed)")
    rig.end()

    rig = try Rig()
    try rig.store.update { $0.paused = true; $0.ignoreNextCopy = true }
    _ = rig.write("synthetic joined"); await rig.look()
    check(rig.titles.isEmpty && rig.isArmed, "while paused Orbit's own new text isn't saved")
    rig.end()

    rig = try Rig()
    try rig.store.update { $0.regexRules = ["joined"]; $0.ignoreNextCopy = true }
    _ = rig.write("synthetic joined"); await rig.look()
    check(rig.titles.isEmpty && rig.isArmed, "…nor when a rule skips it")
    rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try await run() } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
