import Foundation

/// The browser extension's way into the app, end to end with made-up browsers: the message format, the helper's
/// loop on its own thread with a pipe as the browser, the channel, and the list of open chats.
@main enum BrowserChatsAppProbe {
  @MainActor static var failures = 0

  @MainActor static func check(_ ok: Bool, _ name: String) {
    print(ok ? "ok" : "FAILED", name)
    fflush(stdout)
    if !ok { failures += 1 }
  }

  /// A helper started by a made-up browser.
  final class Helper: @unchecked Sendable {
    private let pipe: Int32
    private let ended = DispatchSemaphore(value: 0)
    private var code: Int32?

    init(_ browser: ChatBrowser?, folder: String, origin: String = ChatChannel.origin, isApp: Bool = true) {
      var ends: [Int32] = [0, 0]
      precondition(Darwin.pipe(&ends) == 0)
      let input = ends[0]
      pipe = ends[1]
      _ = fcntl(pipe, F_SETNOSIGPIPE, 1)
      Thread.detachNewThread { [self] in
        code = ChatHelper.run(arguments: ["helper", origin], folder: folder, browser: { browser }, isApp: { _ in isApp }, input: input)
        Darwin.close(input)
        ended.signal()
      }
    }

    func send(_ bytes: [UInt8]) {
      var left = bytes[...]
      while !left.isEmpty {
        let count = left.withUnsafeBytes { write(pipe, $0.baseAddress, $0.count) }
        if count <= 0 { return }
        left = left.dropFirst(count)
      }
    }

    func send(_ site: String, _ tab: Int, open: Bool = true, time: Int = 1_790_000_000) {
      send(ChatFrames.frame(text(site, tab, open: open, time: time)))
    }

    /// The browser closes the pipe.
    func hangUp() -> Int32? { Darwin.close(pipe); return exitCode() }

    func exitCode() -> Int32? { ended.wait(timeout: .now() + 5) == .success ? code : nil }

    var running: Bool {
      if ended.wait(timeout: .now()) == .success { ended.signal(); return false }
      return true
    }
  }

  static func text(_ site: String, _ tab: Int, open: Bool = true, time: Int = 1_790_000_000) -> [UInt8] {
    Array("{\"site\":\"\(site)\",\"state\":\"\(open ? "open" : "closed")\",\"tab\":\(tab),\"time\":\(time)}".utf8)
  }

  @MainActor static func eventually(_ test: () -> Bool) async -> Bool {
    for _ in 0..<500 {
      if test() { return true }
      try? await Task.sleep(for: .milliseconds(10))
    }
    return test()
  }

  @MainActor static func settle() async { try? await Task.sleep(for: .milliseconds(300)) }

  static func folder(_ name: String, _ mode: mode_t = 0o700) -> String {
    precondition(mkdir(name, mode) == 0 && chmod(name, mode) == 0)
    return name  // relative, because a socket's path has room for 103 bytes only
  }

  static func dial(_ folder: String) -> Int32? { ChatChannel.open(ChatChannel.socket(in: folder)) { connect($0, $1, $2) } }

  /// True when the other end has closed.
  static func closed(_ fd: Int32) -> Bool {
    var wait = pollfd(fd: fd, events: Int16(POLLIN), revents: 0), byte: UInt8 = 0
    return poll(&wait, 1, 3000) == 1 && read(fd, &byte, 1) <= 0
  }

  @MainActor static func main() async throws {
    try requireOrbitGuard()
    signal(SIGPIPE, SIG_IGN)
    format()
    frames()
    await listChanges()
    await reconnects()
    await twoBrowsers()
    await thousands()
    await refusals()
    await strangers()
    await leftovers()
    guard failures == 0 else { print("\(failures) checks failed"); exit(1) }
    print("Browser chats: every check passed.")
  }

  // MARK: Format

