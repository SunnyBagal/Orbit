import AppKit

/// The standard About panel, with the notices of the work Orbit contains under its name.
@MainActor
enum AboutPanel {
  static let heading = "Acknowledgements"

  static func show() { NSApp.orderFrontStandardAboutPanel(options: options()) }

  /// Without the file no notices, so About still opens. Without an icon macOS takes the bundle's, which is Dusk.
  static func options(notices: URL? = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md"))
    -> [NSApplication.AboutPanelOptionKey: Any] {
    var options: [NSApplication.AboutPanelOptionKey: Any] = [:]
    if LogoColour.current != .dusk { options[.applicationIcon] = LogoColour.current.appIcon() }
    if let notices, let text = try? String(contentsOf: notices, encoding: .utf8) { options[.credits] = credits(text) }
    return options
  }

  /// The file's words, without the marks that only format it. Licences, between ``` lines, stay letter for letter.
  static func credits(_ markdown: String) -> NSAttributedString {
    let size = NSFont.preferredFont(forTextStyle: .subheadline).pointSize
    let result = NSMutableAttributedString()
    func add(_ line: String, bold: Bool = false) {
      result.append(NSAttributedString(string: line + "\n", attributes: [
        .font: bold ? NSFont.boldSystemFont(ofSize: size) : .systemFont(ofSize: size),
        .foregroundColor: NSColor.labelColor,
      ]))
    }
    var inLicence = false, inTable = false
    for line in markdown.components(separatedBy: "\n") {
      let isRow = !inLicence && line.hasPrefix("|")
      defer { inTable = isRow }
      if line.hasPrefix("```") {
        inLicence.toggle()
      } else if inLicence {
        add(line)
      } else if line.hasPrefix("# ") {
        add(heading, bold: true)
      } else if line.hasPrefix("#") {
        add(plain(String(line.drop { $0 == "#" || $0 == " " })), bold: true)
      } else if isRow {
        // The first row names the columns, and one of dashes follows.
        guard inTable, !line.hasPrefix("| ---") else { continue }
        add(line.split(separator: "|").map { plain($0.trimmingCharacters(in: .whitespaces)) }
          .filter { !$0.isEmpty }.joined(separator: ", "))
      } else {
        add(plain(line))
      }
    }
    return result
  }

  /// "[name](address)" becomes "name (address)".
  private static func plain(_ text: String) -> String {
    text.replacingOccurrences(of: #"\[([^\]]+)\]\(([^)]+)\)"#, with: "$1 ($2)", options: .regularExpression)
      .replacingOccurrences(of: "`", with: "")
  }
}
