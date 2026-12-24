import AppKit
import ClipCore
import ClipCoreTestSupport

/// Someone copies and then presses Pause, Resume or Ignore Next Copy before the next poll, or while the
/// copy is still being saved. The copy is judged by what was set when it was made.
/// Synthetic text, private pasteboards, own stores and defaults.
@main @MainActor
enum CopyPauseAppProbe {
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }

  final class Token: PauseTimerToken { func cancel() {} }
  final class Clock { var now = Date(); var fire: (() -> Void)? }

  @MainActor final class Rig {
    let suite = "orbit-pause-" + UUID().uuidString, defaults: UserDefaults, clock = Clock()
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService, controls: CapturePauseController
    init() throws {
      defaults = UserDefaults(suiteName: suite)!
      store = try ClipStore(directory: makeTemporaryStoreDirectory("pause"))
      controls = CapturePauseController(store: store, defaults: defaults, now: { [clock] in clock.now },
                                        scheduleTimer: { [clock] _, fire in clock.fire = fire; return Token() })
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
      capture.start()
    }
    func copy(_ text: String) { board.clearContents(); board.setString("synthetic " + text, forType: .string) }
    func look() async {
      capture.captureNow(); await capture.drain()
      try? await Task.sleep(for: .milliseconds(20)); await capture.drain()
    }
    /// Keeps the save queue busy, as an index rewrite or a slow disk does.
    func hold() -> DispatchSemaphore {
      let hold = DispatchSemaphore(value: 0)
      capture.workQueue.async { hold.wait() }
      return hold
    }
    var titles: [String] { ((try? store.page(.text, limit: 50).items) ?? []).map { $0.title.replacingOccurrences(of: "synthetic ", with: "") }.sorted() }
    func end() { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  /// `busy`: the copy was seen already, but waits to be saved when the switch is pressed.
  static func cases(busy: Bool) async throws {
    let when = busy ? "while the copy waits to be saved" : "before the poll"
    func press(_ rig: Rig, _ action: () -> Void) {
      let hold = busy ? rig.hold() : nil
      if busy { rig.capture.captureNow() }
      action()
      hold?.signal()
    }
    var rig = try Rig()
    rig.copy("wanted"); press(rig) { rig.controls.toggleIgnoreNextCopy() }
    await rig.look()
    check(rig.titles == ["wanted"], "Ignore Next Copy \(when): the copy before it is saved", "\(rig.titles)")
    check(rig.controls.isIgnoringNextCopy, "…and the next one is still to be ignored")
    rig.copy("unwanted"); await rig.look()
    check(rig.titles == ["wanted"], "…and is", "\(rig.titles)")
    rig.copy("after"); await rig.look()
    check(rig.titles == ["after", "wanted"], "…and only that one", "\(rig.titles)")
    rig.end()

    rig = try Rig()
    rig.controls.setIgnoreNextCopy(true)
    rig.copy("unwanted"); press(rig) { rig.controls.toggleIgnoreNextCopy() }
    await rig.look()
    check(rig.titles.isEmpty, "Ignore Next Copy turned off \(when): the copy before it isn’t saved", "\(rig.titles)")
    check(!rig.controls.isIgnoringNextCopy, "…and it is off")
    rig.copy("wanted"); await rig.look()
    check(rig.titles == ["wanted"], "…so the next copy is saved", "\(rig.titles)")
    rig.end()

    rig = try Rig()
    rig.copy("wanted"); press(rig) { rig.controls.pause(.untilResumed) }
    await rig.look()
    check(rig.titles == ["wanted"], "Pause \(when): the copy before it is saved", "\(rig.titles)")
    rig.copy("unwanted"); press(rig) { rig.controls.resume() }
    await rig.look()
    check(rig.titles == ["wanted"], "Resume \(when): the copy made while paused isn’t saved", "\(rig.titles)")
    rig.copy("after"); await rig.look()
    check(rig.titles == ["after", "wanted"], "…and the next one is", "\(rig.titles)")
    rig.end()

    rig = try Rig()
    rig.controls.pause(.fifteenMinutes)
    rig.copy("unwanted")
    press(rig) { rig.clock.now += 16 * 60; rig.clock.fire?() }
    await rig.look()
    check(!rig.controls.isPaused && rig.titles.isEmpty, "a timed pause ends \(when): the copy isn’t saved", "\(rig.titles)")
    rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await cases(busy: false)
      try await cases(busy: true)
      // With nothing copied the switch is set at once: the menu and Settings read it back.
      let rig = try Rig()
      check(rig.controls.toggleIgnoreNextCopy() && rig.controls.isIgnoringNextCopy, "with nothing copied, Ignore Next Copy is on at once")
      rig.controls.pause(.untilResumed)
      check(rig.store.settings.paused, "…and so is Pause")
      rig.end()
    } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
