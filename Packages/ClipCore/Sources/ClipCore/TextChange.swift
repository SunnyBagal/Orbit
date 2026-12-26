import Foundation

/// The ways "Copy Changed" can change a text. Plain functions: nothing is stored, logged or looked up.
public enum TextChange: CaseIterable, Sendable {
  case capitals, small, title
  /// Runs of spaces and of empty lines become one; line breaks stay.
  case spaces
  /// Known tracking names leave a web link. A text that isn't one web link stays as it is.
  case link

  /// `locale` decides about letters only: Turkish has an i with and one without a dot.
  public func apply(to text: String, locale: Locale = .current) -> String {
    switch self {
    case .capitals: text.uppercased(with: locale)
    case .small: text.lowercased(with: locale)
    case .title: text.capitalized(with: locale)
    case .spaces: Self.withoutExtraSpaces(text)
    case .link: Self.isWebLink(text) ? Self.withoutTracking(text) : text
    }
  }

  /// One http or https address and nothing else but space around it.
  public static func isWebLink(_ text: String) -> Bool {
    let link = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let scheme = link.range(of: "^https?://", options: [.regularExpression, .caseInsensitive]) else { return false }
    let rest = link[scheme.upperBound...]
    guard let first = rest.first, !"/?#".contains(first) else { return false }
    return !rest.contains { $0.isWhitespace }
  }

  /// Names that only say where a click came from. Short on purpose: names that some pages need, such as
  /// ref, source or id, aren't here.
  private static let trackingNames: Set<String> = [
    "fbclid", "gclid", "dclid", "gbraid", "wbraid", "msclkid", "twclid", "ttclid", "yclid",
    "igshid", "igsh", "mc_cid", "mc_eid", "_hsenc", "_hsmi", "mkt_tok",
  ]

  /// Works on the written link, not on a parsed one: what stays keeps its spelling.
  private static func withoutTracking(_ link: String) -> String {
    let fragment = link.firstIndex(of: "#") ?? link.endIndex
    guard let mark = link[..<fragment].firstIndex(of: "?") else { return link }
    // Space after the link belongs to the text, not to its last value.
    let end = link[..<fragment].lastIndex { !$0.isWhitespace }.map(link.index(after:)) ?? fragment
    let parts = link[link.index(after: mark)..<end].split(separator: "&", omittingEmptySubsequences: false)
    let kept = parts.filter { part in
      let name = part.prefix { $0 != "=" }.lowercased()
      return !name.hasPrefix("utm_") && !trackingNames.contains(name)
    }
    guard kept.count < parts.count else { return link }
    return link[..<mark] + (kept.isEmpty ? "" : "?" + kept.joined(separator: "&")) + link[end...]
  }

  private static func withoutExtraSpaces(_ text: String) -> String {
    var out = "", run: [Character] = [], breaks: [Character] = []
    // In a table a tab at the edge of a row holds an empty cell. Elsewhere it only indents.
    let isTable = hasColumns(text)
    for character in text {
      if character.isNewline {
        if isTable, breaks.isEmpty, !out.isEmpty { out.append(contentsOf: run.filter { $0 == "\t" }) }
        breaks.append(character)
        run = []
      } else if isSpace(character) {
        run.append(character)
      } else {
        if !breaks.isEmpty || out.isEmpty {
          // Two breaks are one empty line. None before the first word.
          if !out.isEmpty { out.append(contentsOf: breaks.prefix(2)) }
          if isTable { out.append(contentsOf: run.filter { $0 == "\t" }) }
        } else if let first = run.first {
          // A tab is what keeps the columns of a table apart. Two of them hold an empty cell.
          let tabs = run.filter { $0 == "\t" }
          out.append(contentsOf: !tabs.isEmpty ? tabs : run.count == 1 ? [first] : [" "])
        }
        out.append(character)
        (run, breaks) = ([], [])
      }
    }
    if isTable, breaks.isEmpty { out.append(contentsOf: run.filter { $0 == "\t" }) }
    return out
  }

  /// Whether a tab stands between two words of any line.
  private static func hasColumns(_ text: String) -> Bool {
    guard text.utf8.contains(UInt8(ascii: "\t")) else { return false }
    return text.split(whereSeparator: \.isNewline).contains { line in
      guard let first = line.firstIndex(where: { !isSpace($0) }), let last = line.lastIndex(where: { !isSpace($0) }) else { return false }
      return line[first...last].contains("\t")
    }
  }

  /// A space with an accent or a joiner on it is a character that shows, so it stays.
  private static func isSpace(_ character: Character) -> Bool {
    guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else { return false }
    return scalar == "\t" || scalar.properties.generalCategory == .spaceSeparator
  }
}
