import AppKit
import ClipCore
import ClipCoreTestSupport
import CryptoKit
import Darwin
import ImageIO
import os
@_silgen_name("orbit_guard_complete") private func childDone()

/// A large photo is dragged out, and it doesn't go as planned: the app asks for nothing, for a type that isn't offered or
/// late; the clip goes while it is being converted; Orbit quits or is killed. The app gets the whole picture or nothing.
/// The other app, and the Orbit that ends, are processes of their own on a private drag pasteboard. No drag is ever
/// started. A made-up photo, own stores.
@main @MainActor
enum DragLargePictureEndsAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  nonisolated static func seconds(_ duration: Duration) -> Double { duration / .seconds(1) }
  static func short(_ value: Double) -> String { String(format: "%.2f", value) }
  /// Lets the main thread go round, as the running app does.
  static func turn() async throws {
    autoreleasepool { _ = CFRunLoopRunInMode(.defaultMode, 0.005, false) }
    try await Task.sleep(for: .milliseconds(1))
  }
  static func mark(_ data: Data) -> String { SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined() }

  /// Soft waves of colour with a little noise, as in a photo of 48 megapixels.
  static func photo() -> Data {
    let width = 8000, height = 6000
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let pixels = context.data!.bindMemory(to: UInt8.self, capacity: width * height * 4)
    let wave = (0..<(width + height)).map { Int(40 * sin(Double($0) / 37) + 30 * sin(Double($0) / 211)) }
    var state: UInt64 = 7
    for y in 0..<height {
      for x in 0..<width {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let at = (y * width + x) * 4, noise = Int(state >> 61) - 4
        pixels[at] = UInt8(clamping: 60 + x * 120 / width + wave[x] + noise)
        pixels[at + 1] = UInt8(clamping: 60 + y * 120 / height + wave[y] + noise)
        pixels[at + 2] = UInt8(clamping: 60 + (x + y) * 120 / (width + height) + wave[x + y] + noise)
      }
    }
    let output = NSMutableData(), destination = CGImageDestinationCreateWithData(output, PasteboardTypes.jpeg as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    precondition(CGImageDestinationFinalize(destination))
    return output as Data
  }

  // MARK: The other processes

  @MainActor final class Child {
    let process = Process()
    private let into = Pipe(), out = Pipe()
    private nonisolated let text = OSAllocatedUnfairLock(initialState: "")
    init(_ role: String, _ board: NSPasteboard, _ asked: String = "") throws {
      process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
      process.environment = ProcessInfo.processInfo.environment.merging(["ENDS_ROLE": role, "ENDS_BOARD": board.name.rawValue, "ENDS_TYPE": asked]) { $1 }
      (process.standardInput, process.standardOutput) = (into, out)
      try process.run()
      let handle = out.fileHandleForReading, text = text
      Thread.detachNewThread {
        while case let data = handle.availableData, !data.isEmpty { text.withLock { $0 += String(decoding: data, as: UTF8.self) } }
      }
    }
    /// The rest of the line that begins with `word`, once it is there.
    nonisolated func line(_ word: String) -> String? {
      text.withLock { $0 }.split(separator: "\n", omittingEmptySubsequences: false).dropLast().first { $0.hasPrefix(word + "|") }.map { String($0.dropFirst(word.count + 1)) }
    }
    func wait(_ word: String, _ limit: Duration = .seconds(30)) async throws -> String {
      let end = ContinuousClock.now + limit
      while ContinuousClock.now < end {
        if let line = line(word) { return line }
        try await DragLargePictureEndsAppProbe.turn()
      }
      throw Failure(what: "no \(word)")
    }
    func tell(_ word: String) { into.fileHandleForWriting.write(Data((word + "\n").utf8)) }
    func gone(_ limit: Duration = .seconds(30)) async throws -> Bool {
      let end = ContinuousClock.now + limit
      while process.isRunning, ContinuousClock.now < end { try await DragLargePictureEndsAppProbe.turn() }
      return !process.isRunning
    }
    func end() { if process.isRunning { process.terminate(); process.waitUntilExit() } }
  }

  /// The app that the photo is dropped on.
  static func otherApp(_ board: NSPasteboard, _ asked: String) {
    print("ASKING|")
    let start = ContinuousClock.now
    let data = board.pasteboardItems?.first?.data(forType: .init(asked)) ?? Data()
    print("GOT|\(data.count)|\(mark(data))|\(seconds(.now - start))")
  }
  struct Got { var bytes = 0, mark = "", waited = 0.0 }
  static func got(_ line: String) -> Got {
    let parts = line.split(separator: "|").map(String.init)
    return Got(bytes: Int(parts[0])!, mark: parts[1], waited: Double(parts[2])!)
  }
  static func ask(_ board: NSPasteboard, _ asked: String) async throws -> Got {
    let app = try Child("app", board, asked)
    defer { app.end() }
    return try await got(app.wait("GOT"))
  }

  /// An Orbit of its own that drags the photo, and then quits.
  static func otherOrbit(_ board: NSPasteboard) async throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("drag-ends-quit"))
    let id = try await add(Data(contentsOf: photoFile), to: store)
    try begin(id, store, board)
    childDone()
    print("READY|")
    Thread.detachNewThread { while let line = readLine() { if line == "quit" { DispatchQueue.main.async { MainActor.assumeIsolated { NSApp.terminate(nil) } } } } }
    while true { try await turn() }
  }

  // MARK: Run

  static let photoFile = URL(fileURLWithPath: "made-up-photo")

  static func add(_ picture: Data, to store: ClipStore) async throws -> ItemID {
    guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: 1, [(PasteboardTypes.jpeg, .bytes(picture))]),
                                                  context: CaptureContext(frontmostAppBundleID: "com.apple.Notes", now: Date())) else { throw Failure(what: "seed") }
    try await store.drainBackgroundWork()
    return id
  }
  static func begin(_ id: ItemID, _ store: ClipStore, _ board: NSPasteboard) throws {
    board.clearContents()
    guard let writer = ClipDrag.item(for: id, in: store, tell: { _ in }), board.writeObjects([writer]) else { throw Failure(what: "drag") }
  }

  static func run() async throws {
    let png = PasteboardTypes.png, board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let photo = autoreleasepool { Self.photo() }
    try photo.write(to: photoFile)
    guard let whole = autoreleasepool(invoking: { Paster.converted(photo, to: png).map(mark) }) else { throw Failure(what: "no picture to compare with") }
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("drag-ends")), id = try await add(photo, to: store)

    // Asked for nothing.
    var start = ContinuousClock.now
    try begin(id, store, board)
    ClipDrag.end([])
    let idle = seconds(.now - start)
    check(idle < 0.25, "a drag that nobody asks anything of converts nothing", "\(short(idle)) s")
    let refused = try await ask(board, png)
    check(refused.bytes == 0 && refused.waited < 0.25, "…and after it was given up an app gets nothing, at once", "\(refused.bytes) bytes in \(short(refused.waited)) s")

    // Asked for something else first.
    try begin(id, store, board)
    let other = try await ask(board, "com.compuserve.gif")
    check(other.bytes == 0 && other.waited < 0.25, "a type that isn't offered: nothing, at once", "\(other.bytes) bytes in \(short(other.waited)) s")
    let after = try await ask(board, png)
    check(after.mark == whole, "…and the same drag still gives the whole picture as PNG", "\(after.bytes / 1_000_000) MB in \(short(after.waited)) s")
    ClipDrag.end(.copy)

    // Asked late.
    try begin(id, store, board)
    ClipDrag.end(.copy)
    let dropped = ContinuousClock.now
    while .now - dropped < .seconds(2) { try await turn() }
    let late = try await ask(board, png)
    check(late.mark == whole, "asked two seconds after the drop: the whole picture", "\(late.bytes / 1_000_000) MB")
    try begin(id, store, board)
    ClipDrag.end(.copy)
    start = .now
    while .now - start < .seconds(DragOut.lateReads + 1) { try await turn() }
    let tooLate = try await ask(board, png)
    check(tooLate.bytes == 0 && tooLate.waited < 0.25, "asked later than an app may: nothing, at once", "\(tooLate.bytes) bytes in \(short(tooLate.waited)) s")

    // The clip goes while the main thread converts it.
    let ways: [(String, @Sendable (ClipStore, ItemID) -> Void)] = [
      ("put aside for a delete", { _ = $0.beginStagingDelete([$1]) }), ("deleted", { try? $0.delete($1) }), ("known as secret", { $0.removeSecret($1) }),
    ]
    for (name, hide) in ways {
      let own = try ClipStore(directory: makeTemporaryStoreDirectory("drag-ends-gone")), clip = try await add(photo, to: own)
      try begin(clip, own, board)
      let app = try Child("app", board, png), hidden = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
      defer { app.end() }
      // The main thread answers in this round, so another one has to do it.
      let watch = Thread {
        while app.line("ASKING") == nil { usleep(1_000) }
        usleep(400_000)
        hide(own, clip)
        hidden.withLock { $0 = .now }
      }
      watch.start()
      let gone = try await got(app.wait("GOT")), left = hidden.withLock { $0 }.map { seconds(.now - $0) } ?? -1
      check(gone.waited > 0.5 && left > 0.05, "control: \(name) while it was being converted", "\(short(gone.waited)) s, \(short(left)) s before the answer")
      check(gone.bytes == 0, "\(name) during the conversion: the app gets nothing", "\(gone.bytes) bytes")
      check(own.isHidden(clip) || (try? own.dragKind(of: clip)) == nil, "…and the clip is gone")
      ClipDrag.end([])
    }

    // Orbit ends.
    for kills in [false, true] {
      let orbit = try Child("orbit", board)
      defer { orbit.end() }
      _ = try await orbit.wait("READY", .seconds(60))
      if !kills {
        start = .now
        orbit.tell("quit")
        let ended = try await orbit.gone(), took = seconds(.now - start)
        let got = try await ask(board, png)
        check(ended && orbit.process.terminationReason == .exit, "a quit during the drag goes through", "\(short(took)) s")
        check(got.bytes == 0 || got.mark == whole, "…and an app that asks then gets the whole picture or nothing", "\(got.bytes) bytes in \(short(got.waited)) s")
        check(got.waited < 5, "…without waiting long")
      } else {
        let app = try Child("app", board, png)
        defer { app.end() }
        _ = try await app.wait("ASKING")
        let asked = ContinuousClock.now
        while .now - asked < .milliseconds(500) { try await turn() }
        let isAsking = app.line("GOT") == nil
        kill(orbit.process.processIdentifier, SIGKILL)
        let killed = ContinuousClock.now, got = try await got(app.wait("GOT")), took = seconds(.now - killed)
        check(isAsking, "control: killed while it was converting")
        check(got.bytes == 0, "killed during the conversion: the app gets nothing, not a half", "\(got.bytes) bytes")
        check(took < 5, "…and doesn't wait for long", "\(short(took)) s")
      }
    }
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let environment = ProcessInfo.processInfo.environment
    do {
      if let role = environment["ENDS_ROLE"], let name = environment["ENDS_BOARD"] {
        let board = NSPasteboard(name: .init(name))
        if role == "app" { return otherApp(board, environment["ENDS_TYPE"] ?? "") }
        return try await otherOrbit(board)
      }
      try requireOrbitGuard()
      try await run()
    } catch { check(false, "large picture ends", "stopped: \((error as? Failure)?.what ?? "\(type(of: error))")") }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
