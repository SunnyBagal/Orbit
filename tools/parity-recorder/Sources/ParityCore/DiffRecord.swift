import CryptoKit
import Foundation

/// One shape-only parity difference (SPEC "Further Notes"):
/// `{event_id, stage, uti, ours, theirs, len_ours, len_theirs, first_diff_byte, sha256_prefix}`.
/// `ours` is Orbit, `theirs` is Maccy. No field can hold content: outcomes come from a fixed
/// vocabulary or are counts, lengths are byte counts, and the hash prefix is at most 8 hex
/// characters.
public struct DiffRecord: Sendable, Equatable {
  public enum Stage: String, Sendable, CaseIterable {
    /// One tool stored the copy and the other didn't.
    case keep
    /// A pasteboard type is stored by one tool only.
    case types
    /// Both stored the type, with different bytes.
    case representation
    /// The copy counts differ (dedup decision).
    case dedup
    /// The positions in the history differ (0 = top).
    case position
  }

  public enum Outcome: Sendable, Equatable, CustomStringConvertible {
    case kept, skipped, present, absent, stored
    case count(Int)

    public var description: String {
      switch self {
      case .kept: "kept"
      case .skipped: "skipped"
      case .present: "present"
      case .absent: "absent"
      case .stored: "stored"
      case .count(let value): String(value)
      }
    }
  }

  public let eventID: String
  public let stage: Stage
  /// The pasteboard type (a type name, not content), or empty for item-level stages.
  public let uti: String
  public let ours: Outcome
  public let theirs: Outcome
  public let lenOurs: Int
  public let lenTheirs: Int
  public let firstDiffByte: Int?
  public let sha256Prefix: String?

  public init(eventID: String, stage: Stage, uti: String = "", ours: Outcome, theirs: Outcome, lenOurs: Int = 0,
              lenTheirs: Int = 0, firstDiffByte: Int? = nil, sha256Prefix: String? = nil) {
    self.eventID = eventID
    self.stage = stage
    self.uti = uti
    self.ours = ours
    self.theirs = theirs
    self.lenOurs = lenOurs
    self.lenTheirs = lenTheirs
    self.firstDiffByte = firstDiffByte
    self.sha256Prefix = sha256Prefix.map { String($0.prefix(Self.prefixLength)) }
  }

  public static let prefixLength = 8

  /// The first `prefixLength` hex characters of the bytes' SHA-256.
  public static func shaPrefix(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).prefix(prefixLength / 2).map { String(format: "%02x", $0) }.joined()
  }

  /// The offset of the first byte that differs, or the shorter length if one is a prefix of
  /// the other; nil when the bytes are equal.
  public static func firstDifference(_ a: Data, _ b: Data) -> Int? {
    guard a != b else { return nil }
    let shared = min(a.count, b.count)
    var index = 0
    var left = a.startIndex
    var right = b.startIndex
    while index < shared, a[left] == b[right] {
      index += 1
      left = a.index(after: left)
      right = b.index(after: right)
    }
    return index
  }

  /// Comparisons need the original name to distinguish unrelated representations.
  /// Reduce it to the reporting vocabulary before serialization for the log.
  var forLog: DiffRecord {
    DiffRecord(eventID: eventID, stage: stage, uti: OrbitTypes.reportName(uti), ours: ours, theirs: theirs,
               lenOurs: lenOurs, lenTheirs: lenTheirs, firstDiffByte: firstDiffByte, sha256Prefix: sha256Prefix)
  }

  /// One JSON line, keys in the SPEC's order.
  public var jsonLine: String {
    func string(_ value: String) -> String {
      var out = "\""
      for scalar in value.unicodeScalars {
        switch scalar {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
        default: out.unicodeScalars.append(scalar)
        }
      }
      return out + "\""
    }
    let diff = firstDiffByte.map(String.init) ?? "null"
    let prefix = sha256Prefix.map(string) ?? "null"
    return "{\"event_id\":\(string(eventID)),\"stage\":\(string(stage.rawValue)),\"uti\":\(string(uti)),"
      + "\"ours\":\(string(ours.description)),\"theirs\":\(string(theirs.description)),"
      + "\"len_ours\":\(lenOurs),\"len_theirs\":\(lenTheirs),\"first_diff_byte\":\(diff),\"sha256_prefix\":\(prefix)}"
  }
}
