import Darwin
import Foundation

/// `parity-recorder summarize` (issue 168): the parity log's records grouped into counts that
/// are safe to paste into an issue. A group keeps only `stage`, `uti`, `ours`, `theirs` and a
/// bucketed length delta; the report adds per-stage totals, the record count and the first and
/// last day. Event IDs, hash prefixes, first differing bytes and exact lengths are read to
/// validate a line and then dropped. A line that isn't a valid record is counted, never kept.
/// It reads the log files only; it never opens a store.
public struct LogSummary: Sendable, Equatable {
  public struct Failure: Error, CustomStringConvertible {
    public let reason: String
    public var description: String { reason }
  }

  /// All a summary keeps of a record.
  public struct Key: Hashable, Sendable {
    public let stage: DiffRecord.Stage
    public let uti: String
    public let ours: String
    public let theirs: String
    public let lengthDelta: String
  }

  public struct Group: Equatable, Sendable {
    public let key: Key
    public let count: Int
  }

  /// Groups, largest first (ties in stage order, then by name).
  public let groups: [Group]
  public let recordCount: Int
  public let malformedCount: Int
  public let fileCount: Int
  /// First and last day of the records, `YYYY-MM-DD` in UTC.
  public let firstDay: String?
  public let lastDay: String?

  public func total(_ stage: DiffRecord.Stage) -> Int {
    groups.filter { $0.key.stage == stage }.reduce(0) { $0 + $1.count }
  }

  /// Summarizes the log at `log` and its rotated files (`<name>.1`, `<name>.2`, …).
  public init(log: URL, lockWait: Duration = .seconds(5)) throws {
    try self.init(log: LogDestination(log, excluding: []), lockWait: lockWait)
  }

  public init(log: LogDestination, lockWait: Duration = .seconds(5)) throws {
    var snapshot = try Self.withFiles(log, lockWait: lockWait) { files in
      guard !files.isEmpty else { throw Failure(reason: "no parity log found") }
      return try files.map { try $0.contents() }
    }
    // Release the directory before decoding. Discard each byte buffer as its text takes over.
    var lines: [Substring] = []
    for index in snapshot.indices {
      let text = String(decoding: snapshot[index], as: UTF8.self)
      snapshot[index] = Data()
      lines += text.split(separator: "\n", omittingEmptySubsequences: true)
    }
    self.init(lines: lines, fileCount: snapshot.count)
  }

  public init(lines: [Substring], fileCount: Int = 1) {
    var counts: [Key: Int] = [:]
    var malformed = 0
    var first: Int64?
    var last: Int64?
    for line in lines {
      guard let (key, millis) = Self.parse(line) else {
        malformed += 1
        continue
      }
      counts[key, default: 0] += 1
      first = min(first ?? millis, millis)
      last = max(last ?? millis, millis)
    }
    let order = Dictionary(uniqueKeysWithValues: DiffRecord.Stage.allCases.enumerated().map { ($1, $0) })
    groups = counts.map { Group(key: $0.key, count: $0.value) }.sorted { a, b in
      if a.count != b.count { return a.count > b.count }
      if a.key.stage != b.key.stage { return order[a.key.stage]! < order[b.key.stage]! }
      return [a.key.uti, a.key.ours, a.key.theirs, a.key.lengthDelta]
        .lexicographicallyPrecedes([b.key.uti, b.key.ours, b.key.theirs, b.key.lengthDelta])
    }
    recordCount = counts.values.reduce(0, +)
    malformedCount = malformed
    self.fileCount = fileCount
    firstDay = first.map(Self.day)
    lastDay = last.map(Self.day)
  }

  // MARK: Files

  /// The live log and its rotated files that exist, live log first.
  public static func logFiles(for log: URL) throws -> [URL] {
    try withFiles(LogDestination(log, excluding: [])) { files in
      files.map { log.deletingLastPathComponent().appendingPathComponent($0.name) }
    }
  }

  /// Validate every descriptor before the first read. Serialize against append and rotation.
  private static func withFiles<T>(_ log: LogDestination, lockWait: Duration = .seconds(5),
                                   _ body: ([LogFile]) throws -> T) throws -> T {
    do {
      let directory = try LogDirectory(log, create: false, lockWait: lockWait)
      return try directory.locked(LOCK_SH) {
        let files = try directory.generations().sorted {
          $0.name.compare($1.name, options: .numeric) == .orderedAscending
        }
        return try body(files)
      }
    } catch let failure as Failure { throw failure }
    catch { throw Failure(reason: "the parity log could not be read safely") }
  }

  // MARK: Records

  static let fields: Set<String> = ["event_id", "stage", "uti", "ours", "theirs", "len_ours", "len_theirs",
                                    "first_diff_byte", "sha256_prefix"]

