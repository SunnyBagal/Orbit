@testable import ClipCore
import Darwin
import Foundation
import Testing

@Suite("RegexFilter fail-closed when ICU symbols are unavailable")
struct RegexFilterUnavailableTests {
  private static let requiredSymbols = [
    "uregex_open",
    "uregex_clone",
    "uregex_close",
    "uregex_setText",
    "uregex_setMatchCallback",
    "uregex_find",
  ]

  @Test("Missing any required ICU symbol returns nil without crashing", arguments: requiredSymbols)
  func missingSingleSymbolReturnsNil(missingSymbol: String) {
    let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
    let loaded = ICURegex.Symbols { name in
      guard name != missingSymbol else { return nil }
      return dlsym(rtldDefault, name)
    }
    #expect(loaded == nil)
  }

  @Test("Unavailable ICU engine reports rules invalid and fails closed on plain text while rules exist")
  func unavailableEngineFailsClosedWhileRulesExist() {
    let filter = RegexFilter(rules: ["^tok_[0-9]{4}$", "NEEDLE"], symbols: nil)

    #expect(filter.statuses() == [
      "^tok_[0-9]{4}$": .invalid,
      "NEEDLE": .invalid,
    ])
    #expect(filter.evaluate(plainTexts: ["ordinary text"]) == .regexTimeout)
    #expect(filter.evaluate(plainTexts: []) == nil, "plain-text-only scope still applies")
  }

  @Test("Unavailable ICU engine stops skipping once all rules are removed and resumes if a rule is re-added")
  func unavailableEngineTracksRuleUpdates() {
    let filter = RegexFilter(rules: [], symbols: nil)
    #expect(filter.statuses().isEmpty)
    #expect(filter.evaluate(plainTexts: ["ordinary text"]) == nil)

    filter.update(rules: ["^secret_"])
    #expect(filter.statuses() == ["^secret_": .invalid])
    #expect(filter.evaluate(plainTexts: ["ordinary text"]) == .regexTimeout)

    filter.update(rules: [])
    #expect(filter.statuses().isEmpty)
    #expect(filter.evaluate(plainTexts: ["ordinary text"]) == nil)
  }
}
