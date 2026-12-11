import AppKit
import ClipCore

/// Feed time column and the details' Where / Source URL row (owner, round 4).
/// - The feed has no day headings, so each row's time column must say when on its own: the time
///   today, "Yesterday", the weekday for the rest of the last week, then a short date ("2 Dec"),
///   with the year when it isn't this year. Fixed calendar, time zone and locale.
/// - `ClipLocation.resolve` picks a copied file's path or a web clip's page URL from synthetic
///   representations, and skips a plain copied link (its URL is its own content).
@main
@MainActor
enum LibraryTimeColumnAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() {
    do {
      try verifyTimeColumn()
      try verifyLocation()
      print("Library time column and Where / Source URL passed.")
    } catch {
      print("Library time column probe failed: \(error)")
      exit(1)
    }
  }

  static func expect(_ actual: String, _ expected: String, _ what: String) throws {
    guard actual == expected else { throw Failure(description: "\(what): got “\(actual)”, expected “\(expected)”") }
  }

  static func verifyTimeColumn() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/London")!
    let gb = Locale(identifier: "en_GB")
    let us = Locale(identifier: "en_US")
    // Friday 11 December 2026, 10:00.
    let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 10))!
    func day(_ month: Int, _ dayOfMonth: Int, year: Int = 2026, hour: Int = 9, minute: Int = 0) -> Date {
      calendar.date(from: DateComponents(year: year, month: month, day: dayOfMonth, hour: hour, minute: minute))!
    }
    func text(_ date: Date, _ locale: Locale = gb) -> String {
      LibraryViewModel.timeColumnText(for: date, now: now, calendar: calendar, locale: locale)
    }
    try expect(text(day(12, 11, hour: 0, minute: 5)), "00:05", "Just after midnight today")
    try expect(text(day(12, 11, hour: 9, minute: 41)), "09:41", "This morning")
    try expect(text(day(12, 10, hour: 23)), "Yesterday", "Late yesterday")
    try expect(text(day(12, 10, hour: 0)), "Yesterday", "Early yesterday (calendar day, not 24 hours)")
    try expect(text(day(12, 9)), "Wednesday", "Two days ago")
    try expect(text(day(12, 5)), "Saturday", "Six days ago")
    try expect(text(day(12, 4)), "4 Dec", "A week ago")
    try expect(text(day(1, 2)), "2 Jan", "Earlier this year")
    try expect(text(day(11, 17, year: 2025)), "17 Nov 2025", "Last year")
    // The locale's order.
    try expect(text(day(12, 4), us), "Dec 4", "US order")
    try expect(text(day(11, 17, year: 2025), us), "Nov 17, 2025", "US order with year")
    let usTime = text(day(12, 11, hour: 9, minute: 41), us)
    guard usTime.hasPrefix("9:41"), usTime.hasSuffix("AM") else {
      throw Failure(description: "US time today: got “\(usTime)”, expected 9:41 AM")
    }
  }

  static func verifyLocation() throws {
    func rep(_ type: String, _ text: String) -> Representation { Representation(type: type, data: Data(text.utf8)) }
    let present: (URL) -> Bool = { _ in true }
    let missing: (URL) -> Bool = { _ in false }

    let file = ClipLocation.resolve(
      [rep(PasteboardTypes.fileURL, "file:///Users/example/Documents/Report.pdf"), rep(PasteboardTypes.plainText, "Report.pdf")],
      title: "Report.pdf", fileExists: missing)
    guard let file, file.kind == .file, file.url.path == "/Users/example/Documents/Report.pdf", !file.exists else {
      throw Failure(description: "a copied file should resolve to Where with its path, marked missing")
    }
    guard ClipLocation.resolve([rep(PasteboardTypes.fileURL, "file:///Users/example/a.txt")], title: "a.txt", fileExists: present)?.exists == true else {
      throw Failure(description: "an existing file should be marked present")
    }

    let web = ClipLocation.resolve(
      [rep(PasteboardTypes.plainText, "Some words"), rep("org.chromium.source-url", "https://example.org/page")],
      title: "Some words", fileExists: present)
    guard let web, web.kind == .web, web.url.absoluteString == "https://example.org/page" else {
      throw Failure(description: "a web clip with a source URL should resolve to Source URL")
    }
    // A copied link: its public.url is the clip itself, not a source.
    let link = ClipLocation.resolve(
      [rep(PasteboardTypes.plainText, "https://example.org/x"), rep("public.url", "https://example.org/x")],
      title: "https://example.org/x", fileExists: present)
    guard link == nil else { throw Failure(description: "a copied link should have no Source URL") }
    // Only web pages open from the row.
    let script = ClipLocation.resolve(
      [rep(PasteboardTypes.plainText, "x"), rep("org.chromium.source-url", "javascript:alert(1)")],
      title: "x", fileExists: present)
    guard script == nil else { throw Failure(description: "a non-http source URL should be ignored") }

    // Decided from the summary alone: a plain text clip has none, so nothing is read for it.
    func summary(_ types: [String]) throws -> ItemSummary {
      let json: [String: Any] = [
        "id": ["rawValue": "synthetic"], "panel": Panel.text.rawValue, "title": "Synthetic",
        "isPinned": false, "firstCopiedAt": 0.0, "lastCopiedAt": 0.0, "numberOfCopies": 1, "representationTypes": types,
      ]
      return try JSONDecoder().decode(ItemSummary.self, from: JSONSerialization.data(withJSONObject: json))
    }
    guard try !ClipLocation.mayExist(for: summary([PasteboardTypes.plainText])),
          try ClipLocation.mayExist(for: summary([PasteboardTypes.plainText, "org.chromium.source-url"])),
          try ClipLocation.mayExist(for: summary([PasteboardTypes.fileURL])) else {
      throw Failure(description: "mayExist should follow the summary's representation types")
    }
  }
}