  /// The group key and the event time (ms) of a valid record line; nil for anything else.
  static func parse(_ line: Substring) -> (Key, Int64)? {
    guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
          Set(object.keys) == fields,
          let eventID = object["event_id"] as? String, let millis = eventMillis(eventID),
          let stageName = object["stage"] as? String, let stage = DiffRecord.Stage(rawValue: stageName),
          let uti = object["uti"] as? String, isTypeName(uti),
          let ours = object["ours"] as? String, let theirs = object["theirs"] as? String,
          outcomesFit(stage, ours, theirs),
          let lenOurs = count(object["len_ours"]), let lenTheirs = count(object["len_theirs"]),
          object["first_diff_byte"] is NSNull || count(object["first_diff_byte"]) != nil,
          object["sha256_prefix"] is NSNull || (object["sha256_prefix"] as? String).map(isHashPrefix) == true
    else { return nil }
    return (Key(stage: stage, uti: OrbitTypes.reportName(uti), ours: ours, theirs: theirs, lengthDelta: bucket(lenOurs - lenTheirs)), millis)
  }

  /// `<milliseconds>-<sequence>`.
  static func eventMillis(_ id: String) -> Int64? {
    let parts = id.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 2, (1...15).contains(parts[0].count), (1...9).contains(parts[1].count),
          parts.allSatisfy({ $0.allSatisfy(isDigit) }) else { return nil }
    return Int64(parts[0])
  }

  /// A pasteboard type name: printable ASCII (spaces allowed, no tabs or controls), or empty
  /// for the item-level stages.
  static func isTypeName(_ uti: String) -> Bool {
    uti.utf8.count <= 255 && uti.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) }
  }

  /// The outcome words each stage writes, or counts.
  static func outcomesFit(_ stage: DiffRecord.Stage, _ ours: String, _ theirs: String) -> Bool {
    func isCount(_ value: String) -> Bool { (1...9).contains(value.count) && value.allSatisfy(isDigit) }
    switch stage {
    case .keep: return Set([ours, theirs]) == ["kept", "skipped"]
    case .types: return Set([ours, theirs]) == ["present", "absent"]
    case .representation: return ours == "stored" && theirs == "stored"
    case .dedup, .position: return isCount(ours) && isCount(theirs)
    }
  }

  static func isHashPrefix(_ value: String) -> Bool {
    value.count <= DiffRecord.prefixLength && value.allSatisfy { isDigit($0) || ("a"..."f").contains($0) }
  }

  /// A non-negative JSON integer (not a boolean or a fraction).
  static func count(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
          let integer = Int(exactly: number.doubleValue), integer >= 0, integer < 1 << 40 else { return nil }
    return integer
  }

  static func isDigit(_ character: Character) -> Bool { ("0"..."9").contains(character) }

  // MARK: Buckets and days

  /// `len_ours - len_theirs` as a sign and a band: `0`, `±1..3`, `±4..15`, `±16..255`, `±256..`.
  public static func bucket(_ delta: Int) -> String {
    guard delta != 0 else { return "0" }
    let sign = delta > 0 ? "+" : "-"
    let size = delta.magnitude
    let band = switch size {
    case 1...3: "1..3"
    case 4...15: "4..15"
    case 16...255: "16..255"
    default: "256.."
    }
    return sign + band
  }

  static func day(_ millis: Int64) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(millis) / 1000))
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
  }

  // MARK: Report

  /// The text the owner pastes: groups, stage totals, the record count and the first and last
  /// day. Only group keys, totals, counts and days.
  public var report: String {
    let header = ["count", "stage", "uti", "ours", "theirs", "len_delta"]
    let rows = groups.map { [String($0.count), $0.key.stage.rawValue, $0.key.uti.isEmpty ? "-" : $0.key.uti, $0.key.ours,
                             $0.key.theirs, $0.key.lengthDelta] }
    let widths = header.indices.map { column in ([header] + rows).map { $0[column].count }.max()! }
    func line(_ cells: [String]) -> String {
      cells.enumerated().map { column, cell in
        column == 0 ? String(repeating: " ", count: widths[0] - cell.count) + cell
          : cell.padding(toLength: widths[column], withPad: " ", startingAt: 0)
      }.joined(separator: "  ").replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
    }
    var out = ["parity log: \(recordCount) records in \(fileCount) \(fileCount == 1 ? "file" : "files")"]
    if let firstDay, let lastDay { out.append("first day \(firstDay), last day \(lastDay) (UTC)") }
    out.append("malformed lines skipped: \(malformedCount)")
    out.append("")
    if rows.isEmpty {
      out.append("no records")
    } else {
      out.append(line(header))
      out += rows.map(line)
    }
    out.append("")
    out.append("stage totals")
    let totalWidth = max(5, String(recordCount).count)
    for stage in DiffRecord.Stage.allCases {
      let total = String(total(stage))
      out.append(String(repeating: " ", count: totalWidth - total.count) + total + "  " + stage.rawValue)
    }
    return out.joined(separator: "\n")
  }
}
