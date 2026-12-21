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
  // Only a separately connected session may act on these capabilities.
  var session, reply: UUID?
  var open: Bool?

  var tokens: Int? {
    guard let input, let output else { return nil }
    return input + output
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
      && [turnStarted, periodStarted, resets].compactMap { $0 }.allSatisfy { (0...32_503_680_000).contains($0) }
      && (plan?.count ?? 0) <= 24 && (0...(plan?.count ?? 0)).contains(completed ?? 0)
  }
}

enum AgentSpan: String, CaseIterable {
  case day = "1 day", week = "1 week", month = "1 month", year = "1 year"
  var count: Int { switch self { case .day: 24; case .week: 7; case .month: 30; case .year: 12 } }
  var unit: Calendar.Component { switch self { case .day: .hour; case .week, .month: .day; case .year: .month } }
}

struct AgentChart {
  let labels: [String]
  let starts: [Date]
  var series: [(name: String, values: [Int])] = []
  var previous = 0
  var hasPrevious = false
  var bars: [Int] { labels.indices.map { i in series.reduce(0) { $0 + $1.values[i] } } }
  var total: Int { bars.reduce(0, +) }
}

/// Bin only increases in each watch's cumulative counters. The first observation
/// belongs to its observation time. Keep no prompts, file paths or raw events.
struct AgentLedger {
  private struct Counts {
    var high = 0
    var hours: [Date: Int] = [:]
    var days: [Date: Int] = [:]
    var months: [Date: Int] = [:]
  }
  private var counts: [UUID: Counts] = [:]
  private var costs: [UUID: Counts] = [:]
  private(set) var details: [UUID: AgentDetails] = [:]
  private(set) var updated: [UUID: Date] = [:]

  mutating func keep(_ ids: Set<UUID>) {
    for id in updated.keys where !ids.contains(id) {
      counts[id] = nil
      costs[id] = nil
      updated[id] = nil
      details[id] = nil
    }
  }

  mutating func record(_ s: WatchSession, _ value: AgentDetails?, at date: Date) {
    guard s.agent != nil, value?.valid != false else { return }
    details[s.id] = value
    updated[s.id] = date
    if let total = value?.tokens { Self.increment(total, at: date, in: &counts[s.id, default: Counts()]) }
    if let usd = value?.estimatedCostUSD {
      Self.increment(Int((usd * 1_000_000).rounded()), at: date, in: &costs[s.id, default: Counts()])
    }
  }

  private static func increment(_ total: Int, at date: Date, in c: inout Counts) {
    let cal = Calendar.current
    let delta = total - c.high
    guard delta >= 0 else { return }
    c.high = total
    func add(_ unit: Calendar.Component, _ maxCount: Int, to buckets: inout [Date: Int]) {
      guard let start = cal.dateInterval(of: unit, for: date)?.start else { return }
      buckets[start, default: 0] += delta
      if buckets.count > maxCount, let oldest = buckets.keys.min() { buckets[oldest] = nil }
    }
    add(.hour, 48, to: &c.hours)
    add(.day, 60, to: &c.days)
    add(.month, 24, to: &c.months)
  }

  func chart(_ sessions: [WatchSession], span: AgentSpan, now: Date) -> AgentChart {
    chart(sessions, span: span, now: now, source: counts)
  }

  /// Integer millionths of a US dollar. No series means the provider supplied no estimate.
  func costChart(_ sessions: [WatchSession], span: AgentSpan, now: Date) -> AgentChart {
    chart(sessions, span: span, now: now, source: costs)
  }

  private func chart(_ sessions: [WatchSession], span: AgentSpan, now: Date, source: [UUID: Counts]) -> AgentChart {
    let cal = Calendar.current
    let last = cal.dateInterval(of: span.unit, for: now)?.start ?? now
    let starts = ((1 - span.count)...0).map { cal.date(byAdding: span.unit, value: $0, to: last) ?? last }
    let previous = cal.date(byAdding: span.unit, value: -span.count, to: starts[0]) ?? starts[0]
    let labels = starts.map { date in
      switch span {
      case .day: return date.formatted(.dateTime.hour())
      case .week: return date.formatted(.dateTime.weekday(.abbreviated))
      case .month: return date.formatted(.dateTime.day())
      case .year: return date.formatted(.dateTime.month(.abbreviated))
      }
    }
    var chart = AgentChart(labels: labels, starts: starts)
    var seen: Set<UUID> = []
    for session in sessions {
      guard seen.insert(session.id).inserted, let name = session.agent, let c = source[session.id] else { continue }
      let buckets = span == .day ? c.hours : span == .year ? c.months : c.days
      for (stamp, amount) in buckets where stamp >= previous && stamp < starts[0] {
        chart.hasPrevious = true
        chart.previous += amount
      }
      guard starts.contains(where: { buckets[$0] != nil }) else { continue }
      let index = chart.series.firstIndex { $0.name == name } ?? chart.series.count
      if index == chart.series.count { chart.series.append((name, Array(repeating: 0, count: span.count))) }
      for i in starts.indices { chart.series[index].values[i] += buckets[starts[i]] ?? 0 }
    }
    chart.series.sort { $0.values.reduce(0, +) > $1.values.reduce(0, +) }
    return chart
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
