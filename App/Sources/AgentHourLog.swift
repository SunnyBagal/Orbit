import Foundation

/// Tokens of all agents together in one hour, counted only while one was connected.
struct AgentUsageHour: Equatable, Sendable {
  let hour: Date // its start
  var tokens: Int
}

/// Tokens per hour, for 30 days, beside the file of the days. It holds the start of an hour and a count, and nothing else.
struct AgentHourLog {
  private struct Entry: Codable { let hour: Int; var tokens: Int } // when the hour began on this Mac's clock, in seconds since 1970
  private let file: URL?
  private let calendar: Calendar
  private var entries: [Entry] = []
  private var saved = Date.distantPast
  private var isChanged = false
  private let write: AgentUsageLog.Write

  init(beside days: URL?, calendar: Calendar = .current, write: @escaping AgentUsageLog.Write = { $0() }) {
    (self.calendar, self.write) = (calendar, write)
    file = days?.deletingLastPathComponent().appendingPathComponent("usage-hours.json")
    guard let file, let data = try? Data(contentsOf: file), data.count < 1 << 20, let old = try? JSONDecoder().decode([Entry].self, from: data) else { return }
    entries = old.filter { (0...10_000_000_000).contains($0.hour) && (1...1_000_000_000_000_000).contains($0.tokens) }
  }

  private func hour(_ date: Date) -> Int { Int((calendar.dateInterval(of: .hour, for: date)?.start ?? date).timeIntervalSince1970) }
  private func first(_ now: Date) -> Int { hour(now) - (AgentUsageLog.days * 24 - 1) * 3600 }

  func usage(at now: Date) -> [AgentUsageHour] {
    let first = first(now)
    return entries.filter { $0.hour >= first }.map { AgentUsageHour(hour: Date(timeIntervalSince1970: Double($0.hour)), tokens: $0.tokens) }
      .sorted { $0.hour < $1.hour }
  }

  mutating func add(_ tokens: Int, at now: Date) {
    guard tokens > 0 else { return }
    let this = hour(now)
    if let i = entries.firstIndex(where: { $0.hour == this }) { entries[i].tokens += tokens } else { entries.append(Entry(hour: this, tokens: tokens)) }
    isChanged = true
    if now >= saved + 60 || now < saved { save(at: now) }
  }

  /// Nothing older than 30 days stays in the file, also when no new count comes.
  mutating func trim(at now: Date) {
    let first = first(now)
    guard entries.contains(where: { $0.hour < first }) else { return }
    isChanged = true
    save(at: now)
  }

  /// At most once a minute, and when the sources close.
  mutating func save(at now: Date) {
    guard isChanged, let file else { return }
    (isChanged, saved) = (false, now)
    let first = first(now)
    entries.removeAll { $0.hour < first }
    let entries = entries
    write {
      mkdir(file.deletingLastPathComponent().path, 0o700)
      guard let data = try? JSONEncoder().encode(entries), (try? data.write(to: file, options: .atomic)) != nil else { return }
      chmod(file.path, 0o600)
    }
  }
}
