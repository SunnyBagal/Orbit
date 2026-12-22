import Foundation

/// An AI chat site that is open in a browser. "Open" is all that is known: never working, waiting or finished.
struct OpenChat: Identifiable, Equatable, Sendable {
  struct ID: Hashable, Sendable { let browser: ChatBrowser; let tab: UInt64 }
  let id: ID
  let site: ChatSite
  let since: Date
}

/// The open chats of every connected browser, in memory only. Nothing is saved or logged.
/// A message can only add or remove a row here; it must never start an action.
@MainActor final class BrowserChats {
  private(set) var chats: [OpenChat] = []  // oldest first
  /// Browsers with a connection. Without one, say "not connected", not "no chats open".
  private(set) var connected: Set<ChatBrowser> = []
  /// Called once per real change, and never otherwise.
  var onChange: (() -> Void)?
  private var listener: ChatListener?

  /// Listens for the browsers that are turned on; none stops it. False if the channel can't be opened safely,
  /// or another running copy of the app has it.
  @discardableResult
  func start(_ browsers: Set<ChatBrowser>, folder: String? = ChatChannel.folder,
             isHelper: @escaping @Sendable (Int32) -> Bool = { ChatChannel.isOurs($0, ChatChannel.name) }) -> Bool {
    stop()
    guard !browsers.isEmpty else { return true }
    guard let folder, let listener = ChatListener(folder: folder, browsers: browsers, isHelper: isHelper) else { return false }
    self.listener = listener
    listener.start { [weak self, weak listener] now in
      guard let self, let listener, self.listener === listener else { return }
      self.show(now)
    }
    return true
  }

  func stop() {
    listener?.stop()
    listener = nil
    show(.init())
  }

  private func show(_ now: ChatListener.Snapshot) {
    guard now.chats != chats || now.connected != connected else { return }
    (chats, connected) = (now.chats, now.connected)
    onChange?()
  }
}

/// The app's end of the channel. It sleeps until a helper connects, sends or goes. Everything but `init`
/// and the handover to the main thread runs on its own queue.
final class ChatListener: @unchecked Sendable {
  struct Snapshot: Equatable, Sendable {
    var chats: [OpenChat] = []
    var connected: Set<ChatBrowser> = []
  }
  private struct Connection {
    let source: DispatchSourceRead
    var frames = ChatFrames()
    var browser: ChatBrowser?
    var chats = ChatSet()
  }
  static let connectionLimit = 16  // one for each browser profile

  private let queue = DispatchQueue(label: ChatChannel.name, qos: .utility)
  private let path: String
  private let socketID: ino_t
  private let browsers: Set<ChatBrowser>
  private let isHelper: @Sendable (Int32) -> Bool
  private let door: DispatchSourceRead
  private var connections: [Int32: Connection] = [:]
  private var report: (@MainActor (Snapshot) -> Void)?
  private let lock = NSLock()
  private var next: Snapshot?  // under the lock: what the main thread will pick up

  init?(folder: String, browsers: Set<ChatBrowser>, isHelper: @escaping @Sendable (Int32) -> Bool) {
    path = ChatChannel.socket(in: folder)
    let fresh = folder + "/new.sock"
    guard mkdir(folder, 0o700) == 0 || errno == EEXIST, ChatChannel.isPrivateFolder(folder),
          Self.isFree(path), Self.isFree(fresh) else { return nil }
    unlink(fresh)
    guard let fd = ChatChannel.open(fresh, with: { bind($0, $1, $2) }) else { return nil }
    // Renamed only once it listens: a helper that sees the name can connect. This also replaces a leftover.
    guard chmod(fresh, 0o600) == 0, listen(fd, 16) == 0, let id = ChatChannel.socketID(fresh),
          rename(fresh, path) == 0 else { close(fd); unlink(fresh); return nil }
    socketID = id
    self.browsers = browsers
    self.isHelper = isHelper
    door = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    door.setCancelHandler { close(fd) }
  }

  /// Nothing there, or a socket of ours that nobody listens to any more.
  private static func isFree(_ path: String) -> Bool {
    var info = stat()
    if lstat(path, &info) != 0 { return errno == ENOENT }
    guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFSOCK else { return false }
    guard let fd = ChatChannel.open(path, with: { connect($0, $1, $2) }) else { return errno == ECONNREFUSED }
    close(fd)
    return false
  }

  func start(_ report: @escaping @MainActor (Snapshot) -> Void) {
    queue.sync { self.report = report }
    door.setEventHandler { [weak self] in self?.accept() }
    door.activate()
  }

  func stop() {
    queue.sync {
      report = nil
      shut()
      connections.values.forEach { $0.source.cancel() }
      connections = [:]
    }
  }

  private func shut() {
    guard !door.isCancelled else { return }
    if ChatChannel.socketID(path) == socketID { unlink(path) }  // never another copy's
    door.cancel()
  }

  private func accept() {
    let fd = Darwin.accept(Int32(door.handle), nil, nil)
    guard fd >= 0 else {
      // Without a free file number the door would stay ready and spin, so it closes instead.
      if ![EAGAIN, EINTR, ECONNABORTED].contains(errno) { shut() }
      return
    }
    ChatChannel.prepare(fd)
    guard connections.count < Self.connectionLimit, isHelper(fd) else { close(fd); return }
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler { [weak self] in self?.read(fd) }
    source.setCancelHandler { close(fd) }
    connections[fd] = Connection(source: source)
    source.activate()
  }

  private func read(_ fd: Int32) {
    guard var connection = connections[fd] else { return }
    var room = [UInt8](repeating: 0, count: 32 * 1024)  // a new connection's chats, in one go
    let count = Darwin.read(fd, &room, room.count)
    if count < 0, errno == EAGAIN || errno == EINTR { return }
    guard count > 0 else { return drop(fd) }
    connection.frames.add(room.prefix(count))
    var changed = false
    do {
      while let bytes = try connection.frames.next() {
        if connection.browser == nil {
          guard let browser = ChatBrowser(rawValue: String(decoding: bytes, as: UTF8.self)),
                browsers.contains(browser) else { return drop(fd) }
          connection.browser = browser
          changed = true
        } else {
          guard let message = ChatMessage(bytes, now: time(nil)) else { return drop(fd) }
          if connection.chats.apply(message) { changed = true }
        }
      }
    } catch { return drop(fd) }
    connections[fd] = connection
    if changed { publish() }
  }

  private func drop(_ fd: Int32) {
    guard let gone = connections.removeValue(forKey: fd) else { return }
    gone.source.cancel()
    if gone.browser != nil { publish() }
  }

  /// Many changes before the main thread gets to it make one visit.
  private func publish() {
    guard let report else { return }
    var now = Snapshot()
    var rows: [OpenChat.ID: OpenChat] = [:]
    for connection in connections.values {
      guard let browser = connection.browser else { continue }
      now.connected.insert(browser)
      for chat in connection.chats.open.values {
        let id = OpenChat.ID(browser: browser, tab: chat.tab)
        rows[id] = OpenChat(id: id, site: chat.site, since: Date(timeIntervalSince1970: TimeInterval(chat.time)))
      }
    }
    now.chats = rows.values.sorted { ($0.since, $0.id.tab) < ($1.since, $1.id.tab) }
    lock.lock()
    let asked = next != nil
    next = now
    lock.unlock()
    if asked { return }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.lock.lock()
      let latest = self.next
      self.next = nil
      self.lock.unlock()
      if let latest { report(latest) }
    }
  }
}
