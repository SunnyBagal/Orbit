import AppKit
import ClipCore
import UniformTypeIdentifiers

/// The macOS theme's row icons: text clips become a page showing their own text, links and files
/// their type's icon. Synthetic clips only. `--render <dir>` writes them as PNGs.
@main
@MainActor
enum DocumentIconAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static func require(_ ok: Bool, _ message: @autoclosure () -> String) throws {
    if !ok { throw Failure(description: message()) }
  }

  static func summary(_ title: String, types: [String] = [PasteboardTypes.plainText]) throws -> ItemSummary {
    let now = Date(timeIntervalSince1970: 1)
    let json: [String: Any] = ["title": title, "isPinned": false, "numberOfCopies": 1, "representationTypes": types,
                               "firstCopiedAt": now.timeIntervalSinceReferenceDate, "lastCopiedAt": now.timeIntervalSinceReferenceDate]
    var object = json
    object["id"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([ItemID("synthetic")])) as? [Any] == nil
      ? "synthetic" : (try JSONSerialization.jsonObject(with: JSONEncoder().encode([ItemID("synthetic")])) as! [Any])[0]
    object["panel"] = (try JSONSerialization.jsonObject(with: JSONEncoder().encode([Panel.text])) as! [Any])[0]
    return try JSONDecoder().decode(ItemSummary.self, from: JSONSerialization.data(withJSONObject: object))
  }

  static func main() throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      let note = String(repeating: "Synthetic words that fill a page of notes. ", count: 20)
      let samples: [(String, ItemSummary)] = [
        ("note", try summary(note)),
        ("short", try summary("Short")),
        ("code", try summary("func synthetic() {\n  let value = 1\n  return value\n}\n")),
        ("link", try summary("https://example.com/synthetic")),
        ("pdf", try summary("Synthetic.pdf", types: [PasteboardTypes.fileURL])),
        ("folder", try summary("Synthetic Folder", types: [PasteboardTypes.fileURL])),
      ]
      var images: [String: CGImage] = [:]
      for (name, item) in samples {
        guard let image = DocumentIcon.make(for: item) else { throw Failure(description: "No icon for \(name)") }
        try require(max(image.width, image.height) == DocumentIcon.side, "\(name): wrong size")
        images[name] = image
      }
      let full = ink(images["note"]!), short = ink(images["short"]!)
      try require(images["note"]!.width < images["note"]!.height, "A text clip is not page shaped")
      try require(short > 0 && full > short * 5, "The page does not show the clip's own text (\(short) and \(full) dark pixels)")
      try require(DocumentIcon.fileType(named: "Synthetic.pdf, Other.txt") == .pdf, "The first file does not decide the icon")
      try require(DocumentIcon.fileType(named: "Synthetic") == .folder, "A bare name should look like a folder")
      for design in LibraryDesign.allCases {
        let theme = LibraryTheme.make(design)
        try require(theme.showsDocumentIcons == (design == .macOS) && theme.emphasizesSelection == (design == .macOS),
                    "\(design.displayName): only macOS shows documents and the system selection")
      }
      if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--render" {
        let folder = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        for (name, image) in images {
          try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("icon-\(name).png"))
        }
      }
      print("Document icons: pages show their own text, links and files use the system's icons, macOS theme only.")
    } catch {
      print("DocumentIconAppProbe failed: \(error)")
      exit(1)
    }
  }

  /// Dark pixels inside the page, away from its outline.
  static func ink(_ image: CGImage) -> Int {
    let rep = NSBitmapImageRep(cgImage: image)
    var count = 0
    for x in 4..<(image.width - 4) {
      for y in 4..<(image.height - 4) where (rep.colorAt(x: x, y: y)?.brightnessComponent ?? 1) < 0.75 { count += 1 }
    }
    return count
  }
}
