import Foundation

/// The ways "Copy Changed" can change a text. Plain functions: nothing is stored, logged or looked up.
public enum TextChange: CaseIterable, Sendable {
  case capitals, small, title
  /// Runs of spaces and of empty lines become one; line breaks stay.
  case spaces

  /// `locale` decides about letters only: Turkish has an i with and one without a dot.
  public func apply(to text: String, locale: Locale = .current) -> String {
    switch self {
    case .capitals: text.uppercased(with: locale)
    case .small: text.lowercased(with: locale)
    case .title: Self.titled(text, locale: locale)
    case .spaces: Self.withoutExtraSpaces(text)
    }
  }

  /// A capital at the start of each word and small letters after it. Unlike `capitalized`, a number
  /// starts a word too, so "3rd" stays.
  private static func titled(_ text: String, locale: Locale) -> String {
    var out = "", isInWord = false
    for character in text.lowercased(with: locale) {
      if character.isLetter || character.isNumber {
        out += isInWord || !character.isLetter ? String(character) : String(character).capitalized(with: locale)
        isInWord = true
      } else {
        out.append(character)
        // The apostrophe in "don't" is inside the word. A quotation mark before a word isn't.
        if character != "'", character != "’" { isInWord = false }
      }
    }
    return out
  }

  private static func withoutExtraSpaces(_ text: String) -> String {
    var out = "", run: [Character] = [], breaks: [Character] = []
    for character in text {
      if character.isNewline {
        breaks.append(character)
        run = []
      } else if isSpace(character) {
        run.append(character)
      } else {
        if !breaks.isEmpty {
          // Two breaks are one empty line. None before the first word.
          if !out.isEmpty { out.append(contentsOf: breaks.prefix(2)) }
        } else if !out.isEmpty, let first = run.first {
          // A tab is what keeps the columns of a table apart.
          out.append(run.count == 1 ? first : run.contains("\t") ? "\t" : " ")
        }
        out.append(character)
        (run, breaks) = ([], [])
      }
    }
    return out
  }

  /// A space with an accent or a joiner on it is a character that shows, so it stays.
  private static func isSpace(_ character: Character) -> Bool {
    guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else { return false }
    return scalar == "\t" || scalar.properties.generalCategory == .spaceSeparator
  }
}
