import Darwin

/// The helper Claude Code's hooks start (ClaudeHelper/main.swift is only the call). It passes on a few facts and
/// goes. Only for a permission request does it stay, until the app answers or goes, or Claude Code goes.
/// It saves and logs nothing, and unless the person answered in the app it writes nothing, so Claude Code asks as usual.
enum ClaudeHelper {
  /// `orbit-hook`, or `orbit-status` with the status line the person had before.
  static func run(arguments: [String], folder: String?, input: Int32 = 0, output: Int32 = 1, started: () -> UInt64? = { birth(getpid()) },
                  isAttended: () -> Bool = { ClaudeHelper.isAttended }, isApp: (Int32) -> Bool = { ChatChannel.isOurs($0, ChatChannel.app) }) {
    let mode = arguments.dropFirst().first
    if mode == "orbit-status" { return status(then: arguments.dropFirst(2).first, folder, input) }
    guard mode == "orbit-hook" else { return }
    let folder = folder.flatMap { ChatChannel.isPrivateFolder($0) ? $0 : nil }
    var room = [UInt8](repeating: 0, count: 64 * 1024)
    func more() -> [UInt8] {
      while true {
        let count = read(input, &room, room.count)
        if count < 0, errno == EINTR { continue }
        return count > 0 ? Array(room.prefix(count)) : []
      }
    }
    // Grok runs Claude Code's hooks too, and those aren't Claude Code's sessions.
    guard getenv("GROK_SESSION_ID") == nil, let folder, ChatChannel.socketID(ClaudeChannel.notes(in: folder)) != nil,
          let me = started(), let parent = birth(getppid()) else {
      while !more().isEmpty {} // the app is away; Claude Code still expects its input to be read
      return
    }
    let project = getenv("CLAUDE_PROJECT_DIR").map { String(cString: $0) }
    guard var message = try? ClaudeInput.hook(ClaudeInput(more), at: me, pid: getppid(), birth: parent, project: project) else {
      while !more().isEmpty {}
      return
    }
    guard message.event == .asks else { return note(message, folder) }
    guard isAttended() else { return }
    if message.rule?.place == .localSettings { message.reach = reach(project) }
    ask(message, folder, output, isApp)
  }

  /// Whether a person can answer in the terminal. In every other run, as with `claude -p` or the Agent SDK, no question
  /// stands beside Orbit's, and Claude Code would wait for this helper alone. The word isn't documented: it was found by
  /// trying, and has to be tried again with each new version (docs/agent-session.md).
  static var isAttended: Bool { getenv("CLAUDE_CODE_SESSION_ATTENDED").map { String(cString: $0) } == "1" }

  /// Who shares the project's settings. Nil when it isn't sure, as in a Git submodule.
  /// The app doesn't look itself: reading a file in some folders would make macOS ask the person.
  static func reach(_ project: String?) -> ClaudeReach? {
    guard let project, let whole = realpath(project, nil) else { return nil }
    defer { free(whole) }
    var place = String(cString: whole)
    while true {
      var info = stat()
      let git = (place == "/" ? "" : place) + "/.git"
      if lstat(git, &info) == 0 {
        if info.st_mode & S_IFMT == S_IFDIR { return .repository }
        guard info.st_mode & S_IFMT == S_IFREG, let file = fopen(git, "r") else { return nil }
        defer { fclose(file) }
        var line = [CChar](repeating: 0, count: 5000)
        guard fgets(&line, 5000, file) != nil else { return nil }
        return strncmp(line, "gitdir: ", 8) == 0 && strstr(line, "/.git/worktrees/") != nil ? .repository : nil
      }
      guard errno == ENOENT else { return nil }
      if place == "/" { return .folder }
      // By bytes: a sign that joins the slash would hide it from Swift.
      let end = place.utf8.lastIndex(of: UInt8(ascii: "/")) ?? place.startIndex
      place = end == place.startIndex ? "/" : String(decoding: place.utf8[..<end], as: UTF8.self)
    }
  }

  /// Leaves a note for the app's next look. If there's no room or nobody there, it's lost: never wait.
  private static func note(_ message: ClaudeMessage, _ folder: String) {
    let bytes = message.bytes
    guard bytes.count <= ClaudeMessage.noteLimit,
          let fd = ChatChannel.open(ClaudeChannel.notes(in: folder), type: SOCK_DGRAM, with: { connect($0, $1, $2) }) else { return }
    send(fd, bytes, bytes.count, 0)
    close(fd)
  }

