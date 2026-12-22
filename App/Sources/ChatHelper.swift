import Darwin

/// The helper the browser starts (ChatHelper/main.swift is only the call). It checks each message, remembers
/// the open chats, and passes changes to the app. It sleeps in one kevent call without a timeout, never
/// writes to standard output, and saves and logs nothing.
enum ChatHelper {
  /// Returns when the browser closes the pipe (0) or something is refused (1).
  static func run(arguments: [String], folder: String?, browser: () -> ChatBrowser? = ChatChannel.parent,
                  isApp: (Int32) -> Bool = { ChatChannel.isOurs($0, ChatChannel.app) }, input: Int32 = 0) -> Int32 {
    guard arguments.dropFirst().first == ChatChannel.origin, let browser = browser(),
          let folder, ChatChannel.isPrivateFolder(folder) else { return 1 }
    let watched = open(folder, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), events = kqueue()
    defer { close(watched); close(events) }
    guard watched >= 0, events >= 0 else { return 1 }

    func watch(_ fd: Int32, _ filter: Int32, _ flags: Int32 = 0, _ notes: UInt32 = 0) -> Bool {
      var event = kevent(ident: UInt(fd), filter: Int16(filter), flags: UInt16(EV_ADD | flags), fflags: notes, data: 0, udata: nil)
      return kevent(events, &event, 1, nil, 0, nil) == 0
    }
    guard watch(input, EVFILT_READ),
          watch(watched, EVFILT_VNODE, EV_CLEAR, UInt32(NOTE_WRITE | NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE)) else { return 1 }

    let path = ChatChannel.socket(in: folder)
    var frames = ChatFrames(), chats = ChatSet()
    var app: Int32 = -1
    var tried: ino_t?  // the socket of the last attempt, so a refusal isn't repeated at once
    defer { if app >= 0 { close(app) } }

    func leave() {
      if app >= 0 { close(app) }
      app = -1
    }
    func send(_ bytes: [UInt8]) {
      if Darwin.send(app, bytes, bytes.count, 0) != bytes.count { leave() }  // a new connection starts from nothing
    }
    func join(again: Bool = false) {
      guard app < 0, ChatChannel.isPrivateFolder(folder), let socket = ChatChannel.socketID(path), again || socket != tried else { return }
      tried = socket
      guard let fd = ChatChannel.open(path, with: { connect($0, $1, $2) }) else { return }
      guard isApp(fd), watch(fd, EVFILT_READ) else { close(fd); return }
      app = fd
      send(ChatFrames.frame(Array(browser.rawValue.utf8)) + chats.open.values.flatMap { ChatFrames.frame($0.bytes) })
    }

    join()
    var room = [UInt8](repeating: 0, count: 4096)
    while true {
      var event = kevent()
      guard kevent(events, nil, 0, &event, 1, nil) == 1 else {
        if errno == EINTR { continue }
        return 1
      }
      if event.filter == Int16(EVFILT_VNODE) {
        guard event.fflags & UInt32(NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE) == 0 else { return 0 }
        join()
      } else if event.ident == UInt(input) {
        let count = read(input, &room, room.count)
        if count < 0, errno == EINTR || errno == EAGAIN { continue }
        guard count > 0 else { return count == 0 ? 0 : 1 }
        frames.add(room.prefix(count))
        var changes: [UInt8] = []
        do {
          while let bytes = try frames.next() {
            guard let message = ChatMessage(bytes, now: time(nil)) else { return 1 }
            if chats.apply(message) { changes += ChatFrames.frame(message.bytes) }
          }
        } catch { return 1 }
        if changes.isEmpty { continue }
        if app >= 0 { send(changes) } else { join(again: true) }
      } else if app >= 0, event.ident == UInt(app) {
        leave()  // the app never sends anything, so this is its end
        join()
      }
    }
  }
}
