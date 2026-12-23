import Darwin
import Security

/// A browser that may start the helper. Its raw value is the helper's first message to the app.
enum ChatBrowser: String, CaseIterable, Sendable {
  case ardia, brave

  /// Its main program, signed by its maker.
  var requirement: String {
    switch self {
    case .ardia: ChatChannel.requirement("com.ardia.browser", team: "U5L5T3NGVV")
    case .brave: ChatChannel.requirement("com.brave.Browser", team: "KL8N8XSYF4")
    }
  }
}

/// The private way from the helper to the app: one socket in a folder only this person can open.
/// The checks are AgentChannel's, plus the signature of the program at the other end.
enum ChatChannel {
  // Internal addresses, not names people see. They stay when the product's name changes.
  static let name = "com.sunnybagal.orbit.chats"  // the extension, the registration file and the helper's signature
  static let app = "com.sunnybagal.orbit"
  static let origin = "chrome-extension://knpoejacbomhehgdoejkffgljdofniak/"

  /// From the user database, not from an environment variable the browser could pass on.
  static var folder: String? {
    guard let user = getpwuid(getuid()), let home = user.pointee.pw_dir else { return nil }
    return String(cString: home) + "/Library/Application Support/" + name
  }

  static func socket(in folder: String) -> String { folder + "/app.sock" }

  static func isPrivateFolder(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0 && info.st_uid == getuid()
      && info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o077 == 0
  }

  /// The socket's file number, or nil if there's no private socket of ours there.
  static func socketID(_ path: String) -> ino_t? {
    var info = stat()
    guard lstat(path, &info) == 0, info.st_uid == getuid(),
          info.st_mode & S_IFMT == S_IFSOCK, info.st_mode & 0o077 == 0 else { return nil }
    return info.st_ino
  }

  /// A new socket that is bound or connected to the path. It never waits and never raises SIGPIPE.
  static func open(_ path: String, type: Int32 = SOCK_STREAM, with join: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32? {
    var address = sockaddr_un()
    let name = path.utf8CString
    guard name.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { room in name.withUnsafeBytes { room.copyMemory(from: $0) } }
    let fd = Darwin.socket(AF_UNIX, type, 0)
    guard fd >= 0 else { return nil }
    prepare(fd)
    let joined = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { join(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard joined == 0 else { close(fd); return nil }
    return fd
  }

  static func prepare(_ fd: Int32) {
    var on: Int32 = 1, room: Int32 = 64 * 1024  // holds every chat of a connection at once
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    _ = fcntl(fd, F_SETFL, O_NONBLOCK)
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &room, 4)
  }

  // MARK: Who is at the other end

  static func requirement(_ identifier: String, team: String) -> String {
    "identifier \"\(identifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
  }

  /// True only for a program signed by the same team as this one. A build without a team trusts nobody.
  static func isOurs(_ fd: Int32, _ identifier: String) -> Bool {
    guard let team = ownTeam, let peer = peer(fd) else { return false }
    return matches(peer, requirement(identifier, team: team))
  }

  static func peer(_ fd: Int32) -> SecCode? {
    var token = audit_token_t()
    var size = socklen_t(MemoryLayout<audit_token_t>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
          size == MemoryLayout<audit_token_t>.size else { return nil }
    let bytes = withUnsafeBytes(of: &token) { CFDataCreate(nil, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    return bytes.flatMap { program(kSecGuestAttributeAudit, $0) }
  }

  /// The browser that started this process, if it is one we know and it's still there.
  static func parent() -> ChatBrowser? {
    let id = getppid()
    guard id > 1, let code = program(id),
          let browser = ChatBrowser.allCases.first(where: { matches(code, $0.requirement) }),
          getppid() == id else { return nil }
    return browser
  }

  static func program(_ id: pid_t) -> SecCode? {
    var id = id
    return CFNumberCreate(nil, .sInt32Type, &id).flatMap { program(kSecGuestAttributePid, $0) }
  }

  static func matches(_ code: SecCode, _ text: String) -> Bool {
    var rule: SecRequirement?
    guard let text = CFStringCreateWithCString(nil, text, CFStringBuiltInEncodings.UTF8.rawValue),
          SecRequirementCreateWithString(text, [], &rule) == errSecSuccess, let rule else { return false }
    return SecCodeCheckValidity(code, [], rule) == errSecSuccess
  }

  private static func program(_ key: CFString, _ value: CFTypeRef) -> SecCode? {
    guard let query = CFDictionaryCreateMutable(nil, 1, nil, nil) else { return nil }
    return withExtendedLifetime((key, value)) {
      CFDictionarySetValue(query, Unmanaged.passUnretained(key).toOpaque(), Unmanaged.passUnretained(value).toOpaque())
      var code: SecCode?
      return SecCodeCopyGuestWithAttributes(nil, query, [], &code) == errSecSuccess ? code : nil
    }
  }

  private static let ownTeam: String? = {
    var code: SecCode?, file: SecStaticCode?, found: CFDictionary?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
          SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
          SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &found) == errSecSuccess,
          let found, let value = CFDictionaryGetValue(found, Unmanaged.passUnretained(kSecCodeInfoTeamIdentifier).toOpaque())
    else { return nil }
    let team = Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue()
    var room = [CChar](repeating: 0, count: 32)
    guard CFStringGetCString(team, &room, room.count, CFStringBuiltInEncodings.UTF8.rawValue) else { return nil }
    let text = String(decoding: room.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    return text.count == 10 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) } ? text : nil
  }()
}
