import Foundation

/// A command, a path or a reason that someone else wrote, as Orbit shows it.
///
/// What it shows has to read like what runs. A character that could be taken for another one, that can't be seen or
/// that moves its neighbours stands there as its number, and a long gap as its size. Then the text isn't plain, and
/// such a request has no Allow. Accents, emoji and whole words in another script stay as they are:
/// - Letters from right to left always show as numbers: they turn the words around them around.
/// - A word mixes no alphabets, and one of Cyrillic, Greek or Armenian has a letter that Latin doesn't.
/// - A mark belongs to its letter. One that strikes a letter through never does.
/// - Only what is known to be readable stays. A sign from outside ASCII shows as its number, unless it is an emoji or on
///   a short list that nobody can take for one of the shell's: there are too many quotes, strokes, dots and dashes to
///   name them all. So does a letter that is only another form of a plain one, and any kind of character not named here.
struct AgentText: Equatable, Sendable {
  let shown: String
  /// All of it can be read as it is, and it isn't too long for that.
  let isPlain: Bool

  init(_ text: String) {
    let all = Array(text.unicodeScalars)
    let odd = all.allSatisfy(\.isShown) ? [] : Self.odd(all)
    var out = String.UnicodeScalarView(), isOdd = false, i = 0
    while i < all.count {
      if all[i].isGap {
        let end = all[i...].firstIndex { !$0.isGap } ?? all.count
        if let words = Self.gap(all[i..<end], atStart: i == 0) { out += words.unicodeScalars; isOdd = true } else { out += all[i..<end] }
        i = end
      } else {
        if !odd.isEmpty, odd[i] { out += "⟨U+\(String(all[i].value, radix: 16, uppercase: true))⟩".unicodeScalars; isOdd = true } else { out.append(all[i]) }
        i += 1
      }
    }
    shown = String(out)
    isPlain = !isOdd && !all.isEmpty && text.utf8.count <= 4000 && all.count { $0 == "\n" } < 60
  }

  /// A name from outside in a sentence of Orbit's own, in quotes that nothing in it can end: what could pass for one of
  /// them, and a line break, stand there as their number.
  init(name: String) {
    let text = Self(name), all = Array(text.shown.unicodeScalars)
    var out = String.UnicodeScalarView(), isOdd = false
    for (i, scalar) in all.enumerated() {
      let isPair = scalar == "'" && (i > 0 && all[i - 1] == "'" || i + 1 < all.count && all[i + 1] == "'")
      if scalar == "\"" || scalar == "\n" || isPair { out += "⟨U+\(String(scalar.value, radix: 16, uppercase: true))⟩".unicodeScalars; isOdd = true } else { out.append(scalar) }
    }
    (shown, isPlain) = ("“" + String(out) + "”", text.isPlain && !isOdd)
  }

  /// The size of a gap that would push what follows out of sight. Nil for an ordinary one.
  private static func gap(_ gap: ArraySlice<Unicode.Scalar>, atStart: Bool) -> String? {
    let parts = gap.split(separator: "\n", omittingEmptySubsequences: false).map { $0.reduce(0) { $0 + ($1 == "\t" ? 8 : 1) } }
    if parts.count > 3 { return "⟨\(parts.count - 2) empty lines⟩\n" }
    // Behind a word little is usual, in front of a line more.
    let isLong = parts.enumerated().contains { $1 > ($0 == 0 && !atStart ? 16 : 40) }
    return isLong ? "⟨\(parts.reduce(0, +)) spaces⟩" + (parts.count > 1 ? "\n" : "") : nil
  }

  // MARK: Which characters are odd

  private enum Script { case latin, greek, cyrillic, armenian, other, joined, none }

  private static func odd(_ all: [Unicode.Scalar]) -> [Bool] {
    var odd = all.indices.map { isOdd(all, $0) }
    var start = 0
    while start < all.count {
      guard all[start].isWord else { start += 1; continue }
      let end = all[start...].firstIndex { !$0.isWord } ?? all.count
      let word = start..<end, scripts = Set(word.lazy.map { script(all[$0]) }).subtracting([.none, .joined])
      if scripts.count > 1 {
        for i in word where script(all[i]) != .latin && script(all[i]) != .none && script(all[i]) != .joined { odd[i] = true }
      } else if let one = scripts.first, [.greek, .cyrillic, .armenian].contains(one), word.allSatisfy({ script(all[$0]) != one || twins.contains(all[$0]) }) {
        // Every letter looks Latin. One letter alone is a word of its own beside a word that is clearly of that script.
        let isAlone = word.count == 1 && (isClear(all, before: start, one) || isClear(all, after: end, one))
        if !isAlone { for i in word where script(all[i]) == one { odd[i] = true } }
      }
      start = end
    }
    return odd
  }