  @MainActor static func format() {
    let now = 1_800_000_000
    func valid(_ json: String) -> ChatMessage? { ChatMessage(Array(json.utf8), now: now) }
    for site in ["chatgpt", "claude", "gemini", "grok", "higgsfield"] {
      let message = ChatMessage(text(site, 4_503_599_627_370_497), now: now)
      check(message?.site.rawValue == site && message?.open == true && message?.tab == 4_503_599_627_370_497, "reads \(site)")
      check(message.map { ChatMessage($0.bytes, now: now) == $0 } == true, "writes \(site) back the same")
    }
    check(valid(#" { "time" : 0 , "tab" : 9007199254740991 , "state" : "closed" , "site" : "grok" } "#)?.open == false, "any order, spaces, both limits")
    check(ChatMessage(text("claude", 1, time: now + 60), now: now) != nil, "a minute ahead")
    let bad = [
      "a minute and a second ahead": #"{"site":"claude","state":"open","tab":1,"time":1800000061}"#,
      "unknown site": #"{"site":"bing","state":"open","tab":1,"time":1}"#,
      "unknown state": #"{"site":"claude","state":"working","tab":1,"time":1}"#,
      "missing value": #"{"site":"claude","state":"open","tab":1}"#,
      "extra value": #"{"site":"claude","state":"open","tab":1,"time":1,"title":"x"}"#,
      "extra known value": #"{"site":"claude","state":"open","tab":1,"time":1,"tab":2}"#,
      "unknown site, then a known one": #"{"site":"bing","site":"claude","state":"open","tab":1,"time":1}"#,
      "tab too large": #"{"site":"claude","state":"open","tab":9007199254740992,"time":1}"#,
      "tab far too large": #"{"site":"claude","state":"open","tab":99999999999999999999999,"time":1}"#,
      "negative tab": #"{"site":"claude","state":"open","tab":-1,"time":1}"#,
      "fraction": #"{"site":"claude","state":"open","tab":1.5,"time":1}"#,
      "exponent": #"{"site":"claude","state":"open","tab":1e3,"time":1}"#,
      "leading zero": #"{"site":"claude","state":"open","tab":01,"time":1}"#,
      "number as text": #"{"site":"claude","state":"open","tab":"1","time":1}"#,
      "true as a number": #"{"site":"claude","state":"open","tab":true,"time":1}"#,
      "escaped letter": #"{"site":"\u0063laude","state":"open","tab":1,"time":1}"#,
      "nested": #"{"site":{"site":"claude"},"state":"open","tab":1,"time":1}"#,
      "two objects": #"{"site":"claude","state":"open","tab":1,"time":1}{}"#,
      "comma at the end": #"{"site":"claude","state":"open","tab":1,"time":1,}"#,
      "cut short": #"{"site":"claude","state":"open","tab":1,"time":1"#,
      "list": "[]", "nothing": "", "null": "null",
    ]
    for (name, json) in bad { check(valid(json) == nil, "refuses \(name)") }
    check(ChatMessage([0xFF, 0xFE, 0x7B], now: now) == nil, "refuses bytes that aren't text")
  }

  @MainActor static func frames() {
    var frames = ChatFrames(), seen: [[UInt8]] = []
    for byte in ChatFrames.frame([1, 2, 3]) + ChatFrames.frame([4]) {
      frames.add([byte])
      if let next = try? frames.next() { seen.append(next) }
    }
    check(seen == [[1, 2, 3], [4]], "one byte at a time")
    frames.add(ChatFrames.frame([UInt8](repeating: 7, count: 1024)))
    check((try? frames.next())?.count == 1024, "1,024 bytes")
    for length: [UInt8] in [[1, 4, 0, 0], [0, 0, 0, 0], [255, 255, 255, 255], [0, 0, 0, 60]] {
      var frames = ChatFrames()
      frames.add(length)
      check((try? frames.next()) == nil && (try? { _ = try frames.next(); return true }()) == nil, "refuses length \(length) at once")
    }
  }

  // MARK: The list

  @MainActor static func listChanges() async {
    let folder = folder("list"), chats = BrowserChats()
    var changes = 0
    chats.onChange = { changes += 1 }
    check(chats.start([.ardia], folder: folder) { _ in true }, "starts")
    let helper = Helper(.ardia, folder: folder)
    check(await eventually { chats.connected == [.ardia] } && chats.chats.isEmpty && changes == 1, "a browser without chats is connected")
    helper.send("claude", 7, time: 1_700_000_000)
    check(await eventually { chats.chats.count == 1 } && changes == 2, "one chat, one change")
    check(chats.chats.first == OpenChat(id: .init(browser: .ardia, tab: 7), site: .claude, since: Date(timeIntervalSince1970: 1_700_000_000)), "site, since and browser")
    helper.send("claude", 7, time: 1_700_000_500)
    helper.send("grok", 99, open: false)
    await settle()
    check(changes == 2 && chats.chats.first?.since == Date(timeIntervalSince1970: 1_700_000_000), "a repeat and an unknown close wake nobody")
    helper.send("grok", 8, time: 1_600_000_000)
    check(await eventually { chats.chats.map(\.site) == [.grok, .claude] } && changes == 3, "oldest first")
    helper.send("grok", 8, open: false)
    check(await eventually { chats.chats.map(\.site) == [.claude] } && changes == 4, "closed")
    check(helper.hangUp() == 0, "the helper ends with the pipe")
    check(await eventually { chats.chats.isEmpty && chats.connected.isEmpty } && changes == 5, "its chats go with it")
    chats.stop()
    check(changes == 5 && access(ChatChannel.socket(in: folder), F_OK) != 0, "stopping removes the socket")
  }

  @MainActor static func reconnects() async {
    let folder = folder("again"), chats = BrowserChats()
    let helper = Helper(.brave, folder: folder)
    helper.send("gemini", 1)
    helper.send("higgsfield", 2)
    helper.send("gemini", 1, open: false)
    await settle()
    check(helper.running, "waits without the app")
    chats.start([.brave], folder: folder) { _ in true }
    check(await eventually { chats.chats.map(\.site) == [.higgsfield] }, "sends what is still open when the app appears")
    chats.stop()
    check(chats.chats.isEmpty && chats.connected.isEmpty, "stopping empties the list")
    helper.send("grok", 3, time: 1_790_000_001)
    await settle()
    chats.start([.brave], folder: folder) { _ in true }
    check(await eventually { chats.chats.map(\.site) == [.higgsfield, .grok] }, "comes back after the app restarts")
    chats.start([.brave], folder: folder) { _ in true }  // the new socket is there before the helper sees the old one end
    check(await eventually { chats.chats.count == 2 }, "comes back after a restart at once")
    chats.start([.ardia], folder: folder) { _ in true }
    await settle()
    check(chats.chats.isEmpty && chats.connected.isEmpty && helper.running, "a browser that is turned off shows nothing")
    chats.stop()
    check(helper.hangUp() == 0, "ends without the app")
  }

  @MainActor static func twoBrowsers() async {
    let folder = folder("two"), chats = BrowserChats()
    chats.start([.ardia, .brave], folder: folder) { _ in true }
    let ardia = Helper(.ardia, folder: folder), brave = Helper(.brave, folder: folder), profile = Helper(.brave, folder: folder)
    ardia.send("claude", 5)
    brave.send("claude", 5)
    profile.send("chatgpt", 6)
    check(await eventually { chats.chats.count == 3 } && chats.connected == [.ardia, .brave], "same number in two browsers, and a second profile")
    _ = brave.hangUp()
    check(await eventually { chats.chats.map(\.id.browser).sorted { $0.rawValue < $1.rawValue } == [.ardia, .brave] }
          && chats.connected == [.ardia, .brave], "one profile goes, the other stays")
    _ = profile.hangUp()
    check(await eventually { chats.connected == [.ardia] } && chats.chats.count == 1, "one browser goes, the other stays")
    _ = ardia.hangUp()
    chats.stop()
  }

  @MainActor static func thousands() async {
    let folder = folder("many"), chats = BrowserChats()
    let early = Helper(.brave, folder: folder), late = Helper(.ardia, folder: folder)
    var changes = 0
    for tab in 0..<5000 { early.send("chatgpt", 9_007_199_254_740_991 - tab) }
    chats.onChange = { changes += 1 }
    chats.start([.ardia, .brave], folder: folder) { _ in true }
    check(await eventually { chats.chats.count == 200 }, "5,000 tabs give 200 rows, all in one go")
    for tab in 0..<5000 { late.send("higgsfield", tab) }
    check(await eventually { chats.chats.count == 400 }, "and 200 more from another browser")
    await settle()
    check(chats.chats.count == 400 && early.running && late.running, "nothing past the limit, nobody refused")
    print("note 10,000 tabs woke the app \(changes) times")
    _ = early.hangUp()
    _ = late.hangUp()
    check(await eventually { chats.chats.isEmpty }, "all gone")
    chats.stop()
  }

  // MARK: Hostile

  @MainActor static func refusals() async {
    let folder = folder("bad"), chats = BrowserChats()
    chats.start([.ardia], folder: folder) { _ in true }
    for origin in ["", "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/", String(ChatChannel.origin.dropLast()), ChatChannel.origin + "x"] {
      check(Helper(.ardia, folder: folder, origin: origin).exitCode() == 1, "refuses origin '\(origin.prefix(24))' of \(origin.count)")
    }
    check(Helper(nil, folder: folder).exitCode() == 1, "refuses a parent that isn't a known browser")
    check(Helper(.ardia, folder: Self.folder("public", 0o755)).exitCode() == 1, "refuses a folder others can open")
    check(Helper(.ardia, folder: "missing").exitCode() == 1, "ends without the channel's folder")

    let bad: [(String, [UInt8])] = [
      ("a message over 1 KB", ChatFrames.frame([UInt8](repeating: 0x20, count: 1025))),
      ("a wrong length", [0, 0, 0, 0] + text("claude", 2)),
      ("a length one short", [UInt8(text("claude", 2).count - 1), 0, 0, 0] + text("claude", 2)),
      ("an unknown site", ChatFrames.frame(text("example", 2))),
    ]
    for (name, bytes) in bad {
      let helper = Helper(.ardia, folder: folder)
      helper.send("claude", 1)
      check(await eventually { chats.chats.count == 1 }, "a good chat before \(name)")
      helper.send(bytes)
      check(helper.exitCode() == 1, "ends at \(name)")
      check(await eventually { chats.chats.isEmpty && chats.connected.isEmpty }, "drops its chats at \(name)")
    }
    let half = Helper(.ardia, folder: folder)
    half.send(Array(ChatFrames.frame(text("claude", 3)).dropLast(5)))
    check(await eventually { chats.connected == [.ardia] }, "connected with half a message")
    await settle()
    check(chats.chats.isEmpty && half.running, "half a message shows nothing")
    check(half.hangUp() == 0 && chats.chats.isEmpty, "and ends with the pipe")
    chats.stop()
  }

  @MainActor static func strangers() async {
    let folder = folder("strangers"), chats = BrowserChats()
    var changes = 0
    chats.onChange = { changes += 1 }
    chats.start([.ardia], folder: folder)  // the real signature check; this test program isn't the signed helper
    if let fd = dial(folder) {
      _ = write(fd, "\u{5}\0\0\0ardia", 9)
      check(closed(fd), "a program that isn't the signed helper is cut off")
      close(fd)
    } else { check(false, "can dial") }
    await settle()
    check(changes == 0, "and wakes nobody")

    chats.start([.ardia], folder: folder) { _ in true }
    for (name, bytes) in [("no browser name", ChatFrames.frame(text("claude", 1))), ("an unknown browser", ChatFrames.frame(Array("safari".utf8))),
                          ("a browser that is off", ChatFrames.frame(Array("brave".utf8))),
                          ("a bad message", ChatFrames.frame(Array("ardia".utf8)) + ChatFrames.frame(text("example", 1))),
                          ("a bad length", [9, 9, 9, 9])] {
      guard let fd = dial(folder) else { check(false, "can dial"); continue }
      _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
      check(closed(fd), "the app itself refuses \(name)")
      close(fd)
    }
    await settle()
    check(chats.chats.isEmpty && chats.connected.isEmpty && changes == 0, "none of them wakes anybody")
    var crowd: [Int32] = []
    for _ in 0..<20 {
      dial(folder).map { crowd.append($0) }
      try? await Task.sleep(for: .milliseconds(20))  // only 16 can wait at the door at once
    }
    let shut = crowd.suffix(4).filter(closed).count
    check(crowd.count == 20 && shut == 4, "at most 16 connections")
    crowd.forEach { close($0) }
    chats.stop()

    // The other way round: something else listens where the app should.
    chats.start([.ardia], folder: folder) { _ in true }
    let wary = Helper(.ardia, folder: folder, isApp: false)
    wary.send("claude", 1)
    await settle()
    check(wary.running && chats.connected.isEmpty && chats.chats.isEmpty, "the helper tells nothing to a program that isn't the app")
    _ = wary.hangUp()
    chats.stop()

    var ends: [Int32] = [0, 0]
    socketpair(AF_UNIX, SOCK_STREAM, 0, &ends)
    if let peer = ChatChannel.peer(ends[0]) {
      check(ChatChannel.matches(peer, "!anchor apple") && !ChatChannel.matches(peer, "anchor apple"), "a signature rule is really checked")
      check(!ChatBrowser.allCases.contains { ChatChannel.matches(peer, $0.requirement) }, "this program is no browser")
    } else { check(false, "finds the program at the other end") }
    check(ChatChannel.parent() == nil, "nor is the one that started it")
    ends.forEach { close($0) }
  }

  @MainActor static func leftovers() async {
    let chats = BrowserChats(), other = BrowserChats()
    let old = folder("old"), path = ChatChannel.socket(in: old)
    for name in [path, old + "/new.sock"] {
      if let fd = ChatChannel.open(name, with: { bind($0, $1, $2) }) { close(fd) }
    }
    check(access(path, F_OK) == 0 && chats.start([.ardia], folder: old) { _ in true }, "replaces a leftover socket")
    let helper = Helper(.ardia, folder: old)
    check(await eventually { chats.connected == [.ardia] }, "and works")
    check(!other.start([.ardia], folder: old) { _ in true }, "a second copy of the app stays out")
    helper.send("claude", 1)
    check(await eventually { chats.chats.count == 1 }, "and doesn't disturb the first")
    _ = helper.hangUp()

    // Another copy's socket under our name survives our stop.
    _ = rename(path, old + "/mine.sock")
    if let fd = ChatChannel.open(path, with: { bind($0, $1, $2) }) {
      chmod(path, 0o600)
      chats.stop()
      check(access(path, F_OK) == 0, "stopping leaves another copy's socket")
      close(fd)
    } else { check(false, "can bind") }

    let blocked = folder("blocked"), file = ChatChannel.socket(in: blocked)
    FileManager.default.createFile(atPath: file, contents: Data("keep".utf8))
    check(!chats.start([.ardia], folder: blocked) { _ in true } && FileManager.default.contents(atPath: file) == Data("keep".utf8), "never over a file")
    check(!chats.start([.ardia], folder: folder("open", 0o755)) { _ in true }, "not in a folder others can open")
    symlink("old", "link")
    check(!chats.start([.ardia], folder: "link") { _ in true }, "not through a link")
    check(!chats.start([.ardia], folder: folder(String(repeating: "x", count: 120))) { _ in true }, "not with a path that is too long")
    check(chats.start([.ardia], folder: "made") { _ in true } && ChatChannel.isPrivateFolder("made"), "makes its own private folder")
    let gone = Helper(.ardia, folder: "made")
    check(await eventually { chats.connected == [.ardia] }, "helper in the new folder")
    chats.stop()
    rename("made", "moved")
    check(gone.exitCode() == 0, "the helper ends when the folder goes")
  }
}
