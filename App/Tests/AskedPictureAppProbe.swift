import AppKit
import ClipCore
import ClipCoreTestSupport

/// A copy is about to be asked for more, and another one takes its place before its app is asked: a secret picture.
/// Nobody may ask for that picture. Synthetic content, private pasteboards, own stores and defaults.
@main @MainActor
enum AskedPictureAppProbe {
  final class Source: NSObject, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var asked: Int { lock.withLock { count } }
    @objc func pasteboard(_ sender: NSPasteboard, provideDataForType type: NSPasteboard.PasteboardType) {
      lock.withLock { count += 1 }
      sender.setData(Synthetic.image(width: 40, height: 30, format: .png, seed: 7), forType: type)
    }
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    var good = 0
    do {
      for isNewer in [true, false] {
        let suite = "orbit-asked-picture-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
        let board = NSPasteboard.withUniqueName(), store = try ClipStore(directory: makeTemporaryStoreDirectory("asked-picture"))
        let capture = CaptureService(store: store, captureCurrentOnStart: false, defaults: defaults, pasteboard: board), source = Source()
        board.declareTypes(isNewer ? [.init(PasteboardTypes.concealed), .png] : [.png], owner: source)
        if isNewer { board.setData(Data(), forType: .init(PasteboardTypes.concealed)) }
        // The question is for the copy before this one, or for this one.
        capture.submit(PolledCapture(changeCount: board.changeCount - (isNewer ? 1 : 0), context: CaptureContext()), isRest: true, isAsked: true)
        await capture.drain()
        try await Task.sleep(for: .milliseconds(300))
        await capture.drain()
        let isOK = isNewer ? source.asked == 0 : source.asked > 0
        if isOK { good += 1 }
        print("\(isOK ? "ok  " : "BAD ") \(isNewer ? "a newer secret picture isn’t read" : "control: the picture of the copy itself is read") | asked \(source.asked)")
        board.releaseGlobally()
        defaults.removePersistentDomain(forName: suite)
      }
    } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of 2 ok")
    if good < 2 { exit(1) }
  }
}