  /// The word next to it, one space or line away, has a letter of that script that Latin doesn't have.
  private static func isClear(_ all: [Unicode.Scalar], before i: Int, _ one: Script) -> Bool {
    guard i >= 2, " _-".unicodeScalars.contains(all[i - 1]) else { return false }
    return all[..<(i - 1)].reversed().prefix { $0.isWord }.contains { script($0) == one && !twins.contains($0) }
  }
  private static func isClear(_ all: [Unicode.Scalar], after i: Int, _ one: Script) -> Bool {
    guard i + 1 < all.count, " _-".unicodeScalars.contains(all[i]) else { return false }
    return all[(i + 1)...].prefix { $0.isWord }.contains { script($0) == one && !twins.contains($0) }
  }

  private static func isOdd(_ all: [Unicode.Scalar], _ i: Int) -> Bool {
    let scalar = all[i], before = i > 0 ? all[i - 1] : nil, after = i + 1 < all.count ? all[i + 1] : nil
    if scalar.isASCII { return scalar.isHidden }
    if scalar == "\u{FE0F}" { // asks for the picture of a sign that is text by itself; behind any other it can't be seen
      return !(before?.isPicture == true && before?.properties.isEmojiPresentation == false || after == "\u{20E3}" && before.map { "0123456789#*".unicodeScalars.contains($0) } == true)
    }
    if scalar == "\u{20E3}" { return before != "\u{FE0F}" }
    if scalar == "\u{200D}" || scalar == "\u{200C}" {
      if before?.properties.canonicalCombiningClass == .virama { return after?.properties.isAlphabetic != true }
      return scalar == "\u{200C}" || !(before == "\u{FE0F}" || before?.isPicture == true) || after?.isPicture != true
    }
    if scalar.isHidden || scalar.isRightToLeft || twinPictures.contains(scalar) || isBox(scalar) { return true }
    if scalar.properties.isEmojiModifier { return before?.properties.isEmojiModifierBase != true }
    if scalar == "\u{2013}" { // it looks most like the plain one: clear only by itself or between numbers
      let isByItself = before?.isGap != false && after?.isGap != false, isRange = [before, after].allSatisfy { $0.map { ("0"..."9").contains($0) } == true }
      return !isByItself && !isRange
    }
    if dashes.contains(scalar) { return after?.isGap == false && before?.isGap != false }
    if scalar == "\u{2019}" { return !(before?.properties.isAlphabetic == true && after?.properties.isAlphabetic == true) }
    if bars.contains(scalar) || lines.contains(scalar), isRun(all, i) { return true }
    if strokes.contains(scalar) { return !(before.map(isJoined) == true || after.map(isJoined) == true) }
    if scalar == "\u{964}" || scalar == "\u{965}" || scalar == "\u{970}" { return before.map { (0x900...0xDFF).contains($0.value) } != true }
    switch scalar.properties.generalCategory {
    case .nonspacingMark, .spacingMark, .enclosingMark: return isLooseMark(all, i)
    case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: if !isKnownLetter(scalar) { return true }
    case .decimalNumber: if !isIndic(scalar) || [before, after].compactMap({ $0 }).contains(where: { $0.isASCII && $0.isWord }) { return true }
    case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation, .initialPunctuation, .finalPunctuation, .otherPunctuation,
         .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol, .spaceSeparator:
      return !scalar.isPicture && !signs.contains(scalar) && !forms.contains(scalar)
    case .otherNumber: return !forms.contains(scalar) // old counting signs are mostly strokes
    default: return true
    }
    // Another form of a plain character: full-width, mathematical, a ligature.
    return !forms.contains(scalar) && String(scalar).precomposedStringWithCompatibilityMapping.unicodeScalars.allSatisfy(\.isASCII)
  }

  /// Two or more upright strokes side by side look like `||`, and two or more level ones at the start of a word like `--`.
  /// Behind a letter of their own kind level ones only draw out its sound, as in そーー.
  private static func isRun(_ all: [Unicode.Scalar], _ i: Int) -> Bool {
    let kind = bars.contains(all[i]) ? bars : lines
    let start = (all[..<i].lastIndex { !kind.contains($0) } ?? -1) + 1, end = all[i...].firstIndex { !kind.contains($0) } ?? all.count
    return end - start > 1 && (kind == bars || start == 0 || !isJoined(all[start - 1]))
  }

  /// A mark that makes no letter with what is before it.
  private static func isLooseMark(_ all: [Unicode.Scalar], _ i: Int) -> Bool {
    let mark = all[i]
    guard mark.properties.canonicalCombiningClass != .overlay, mark.properties.generalCategory != .enclosingMark,
          let base = all[..<i].lastIndex(where: { !$0.isMark }) else { return true }
    if isIndic(mark) { // only on a letter of its own script
      return i - base > 4 || script(all[base]) != .other || !isIndic(all[base]) || all[base].value >> 7 != mark.value >> 7 && !(isMyanmar(mark) && isMyanmar(all[base]))
    }
    if mark == "\u{3099}" || mark == "\u{309A}" { return i - base > 1 || !(0x3040...0x30FF).contains(all[base].value) }
    var whole = String.UnicodeScalarView()
    whole.append(contentsOf: all[base...i])
    let letter = String(whole).precomposedStringWithCanonicalMapping.unicodeScalars
    return letter.count != 1 || !letter.first!.properties.isAlphabetic || !letter.first!.isASCII && !isKnownLetter(letter.first!)
  }

