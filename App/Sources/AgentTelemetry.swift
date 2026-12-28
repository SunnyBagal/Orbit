import Foundation
import Darwin

/// Explicit, opt-in telemetry only. Never encoded into WorkspaceRecord.
struct AgentDetails: Decodable, Equatable, Sendable {
  var title, project, model, action, summary: String?
  var input, output, cache, context, contextUsed: Int?
  var rate: Double?
  var turnStarted: Int?
  var plan: [String]?
  var completed: Int?
  var remaining: Int?
  var period: String?
  var periodStarted, resets: Int?
  var estimatedCostUSD: Double?
  /// The agent's process ID and its start in whole Unix seconds. Both together tell which agent this is.
  var process, processStarted: Int?
  // Only a separately connected session may act on these capabilities.
  var session, reply: UUID?
  var open: Bool?
  /// Why it waits, when that is no request Orbit has. Only a connected agent's adapter says so.
  var waits: Waits?
  enum Waits: String, Decodable, Sendable { case failed, elsewhere } // elsewhere: it asks what only its own app can answer

  var tokens: Int? {
    guard let input, let output else { return nil }
    return input + output
  }

  /// One provider's own snapshot. An expired percentage never carries into the next window.
  func remaining(at now: Date) -> Int? {
    let stamp = Int(now.timeIntervalSince1970)
    guard resets.map({ $0 > stamp }) ?? true, periodStarted.map({ $0 <= stamp }) ?? true else { return nil }
    return remaining
  }

  var valid: Bool {
    let lines = [title, project, model, action, summary, period].compactMap { $0 } + (plan ?? [])
    if let periodStarted, let resets, periodStarted >= resets { return false }
    guard (0...1_000_000).contains(estimatedCostUSD ?? 0) else { return false }
    return lines.allSatisfy { !$0.isEmpty && $0.count <= 160 && !$0.unicodeScalars.contains {
      CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ||
      (0x202A...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value)
    } } && [input, output, cache, context, contextUsed].compactMap { $0 }.allSatisfy { (0...1_000_000_000_000).contains($0) }
      && context != 0 && (0...100).contains(remaining ?? 0)
      && (0...1_000_000).contains(rate ?? 0)
      && (1...Int(Int32.max)).contains(process ?? 1)
      && [turnStarted, periodStarted, resets, processStarted].compactMap { $0 }.allSatisfy { (0...32_503_680_000).contains($0) }
      && (plan?.count ?? 0) <= 24 && (0...(plan?.count ?? 0)).contains(completed ?? 0)
  }
}

/// The latest report of each watch, in memory only. Keep no prompts, file paths or raw events.
struct AgentLedger {
  private(set) var details: [UUID: AgentDetails] = [:]
  private(set) var updated: [UUID: Date] = [:]
  private(set) var commands: [UUID: [AgentCommand]] = [:]

  /// False when they are what was known.
  mutating func record(_ id: UUID, _ value: [AgentCommand]) -> Bool {
    guard commands[id] ?? [] != value else { return false }
    commands[id] = value.isEmpty ? nil : value
    return true
  }

  mutating func keep(_ ids: Set<UUID>) {
    for id in commands.keys where !ids.contains(id) { commands[id] = nil }
    for id in updated.keys where !ids.contains(id) {
      updated[id] = nil
      details[id] = nil
    }
  }

  mutating func record(_ s: WatchSession, _ value: AgentDetails?, at date: Date) {
    guard s.agent != nil, value?.valid != false else { return }
    details[s.id] = value
    updated[s.id] = date
  }
}

/// A user-selected private bridge. No command, URL, PID or destination comes from JSON.
/// The receiving agent validates the live session and consumes each reply nonce once.
struct AgentChannel: Sendable {
  let file: URL
  let session: UUID
  private let directoryID: ino_t
  private let device: dev_t
  private let socketID: ino_t

  init?(_ url: URL, session: UUID) {
    let dir = url.deletingLastPathComponent()
    var info = stat()
    let socket = dir.appendingPathComponent("orbit.sock")
    var endpoint = stat()
    guard url.lastPathComponent == "status.json", url.isFileURL,
          socket.path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path),
          lstat(socket.path, &endpoint) == 0, endpoint.st_uid == getuid(),
          endpoint.st_mode & mode_t(S_IFMT) == mode_t(S_IFSOCK),
          lstat(dir.path, &info) == 0, info.st_uid == getuid(),
          info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), info.st_mode & 0o077 == 0 else { return nil }
    file = url
    self.session = session
    directoryID = info.st_ino
    device = info.st_dev
    socketID = endpoint.st_ino
  }

  func send(text: String?, nonce: UUID?) -> Bool {
    struct Message: Encodable { let session: UUID; let action: String; let reply: UUID?; let text: String? }
    guard let current = Self(file, session: session), current.directoryID == directoryID, current.device == device,
          current.socketID == socketID,
          let signal = WatchSignal.read(file), signal.state == .running || signal.state == .attention,
          let d = signal.details, d.session == session else { return false }
    if let text {
      guard signal.state == .running, nonce != nil, d.reply == nonce,
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 1024 else { return false }
    } else if d.open != true || nonce != nil { return false }
    let message = Message(session: session, action: text == nil ? "open" : "reply", reply: nonce, text: text)
    guard let bytes = try? JSONEncoder().encode(message), bytes.count <= 2048 else { return false }
    let path = file.deletingLastPathComponent().appendingPathComponent("orbit.sock").path
    var addr = sockaddr_un(), info = stat()
    let chars = path.utf8CString
    guard chars.count <= MemoryLayout.size(ofValue: addr.sun_path), lstat(path, &info) == 0,
          info.st_ino == socketID, info.st_uid == getuid(), info.st_mode & mode_t(S_IFMT) == mode_t(S_IFSOCK) else { return false }
    addr.sun_family = sa_family_t(AF_UNIX)
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: chars.map { UInt8(bitPattern: $0) }) }
    let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
    guard fd >= 0 else { return false }
    defer { Darwin.close(fd) }
    return withUnsafePointer(to: &addr) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { destination in
        bytes.withUnsafeBytes { raw in
          guard let base = raw.baseAddress else { return false }
          return Darwin.sendto(fd, base, raw.count, Int32(MSG_DONTWAIT), destination,
                               socklen_t(MemoryLayout<sockaddr_un>.size)) == raw.count
        }
      }
    }
  }
}
