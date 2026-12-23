import AppKit
import CoreText

/// Every character that a card shows as it is draws something in the card's own font, in a font that has it.
/// Only the plain space may be empty. One that is empty could push the end of a command out of sight.
@main
@MainActor
enum AgentInkAppProbe {
  private static var passed = 0, failures = 0
  private static func check(_ ok: Bool, _ what: String) {
    if ok { passed += 1 } else { failures += 1; print("MISS " + what) }
  }
  private static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular) // AgentRequestCard's

  private static func line(_ text: String) -> CTLine { CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])) }
  private static func hasInk(_ line: CTLine) -> Bool {
    let box = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds), picture = CTLineGetImageBounds(line, room)
    return box.width > 0.3 && box.height > 0.3 && !box.isInfinite || picture.width > 0.3 && picture.height > 0.3 && !picture.isInfinite
  }
  /// The system's last font draws the same box for every character that no font has.
  private static func hasFont(_ line: CTLine) -> Bool {
    (CTLineGetGlyphRuns(line) as! [CTRun]).allSatisfy {
      let font = (CTRunGetAttributes($0) as NSDictionary)[kCTFontAttributeName] as! CTFont
      return !(CTFontCopyPostScriptName(font) as String).contains("LastResort")
    }
  }
  private static let room = CGContext(data: nil, width: 160, height: 60, bitsPerComponent: 8, bytesPerRow: 640, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  private static func picture(_ text: String) -> Data {
    room.clear(CGRect(x: 0, y: 0, width: 160, height: 60))
    room.textPosition = CGPoint(x: 20, y: 24)
    CTLineDraw(line(text), room)
    return Data(bytes: room.data!, count: 640 * 60)
  }
  private static func code(_ scalar: Unicode.Scalar) -> String { "U+" + String(scalar.value, radix: 16, uppercase: true) }

  static func main() throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    check(!hasInk(line(" ")) && !hasInk(line("\u{A0}")) && hasInk(line(".")) && hasInk(line("l")) && hasInk(line("🎉")), "the measure tells ink from none")
    check(!hasFont(line("\u{10FFFD}")) && hasFont(line("a漢é🎉")), "and a character that no font has")
    var alone = 0, marks = 0, empty: [Unicode.Scalar] = [], boxes: [Unicode.Scalar] = [], unseen: [Unicode.Scalar] = []
    for value in UInt32(0x21)...0x10FFFF {
      guard let scalar = Unicode.Scalar(value) else { continue }
      switch scalar.properties.generalCategory {
      case .unassigned, .privateUse, .surrogate, .control: check(!AgentText("a" + String(scalar) + "b").isPlain, "never plain: \(code(scalar))"); continue
      default: break
      }
      if AgentText(String(scalar)).isPlain || AgentText("a \(scalar) b").isPlain || AgentText("a\(scalar)b").isPlain {
        alone += 1
        let drawn = line(String(scalar))
        if !hasInk(drawn) { empty.append(scalar) }
        if !hasFont(drawn) { boxes.append(scalar) }
      } else if [.nonspacingMark, .spacingMark, .enclosingMark].contains(scalar.properties.generalCategory) {
        // On the letters of its own part of the table, and on a plain one.
        let near = (value & ~0x7F..<value & ~0x7F + 0x80).compactMap(Unicode.Scalar.init).filter { $0.properties.generalCategory == .otherLetter }
        let bases = near.prefix(12) + ["a", "e", "\u{430}", "\u{3B1}", "\u{304B}", "\u{4E2D}"]
        let taken = bases.filter { AgentText(String($0) + String(scalar)).isPlain }
        guard !taken.isEmpty else { continue }
        marks += 1
        if taken.contains(where: { !hasFont(line(String($0) + String(scalar))) }) { boxes.append(scalar) }
        // It may go unseen on none of them.
        if let base = taken.first(where: { picture(String($0)) == picture(String($0) + String(scalar)) }) { unseen.append(scalar); print("INFO \(code(scalar)) on \(code(base)) changes nothing") }
      }
    }
    // A mark on a letter of another script makes no letter that anybody writes. One letter for each half of the table.
    let letters = "\u{915}\u{995}\u{A15}\u{A95}\u{B15}\u{B95}\u{C15}\u{C95}\u{D15}\u{D9A}\u{E01}\u{E81}\u{F40}\u{1000}\u{1780}".unicodeScalars
    var strange: [Unicode.Scalar] = [], own = 0
    for mark in (Array(UInt32(0x900)...0x109F) + Array(0x1780...0x17FF)).compactMap(Unicode.Scalar.init) where [.nonspacingMark, .spacingMark].contains(mark.properties.generalCategory) {
      func block(_ scalar: Unicode.Scalar) -> UInt32 { (0xF00...0x109F).contains(scalar.value) ? scalar.value >> 8 : scalar.value >> 7 }
      for letter in letters {
        let isPlain = AgentText(String(letter) + String(mark)).isPlain
        if block(letter) == block(mark) { own += isPlain ? 1 : 0 } else if isPlain { strange.append(mark) }
      }
    }
    check(own > 100, "\(own) marks stay on a letter of their own script")
    check(strange.isEmpty, "\(strange.count) stay on a letter of another script")
    func spans(_ all: [Unicode.Scalar]) -> String {
      var out: [String] = [], start = 0
      for i in all.indices where i + 1 == all.count || all[i + 1].value != all[i].value + 1 { out.append(start == i ? code(all[i]) : code(all[start]) + "-" + code(all[i])); start = i + 1 }
      return out.prefix(60).joined(separator: " ")
    }
    print("INFO \(alone) characters stay as they are, and \(marks) marks on a letter")
    check(alone > 20_000 && marks > 100, "ordinary scripts stay: \(alone) and \(marks)")
    check(empty.isEmpty, "\(empty.count) without ink: \(spans(empty))")
    check(boxes.isEmpty, "\(boxes.count) that no font here has: \(spans(boxes))")
    check(unseen.isEmpty, "\(unseen.count) marks that don't show: \(spans(unseen))")
    // Signs that join pictures can't be seen themselves, so each is held between two that can.
    for text in ["😀\u{FE0F}", "❤\u{FE0F}\u{FE0F}", "😀\u{200D}", "\u{200D}😀", "😀\u{200D}\u{200D}😀", "a\u{FE0F}", "क\u{200D}", "क\u{94D}\u{200D}", "\u{200C}", "\u{FFFC}", "a\u{FFFC}b", "\u{3021}", "\u{2033}", "\u{133}", "l\u{133}st", "👍\u{1F3FB}\u{1F3FB}", "\u{1F3FB}"] {
      check(!AgentText(text).isPlain, "marked: " + text.unicodeScalars.map(code).joined(separator: " "))
    }
    print("CHECKS \(passed) passed, \(failures) missed")
    guard failures == 0 else { exit(1) }
    print("PASS nothing on a card is empty but a space")
  }
}
