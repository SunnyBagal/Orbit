import Foundation

/// The ways "Copy Changed" can change a text. Plain functions: nothing is stored, logged or looked up.
public enum TextChange: CaseIterable, Sendable {
  case capitals, small, title

  /// `locale` decides about letters only: Turkish has an i with and one without a dot.
  public func apply(to text: String, locale: Locale = .current) -> String {
    switch self {
    case .capitals: text.uppercased(with: locale)
    case .small: text.lowercased(with: locale)
    case .title: Self.titled(text, locale: locale)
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
}
