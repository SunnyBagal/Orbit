import AppKit
import ClipCore

/// Feed day groups (owner, round 3): one group per calendar day, titled Today, Yesterday, the
/// weekday for the rest of the last week, then the date ("2 December"), with the year when it
/// isn't this year. Fixed calendar, time zone and locale, so the probe is deterministic.
@main
@MainActor
enum LibraryDayGroupsAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() {
    do {
      try verify()
      print("Library day groups: Today, Yesterday, weekdays, dates and year passed.")
    } catch {
      print("Library day groups probe failed: \(error)")
      exit(1)
    }
  }

  static func expect(_ actual: String, _ expected: String, _ what: String) throws {
    guard actual == expected else { throw Failure(description: "\(what): got “\(actual)”, expected “\(expected)”") }
  }

  static func verify() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/London")!
    let locale = Locale(identifier: "en_GB")
    // Friday 11 December 2026, 10:00.
    let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 10))!
    func day(_ month: Int, _ dayOfMonth: Int, year: Int = 2026, hour: Int = 9) -> Date {
      calendar.date(from: DateComponents(year: year, month: month, day: dayOfMonth, hour: hour))!
    }
    func title(_ date: Date) -> String {
      LibraryViewModel.dayTitle(for: date, now: now, calendar: calendar, locale: locale)
    }
    try expect(title(day(12, 11, hour: 0)), "Today", "Midnight today")
    try expect(title(day(12, 10, hour: 23)), "Yesterday", "Late yesterday")
    try expect(title(day(12, 9)), "Wednesday", "Two days ago")
    try expect(title(day(12, 5)), "Saturday", "Six days ago")
    try expect(title(day(12, 4)), "4 December", "A week ago")
    try expect(title(day(12, 2)), "2 December", "Older this year")
    try expect(title(day(11, 17, year: 2025)), "17 November 2025", "Last year")

    // Groups follow calendar days, not 24-hour windows, and keep the feed's order.
    let times = [day(12, 11, hour: 1), day(12, 10, hour: 23), day(12, 10, hour: 1), day(12, 9), day(12, 2), day(12, 2, hour: 8)]
    // ItemSummary has no public initializer: build synthetic summaries through Codable.
    let items: [ItemSummary] = try times.enumerated().map { index, time in
      let json: [String: Any] = [
        "id": ["rawValue": "synthetic-\(index)"], "panel": Panel.text.rawValue, "title": "Synthetic \(index)",
        "isPinned": false, "firstCopiedAt": time.timeIntervalSinceReferenceDate,
        "lastCopiedAt": time.timeIntervalSinceReferenceDate, "numberOfCopies": 1, "representationTypes": [String](),
      ]
      return try JSONDecoder().decode(ItemSummary.self, from: JSONSerialization.data(withJSONObject: json))
    }
    let groups = LibraryViewModel.dayGroups(items, now: now, calendar: calendar, locale: locale)
    let shape = groups.map { "\($0.title):\($0.items.count)" }.joined(separator: ", ")
    try expect(shape, "Today:1, Yesterday:2, Wednesday:1, 2 December:2", "Group shape")
    guard Set(groups.map(\.id)).count == groups.count else { throw Failure(description: "Duplicate group ids") }
  }
}
