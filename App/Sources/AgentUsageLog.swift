import Foundation

/// Tokens per day and provider, for 30 days. The file holds a day, a name and a count, and nothing else.
struct AgentUsageLog {
  private struct Entry: Codable { let day, provider: String; var tokens: Int }
  static let days = 30

  private let file: URL?
  private let calendar: Calendar
  private var entries: [Entry] = []
  private var saved = Date.distantPast
  private var isChanged = false
  /// Where the writing happens: at once, or in order on a queue.
  typealias Write = @Sendable (@escaping @Sendable () -> Void) -> Void
  private let write: Write

  init(_ file: URL?, calendar: Calendar = .current, write: @escaping Write = { $0() }) {
    (self.file, self.calendar, self.write) = (file, calendar, write)
    guard let file, let data = try? Data(contentsOf: file), data.count < 1 << 20, let old = try? JSONDecoder().decode([Entry].self, from: data) else { return }
    entries = old.filter { date($0.day) != nil && $0.provider.count <= 40 && (1...1_000_000_000_000_000).contains($0.tokens) }
  }

  func usage(at now: Date) -> [AgentUsageDay] {
    let first = first(now)
    return entries.filter { $0.day >= first }.compactMap { entry in date(entry.day).map { AgentUsageDay(day: $0, provider: entry.provider, tokens: entry.tokens) } }
      .sorted { ($0.day, $0.provider) < ($1.day, $1.provider) }
  }

  mutating func add(_ tokens: Int, _ provider: String, at now: Date) {
    guard tokens > 0 else { return }
    let today = name(now)
    if let i = entries.firstIndex(where: { $0.day == today && $0.provider == provider }) { entries[i].tokens += tokens } else {
      entries.append(Entry(day: today, provider: provider, tokens: tokens))
    }
    isChanged = true
    if now >= saved + 60 || now < saved { save(at: now) }
  }

  /// Nothing older than 30 days stays in the file, also when no new count comes.
  mutating func trim(at now: Date) {
    let first = first(now)
    guard entries.contains(where: { $0.day < first }) else { return }
    isChanged = true
    save(at: now)
  }

  /// At most once a minute, and when the sources close.
  mutating func save(at now: Date) {
    guard isChanged, let file else { return }
    (isChanged, saved) = (false, now)
    let first = first(now)
    entries.removeAll { $0.day < first }
    let entries = entries
    write {
      mkdir(file.deletingLastPathComponent().path, 0o700)
      guard let data = try? JSONEncoder().encode(entries), (try? data.write(to: file, options: .atomic)) != nil else { return }
      chmod(file.path, 0o600)
    }
  }

  private func first(_ now: Date) -> String { name(calendar.date(byAdding: .day, value: 1 - Self.days, to: now) ?? now) }

  /// 2026-12-23, which also sorts by time.
  private func name(_ date: Date) -> String {
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
  }

  private func date(_ name: String) -> Date? {
    let parts = name.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3, let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])), self.name(date) == name else { return nil }
    return date
  }
}
