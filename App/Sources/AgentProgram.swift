import AppKit

/// The program a command is about: the first agent Orbit has a logo for, past `cd`, variables and words such as `sudo`.
/// It reads only names that stand where a program is started, never text in quotes or an argument.
enum AgentProgram: Equatable {
  case company(CompanyLogo)

  @MainActor @discardableResult
  func draw(in rect: NSRect) -> Bool {
    switch self {
    case .company(let logo): logo.draw(in: rect, light: false)
    }
  }

  private static let known: [String: Self] = [
    "claude": .company(.claude), "codex": .company(.codex), "gemini": .company(.gemini), "cursor-agent": .company(.cursor), "copilot": .company(.copilot),
    "opencode": .company(.opencode), "aider": .company(.aider), "goose": .company(.goose), "amp": .company(.amp), "grok": .company(.grok),
    "herdr": .company(.herdr), "hc": .company(.herdr),
  ]
  /// Words in front of a program. What follows them is still a program's name, after their own options.
  private static let before: Set = ["sudo", "exec", "time", "nohup", "env", "command", "nice", "caffeinate", "timeout", "xcrun", "do", "then", "else", "if", "while", "until", "!", "{"]

  init?(_ command: String) {
    var words: [String] = [], word = "", quote: Character?, quoted = false, escaped = false
    /// The program of the simple command that ends here.
    func ends() -> Self? {
      if !word.isEmpty || quoted { words.append(quoted ? "\"" : word) }
      defer { (words, word, quoted) = ([], "", false) }
      var passed = false
      for word in words {
        if Self.before.contains(word) { passed = true; continue }
        if word.contains("="), !word.hasPrefix("=") { continue } // a variable, or an option with its value
        if passed, word.hasPrefix("-") || word.first?.isNumber == true { continue }
        let name = word.split(separator: "/").last.map(String.init) ?? word
        return Self.known[name]
      }
      return nil
    }
    for c in command.prefix(600) {
      if escaped { escaped = false; word.append(c); continue }
      if let open = quote {
        if c == open { quote = nil } else if c == "\\", open == "\"" { escaped = true }
        continue
      }
      switch c {
      case "\\": escaped = true
      case "\"", "'": (quote, quoted) = (c, !word.contains("=")) // A="b c" is still a variable
      case ";", "|", "&", "\n", "\r\n", "(", ")":
        if let found = ends() { self = found; return }
      case " ", "\t":
        if !word.isEmpty || quoted { words.append(quoted ? "\"" : word) }
        (word, quoted) = ("", false)
      default: word.append(c)
      }
    }
    guard let found = ends() else { return nil }
    self = found
  }
}