  private static func ask(_ message: ClaudeMessage, _ folder: String, _ output: Int32, _ isApp: (Int32) -> Bool) {
    let path = ClaudeChannel.requests(in: folder), bytes = message.bytes, events = kqueue()
    guard bytes.count <= ClaudeMessage.askLimit, events >= 0, ChatChannel.socketID(path) != nil,
          let fd = ChatChannel.open(path, with: { connect($0, $1, $2) }), isApp(fd) else { return }
    func watch(_ id: UInt, _ filter: Int32, _ notes: UInt32 = 0) -> Bool {
      var event = kevent(ident: id, filter: Int16(filter), flags: UInt16(EV_ADD), fflags: notes, data: 0, udata: nil)
      return kevent(events, &event, 1, nil, 0, nil) == 0
    }
    let frame = withUnsafeBytes(of: UInt32(bytes.count).littleEndian, Array.init) + bytes
    guard watch(UInt(fd), EVFILT_READ), watch(UInt(message.pid), EVFILT_PROC, NOTE_EXIT),
          getppid() == message.pid, send(fd, frame, frame.count, 0) == frame.count else { return }
    var event = kevent()
    while kevent(events, nil, 0, &event, 1, nil) != 1 { if errno != EINTR { return } }
    var answer = [UInt8](repeating: 0, count: 2)
    guard event.filter == Int16(EVFILT_READ), read(fd, &answer, 2) == 1,
          let words = ClaudeAnswer(rawValue: answer[0])?.words(message.rule) else { return }
    _ = write(output, words, words.count)
  }

  // MARK: The status line

  /// Notes the numbers, then becomes the person's own status line, with the same input.
  private static func status(then command: String?, _ folder: String?, _ input: Int32) {
    var bytes: [UInt8] = [], room = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
      let count = read(input, &room, room.count)
      if count < 0, errno == EINTR { continue }
      guard count > 0 else { break }
      bytes += room.prefix(count)
    }
    if let folder, ChatChannel.isPrivateFolder(folder), ChatChannel.socketID(ClaudeChannel.notes(in: folder)) != nil,
       let me = birth(getpid()), let parent = birth(getppid()),
       let message = try? ClaudeInput.status(ClaudeInput(bytes), at: me, pid: getppid(), birth: parent) {
      note(message, folder)
    }
    guard let command else { return }
    var ends: [Int32] = [0, 0], size = Int32(clamping: bytes.count + 4096)
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { return }
    setsockopt(ends[1], SOL_SOCKET, SO_SNDBUF, &size, 4)
    setsockopt(ends[0], SOL_SOCKET, SO_RCVBUF, &size, 4)
    _ = fcntl(ends[1], F_SETFL, O_NONBLOCK) // a status line that never reads must not stop here
    let sent = max(0, write(ends[1], bytes, bytes.count))
    _ = fcntl(ends[1], F_SETFD, FD_CLOEXEC)
    dup2(ends[0], 0)
    close(ends[0])
    var list = ["sh", "-c", command].map { strdup($0) } + [nil]
    if sent == bytes.count { execv("/bin/sh", &list) }
    else { feed(&list, bytes[sent...], ends[1]) }
  }

  /// For more than macOS holds in a socket, which is 8 MB: stays to hand over the rest while the status line runs.
  private static func feed(_ list: inout [UnsafeMutablePointer<CChar>?], _ rest: ArraySlice<UInt8>, _ end: Int32) {
    var child: pid_t = 0, yes: Int32 = 1, result: Int32 = 0, rest = rest
    guard posix_spawn(&child, "/bin/sh", nil, nil, &list, environ) == 0 else { return }
    close(0) // only the status line reads now, so a write fails once it's gone
    setsockopt(end, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4)
    _ = fcntl(end, F_SETFL, 0)
    while !rest.isEmpty {
      let count = rest.withUnsafeBytes { write(end, $0.baseAddress, $0.count) }
      if count < 0, errno == EINTR { continue }
      guard count > 0 else { break }
      rest = rest.dropFirst(count)
    }
    close(end)
    while waitpid(child, &result, 0) < 0, errno == EINTR {}
    exit(result & 0x7f == 0 ? result >> 8 & 0xff : 1)
  }

  /// When a process of this person started, in microseconds since the epoch.
  static func birth(_ pid: pid_t) -> UInt64? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == getuid() else { return nil }
    return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
  }
}

/// The app's one-byte answer, and what Claude Code is told for it.
enum ClaudeAnswer: UInt8, Sendable {
  case deny = 1, always, allow

  /// Nil when it can't be said. An allow never changes the request, and Always adds only the rule that came with it.
  func words(_ rule: ClaudeRule?) -> [UInt8]? {
    let decision: String
    switch self {
    case .deny: decision = #""behavior":"deny","message":"The person said no to this request.""#
    case .allow: decision = #""behavior":"allow""#
    case .always:
      guard let rule else { return nil }
      let place = switch rule.place {
      case .session: "session"
      case .localSettings: "localSettings"
      case .projectSettings: "projectSettings"
      case .userSettings: "userSettings"
      }
      decision = #""behavior":"allow","updatedPermissions":[{"type":"addRules","rules":[{"toolName":\#(Self.quoted(rule.tool)),"#
        + #""ruleContent":\#(Self.quoted(rule.content))}],"behavior":"allow","destination":"\#(place)"}]"#
    }
    return Array((#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"# + decision + "}}}\n").utf8)
  }

  private static func quoted(_ text: String) -> String {
    var out = "\""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\"", "\\": out += "\\"; out.unicodeScalars.append(scalar)
      case ..<" ":
        let digits = String(scalar.value, radix: 16)
        out += "\\u" + String(repeating: "0", count: 4 - digits.count) + digits
      default: out.unicodeScalars.append(scalar)
      }
    }
    return out + "\""
  }
}
