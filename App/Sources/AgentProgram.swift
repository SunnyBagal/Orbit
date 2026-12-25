import AppKit

/// The program a command is about: the first agent Orbit has a logo for, past `cd`, variables and words such as `sudo`.
/// It reads only names that stand where a program is started, never text in quotes, an argument, or the text after `<<`.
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
    let text = Array(command.prefix(600))
    var i = 0, marks: [(word: String, tabs: Bool)] = []
    /// The word after `<<` that ends the text which begins on the next line. `<<<` has no such text.
    func mark() {
      var at = i + 1
      let tabs = at < text.count && text[at] == "-"
      if tabs { at += 1 }
      while at < text.count, text[at] == " " || text[at] == "\t" { at += 1 }
      var end = "", open: Character?
      while at < text.count {
        let c = text[at]
        if let quote = open { if c == quote { open = nil } else { end.append(c) } }
        else if c == "\"" || c == "'" { open = c }
        else if c.isWhitespace || ";|&()<>".contains(c) { break }
        else if c != "\\" { end.append(c) }
        at += 1
      }
      // A number is a shift in a sum, not such a word.
      if !end.isEmpty, end.first?.isNumber == false { marks.append((end, tabs)); i = at }
    }
    /// Goes past the texts that begin here.
    func skip() {
      while !marks.isEmpty, i < text.count {
        let end = text[i...].firstIndex(where: \.isNewline) ?? text.count
        var line = String(text[i..<end])
        if marks[0].tabs { line = String(line.drop { $0 == "\t" }) }
        if line == marks[0].word { marks.removeFirst() }
        i = min(end + 1, text.count)
      }
    }
    while i < text.count {
      let c = text[i]
      i += 1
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
        if c.isNewline { skip() }
      case "<" where i < text.count && text[i] == "<":
        if i + 1 < text.count, text[i + 1] == "<" { i += 2 } else { mark() }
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
