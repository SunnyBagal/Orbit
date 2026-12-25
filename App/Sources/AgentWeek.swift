import AppKit

/// The usual week: how many tokens the agents use in each hour of each weekday, on average over the last thirty days.
/// An hour of the week that hasn't come by since Orbit began to count is unknown, not zero.
/// An hour that came by without a count is 0 in the average, and the page says so.
struct AgentWeek: Equatable {
  struct Slot: Hashable { let day: Int, hour: Int } // rows from the top, 0 to 6, and hours 0 to 23
  private(set) var values: [[Double?]] = Array(repeating: Array(repeating: nil, count: 24), count: 7)
  /// Every known hour, the busiest first.
  private(set) var ranked: [Slot] = []
  private(set) var peak = 0.0, average = 0.0
  private(set) var since = Date()
  private let calendar: Calendar

  /// Nil until an hour was counted.
  init?(_ usage: [AgentUsageHour], now: Date, calendar: Calendar = .current) {
    self.calendar = calendar
    let known = usage.filter { $0.tokens > 0 && $0.hour <= now }
    guard let first = known.map(\.hour).min() else { return nil }
    since = first
    var sums = Array(repeating: Array(repeating: 0.0, count: 24), count: 7), times = sums
    func slot(_ date: Date) -> Slot {
      let part = calendar.dateComponents([.weekday, .hour], from: date)
      return Slot(day: ((part.weekday ?? 1) - calendar.firstWeekday + 7) % 7, hour: part.hour ?? 0)
    }
    // By this calendar's own hours: the first count may come from a zone where they begin at another minute.
    func whole(_ date: Date) -> DateInterval {
      calendar.dateInterval(of: .hour, for: date).flatMap { $0.duration > 0 ? $0 : nil } ?? DateInterval(start: date, duration: 3600)
    }
    var hour = whole(first).start
    while case let end = whole(hour).end, end <= now, end > hour { // at most 721 steps
      let s = slot(hour)
      times[s.day][s.hour] += 1
      hour = end
    }
    // The hour still running isn't a whole one: it shows only where no finished one is known.
    let running = slot(hour), alone = times[running.day][running.hour] == 0
    if alone { times[running.day][running.hour] = 1 }
    for one in known where alone || one.hour < hour { let s = slot(one.hour); sums[s.day][s.hour] += Double(one.tokens) }
    for d in 0..<7 { for h in 0..<24 where times[d][h] > 0 {
      values[d][h] = sums[d][h] / times[d][h]
      ranked.append(Slot(day: d, hour: h))
    } }
    let all = values
    ranked.sort { (all[$0.day][$0.hour] ?? 0, $1.day, $1.hour) > (all[$1.day][$1.hour] ?? 0, $0.day, $0.hour) }
    peak = ranked.first.flatMap { self[$0] } ?? 0
    average = ranked.reduce(0) { $0 + (self[$1] ?? 0) } / Double(ranked.count)
  }

  subscript(_ s: Slot) -> Double? { values[s.day][s.hour] }
  var best: Slot { ranked[0] }
  /// 0 to 1 on the colour scale. Counts differ by thousands of times, so small ones are lifted.
  func heat(_ value: Double) -> CGFloat { peak > 0 ? CGFloat(pow(value / peak, 0.6)) : 0 }

  private func symbol(_ day: Int, _ names: [String]) -> String { names[(day + calendar.firstWeekday - 1) % 7] }
  func short(_ day: Int) -> String { symbol(day, calendar.shortWeekdaySymbols) }
  func letter(_ day: Int) -> String { symbol(day, calendar.veryShortWeekdaySymbols) }
  func long(_ day: Int) -> String { symbol(day, calendar.weekdaySymbols) }
  static func clock(_ hour: Int) -> String { String(format: "%02d:00", hour) }
  static func amount(_ value: Double) -> String { AgentUsageChart.amount(Int(value.rounded())) }
  static func times(_ ratio: Double) -> String { ratio.formatted(.number.precision(.fractionLength(ratio < 10 ? 1 : 0)).locale(Locale(identifier: "en_US"))) + "×" }

  /// The mean of a whole day or hour, and its place among the others.
  func mean(day: Int) -> (value: Double, rank: Int, of: Int)? { place(day, (0..<7).map { d in values[d].compactMap { $0 } }) }
  func mean(hour: Int) -> (value: Double, rank: Int, of: Int)? { place(hour, (0..<24).map { h in values.compactMap { $0[h] } }) }
  private func place(_ i: Int, _ groups: [[Double]]) -> (value: Double, rank: Int, of: Int)? {
    let means = groups.map { $0.isEmpty ? nil : $0.reduce(0, +) / Double($0.count) }
    guard let own = means[i] else { return nil }
    let all = means.compactMap { $0 }
    return (own, all.count { $0 > own } + 1, all.count)
  }

  /// The three hours in a row, on one day, that use the most.
  var busiest: (day: Int, from: Int, value: Double) {
    var top = (day: best.day, from: min(best.hour, 21), value: -1.0)
    for d in 0..<7 { for h in 0...21 {
      let three = values[d][h...(h + 2)].compactMap { $0 }
      if three.count == 3, three.reduce(0, +) / 3 > top.value { top = (d, h, three.reduce(0, +) / 3) }
    } }
    return top
  }
  /// A sentence with its numbers marked by asterisks. Nil until three hours in a row are known.
  var note: String? {
    let top = busiest
    guard top.value > 0, average > 0 else { return nil }
    let end = top.from + 3 == 24 ? "midnight" : "*\(Self.clock(top.from + 3))*"
    return "Busiest on \(long(top.day)) from *\(Self.clock(top.from))* to \(end): *\(Self.amount(top.value))* tokens an hour, *\(Self.times(top.value / average))* the average."
  }
  func spoken(_ s: Slot) -> String {
    "\(long(s.day)) \(Self.clock(s.hour)), " + (self[s].map { "\(Self.amount($0)) tokens" } ?? "not counted yet")
  }
  var spoken: String {
    "Tokens by weekday and hour. Busiest hour \(long(best.day)) \(Self.clock(best.hour)), \(Self.amount(peak)) tokens. Average hour \(Self.amount(average)), with hours that have no count as 0. "
      + (0..<7).compactMap { day in
        (0..<24).filter { (values[day][$0] ?? 0) > 0 }.max { (values[day][$0] ?? 0) < (values[day][$1] ?? 0) }
          .map { "\(long(day)) most at \(Self.clock($0)), \(Self.amount(values[day][$0] ?? 0)). " }
      }.joined()
      + (note?.replacingOccurrences(of: "*", with: "") ?? "")
  }
}