  /// Letters in everyday use somewhere. Rare Latin ones, small capitals and old scripts mostly serve as look-alikes.
  private static func isKnownLetter(_ scalar: Unicode.Scalar) -> Bool {
    switch script(scalar) {
    case .latin:
      let value = scalar.value
      return value != 0x17F && (0xAA...0x17F).contains(value) || (0x1E00...0x1EFF).contains(value) || (0x1CD...0x1DC).contains(value)
        || (0x218...0x21B).contains(value) || [0x1A0, 0x1A1, 0x1AF, 0x1B0].contains(value)
    case .greek, .cyrillic, .armenian, .other, .joined: return true
    case .none: return false
    }
  }

  /// The scripts of South and Southeast Asia, whose marks and digits are in everyday use.
  private static func isIndic(_ scalar: Unicode.Scalar) -> Bool { (0x900...0x109F).contains(scalar.value) || (0x1780...0x17FF).contains(scalar.value) }
  private static func isMyanmar(_ scalar: Unicode.Scalar) -> Bool { (0x1000...0x109F).contains(scalar.value) }

  /// What no font of the system has, and so shows as the same empty box as any other of these. AgentInkAppProbe finds them.
  private static func isBox(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x528...0x52D, 0x560, 0x9FC, 0x9FE, 0xC5C, 0xCDC, 0xCF3, 0xD81, 0xDE6...0xDEF, 0xE86, 0xE89, 0xE8C, 0xE8E...0xE93, 0xE98, 0xEA0, 0xEA8, 0xEA9, 0xEAC, 0xEBA, 0xECE, 0xEDE, 0xEDF,
         0x115A...0x115E, 0x11A3...0x11A7, 0x11FA...0x11FF, 0x31BC...0x31BF, 0x20000...0x323AF: true // the last are rare Han, of which a few have one
    default: false
    }
  }

  private static func isJoined(_ scalar: Unicode.Scalar) -> Bool { script(scalar) == .joined }

  private static func script(_ scalar: Unicode.Scalar) -> Script {
    guard scalar.properties.isAlphabetic else { return .none }
    switch scalar.value {
    case ..<0x2B0, 0x1D00...0x1DBF, 0x1E00...0x1EFF, 0x2C60...0x2C7F, 0xA720...0xA7FF, 0xAB30...0xAB6F: return .latin
    case 0x370...0x3FF, 0x1F00...0x1FFF: return .greek
    case 0x400...0x52F: return .cyrillic
    case 0x531...0x587: return .armenian
    case 0x900...0x109F, 0x10D0...0x10FF, 0x1200...0x137F, 0x1780...0x18AF: return .other
    // Written without spaces, and often beside Latin words.
    case 0x1100...0x11FF, 0x3005...0x3007, 0x3040...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7A3, 0x20000...0x323AF: return .joined
    default: return .none
    }
  }

  private static func set(_ text: String) -> Set<Unicode.Scalar> { Set(text.unicodeScalars) }
  /// Letters with a Latin twin.
  private static let twins = set("аеорсухкьіјѕһԁԛԝӏүАВЕЅІЈКМНОРСТУХҮԚԜӀ" + "οορνυικϲϳΑΒΕΖΗΙΚΜΝΟΡΤΥΧϹͿ" + "օոսհցզյգՕՏՍԼ")
  /// Signs that look like nothing in ASCII. Never one that reads as a quote, a stroke, a dot, a dash, an arrowhead or a
  /// currency's S, nor the brackets that Orbit marks odd characters with.
  private static let signs = set("€£¥₹₩₽₺¢§¶°©®•¿¡±÷≈≠≤≥∞√∑∆π←↑→↓↔⇒⇐⇔⌘⌥⇧✓✗✘★☆●○■□◆◇☐☑☒♪、。「」『』【】《》")
  /// Emoji that do.
  private static let twinPictures = set("➖✖✳✴❇‼⁉〰▪▫💲🟰")
  private static let dashes = set("—―─━")
  /// Han and kana that are only a stroke, clear beside others of their kind.
  private static let strokes = set("ノ丿丨ㅣㄧㆍᅳᅵᆞ一ーㅡ丶ヽヾ〇ニ二ハ八エ工ロ口卜ト")
  private static let bars = set("丨ㅣᅵ"), lines = set("一ーㅡᅳ")
  private static let forms = set("ªº²³¹¼½¾™℠№℃℉…")
}

private extension Unicode.Scalar {
  var isShown: Bool { (" "..."~").contains(self) || self == "\n" || self == "\t" }
  var isGap: Bool { self == " " || self == "\n" || self == "\t" }
  var isMark: Bool { [.nonspacingMark, .spacingMark, .enclosingMark].contains(properties.generalCategory) }
  var isWord: Bool { properties.isAlphabetic || isMark || ("0"..."9").contains(self) }
  var isPicture: Bool { !isASCII && properties.isEmoji }
  var isRightToLeft: Bool {
    switch value {
    case 0x590...0x8FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF: true
    default: false
    }
  }
}
