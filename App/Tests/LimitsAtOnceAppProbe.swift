import AppKit
import ClipCore
import ClipCoreTestSupport

/// A lower limit in Settings is applied without another copy, and a copy whose first half equalled an
/// older clip is kept when that clip is deleted before the rest is there.
/// Synthetic text, private pasteboards, own stores and defaults.
@main @MainActor
enum LimitsAtOnceAppProbe {
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

  @MainActor final class Rig {
    let suite = "orbit-limits-" + UUID().uuidString, defaults: UserDefaults
    let board = NSPasteboard.withUniqueName(), store: ClipStore, capture: CaptureService
    let settings: AppSettings, hover = HoverInteraction(onLeave: {})
    init(clips: Int = 0) throws {
      defaults = UserDefaults(suiteName: suite)!
      store = try ClipStore(directory: makeTemporaryStoreDirectory("limits"))
      // One clip a day, the last one now.
      for n in 0..<clips {
        let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic \(n)"))])
        _ = try store.ingest(snapshot, context: CaptureContext(now: Date(timeIntervalSinceNow: Double(n + 1 - clips) * 86_400)))
      }
      settings = AppSettings(defaults: defaults)
      settings.connect(store: store, hover: hover)
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
      capture.start()
    }
    func write(_ text: String) { board.clearContents(); board.setString("synthetic " + text, forType: .string) }
    func look() async { capture.captureNow(); await capture.drain(); await pause(0.02); await capture.drain() }
    var clips: [ItemSummary] { (try? store.page(.text, limit: 200).items) ?? [] }
    func end() { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  static func run() async throws {
    var rig = try Rig(clips: 120)
    await rig.capture.drain()
    if let oldest = rig.clips.last { try rig.store.pin(oldest.id) }
    check(rig.clips.count == 120, "control: 120 clips within the limits stay", "\(rig.clips.count)")
    rig.settings.values.historyLimit = 100
    await pause(3); await rig.capture.drain()
    check(rig.clips.count == 101 && rig.clips.contains { $0.isPinned }, "a lower limit is applied without a copy; the pin stays", "\(rig.clips.count)")
    rig.settings.values.expireAfterDays = 30
    await pause(3); await rig.capture.drain()
    check(rig.clips.count == 31 && rig.clips.contains { $0.isPinned }, "so is Expire when it is turned on", "\(rig.clips.count)")
    rig.settings.values.expireAfterDays = 7
    await pause(3); await rig.capture.drain()
    check(rig.clips.count == 8 && rig.clips.contains { $0.isPinned }, "…and when it is made shorter", "\(rig.clips.count)")
    rig.end()

    for older in [true, false] {
      rig = try Rig()
      if older { rig.write("text"); await rig.look() }
      rig.write("text"); await rig.look()
      if let id = rig.clips.first?.id { try rig.store.delete(id) }
      rig.board.setData(Data(#"{\rtf1 synthetic \b rich}"#.utf8), forType: .rtf)
      await pause(5); await rig.capture.drain()
      check(rig.clips.count == (older ? 1 : 0), older ? "the half was an older clip, now deleted: the whole copy is kept"
        : "control: the half was a new clip, now deleted: nothing comes back", "\(rig.clips.count)")
      rig.end()
    }
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try await run() } catch { print("STOPPED \(type(of: error))"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
