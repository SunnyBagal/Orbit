/// Synthetic marker text. Every copy the driver makes is one of these: ASCII only, tagged
/// with the run, and each with its own length, so the driver can tell its items apart by
/// size alone (the plain-text byte count in Orbit's store, the characters added in the
/// target app) without ever reading text back.
public struct TokenFactory: Sendable {
  public static let prefix = "orbit-acceptance"
  /// Stays well under Orbit's 4 KB inline limit, so a token's size is visible as one row.
  public static let maximumLength = 3_000

  public let runTag: String
  private var nextLength: Int
  private let step: Int

  /// `runTag` should be random lowercase letters and digits (`randomTag`).
  public init(runTag: String, firstLength: Int = 96, step: Int = 7) {
    precondition(runTag.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber) })
    self.runTag = runTag
    nextLength = firstLength
    self.step = step
  }

  public static func randomTag<G: RandomNumberGenerator>(using generator: inout G) -> String {
    let alphabet = Array("abcdefghijkmnpqrstuvwxyz23456789")
    return String((0..<10).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &generator)] })
  }

  /// A new token with a length no earlier token in this run had.
  public mutating func make(_ label: String) -> String {
    let length = nextLength
    nextLength += step
    return Self.token(runTag: runTag, label: label, length: length)
  }

  /// A contiguous run of the token with no spaces, unique to it within the run while
  /// labels are unique and none is a prefix of another. Used as a search query.
  public static func searchKey(runTag: String, label: String) -> String { "\(runTag)-\(label)" }

  /// Lowercase ASCII letters and digits only, at most 16.
  public static func safeLabel(_ label: String) -> String {
    String(label.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(16))
  }

  public static func token(runTag: String, label: String, length: Int) -> String {
    let safeLabel = safeLabel(label)
    let head = "\(prefix) \(searchKey(runTag: runTag, label: safeLabel)) "
    precondition(length >= head.count + 1 && length <= maximumLength)
    return head + String(repeating: "x", count: length - head.count)
  }
}
