import Foundation
import libxml2

/// Plain text from rich representations, without AppKit (ClipCore stays UI-free).
/// Used for search (F034–F036), plain-text paste of RTF/HTML-only items (F022),
/// and readable previews (story 54). Content: never logged.
public enum TextExtraction {
  /// A clip's text, for search, preview, saved text and a plain paste: of each item copied together, in
  /// order, its plain text, or if that is blank its RTF's text, or if that is blank its HTML's, or else the
  /// blank plain text after all.
  /// `formats` are in stored order, item by item, and `read` is asked only for those that are needed. With
  /// a `limit`, reading stops once the texts pass that many bytes. `goesOn` gets each text and says
  /// whether the next one is needed. `keepsBlank`: an item without plain text gives a blank HTML's or RTF's text, if not empty.
  static func texts<Stored, Failure: Error>(
    of formats: [(item: Int, type: String, data: Stored)], limit: Int? = nil, keepsBlank: Bool = false,
    read: (Stored) throws(Failure) -> Data, goesOn: (Data) -> Bool = { _ in true }
  ) throws(Failure) -> [(item: Int, data: Data)] {
    var found: [(item: Int, data: Data)] = [], size = 0, at = 0
    while at < formats.count {
      let item = formats[at].item
      var storedPlain: Stored?, storedRTF: Stored?, storedHTML: Stored?
      while at < formats.count, formats[at].item == item {
        let format = formats[at]
        switch format.type {
        case PasteboardTypes.plainText where storedPlain == nil: storedPlain = format.data
        case PasteboardTypes.rtf where storedRTF == nil: storedRTF = format.data
        case PasteboardTypes.html where storedHTML == nil: storedHTML = format.data
        default: break
        }
        at += 1
      }
      var plain: Data?, text: Data?, blank: Data?
      func readable(_ read: (Int?) -> String) -> Data? {
        if let text = Self.readable(limit, read) { return text }
        if keepsBlank, case let text = read(nil), !text.isEmpty { blank = Data(text.utf8) }
        return nil
      }
      if let storedPlain {
        let data = try read(storedPlain)
        plain = data
        if !isBlank(data) { text = data }
      }
      if text == nil, let storedRTF {
        let data = try read(storedRTF)
        text = readable { rtf(data, limit: $0) }
      }
      if text == nil, let storedHTML {
        let data = try read(storedHTML)
        text = readable { html(data, limit: $0) }
      }
      guard let chosen = text ?? plain ?? blank else { continue }
      found.append((item, chosen))
      size += chosen.count + 1
      if let limit, size > limit + 1 { break }
      if !goesOn(chosen) { break }
    }
    return found
  }

  /// A clip's texts as one, a line each, or nil if all are empty. Bytes that aren't UTF-8 become U+FFFD.
  static func joined(_ texts: [(item: Int, data: Data)]) -> String? {
    texts.allSatisfy { $0.data.isEmpty } ? nil : texts.map { String(decoding: $0.data, as: UTF8.self) }.joined(separator: "\n")
  }

  /// The clip's text, or `fallbackTitle` if it has none.
  /// Truncates at `limit` UTF-8 bytes on a Unicode scalar boundary with a trailing `"\n…"`.
  public static func previewText(
    from representations: [Representation],
    fallbackTitle: String,
    limit: Int = 64 * 1024
  ) -> String {
    let limit = max(0, limit)
    var left = limit, isCut = false
    var parts = texts(of: representations.map { ($0.pasteboardItem, $0.type, $0.data) }, limit: limit) { $0 }
    for at in parts.indices {
      let data = parts[at].data
      if data.count > left {
        // Back off past UTF-8 continuation bytes (10xxxxxx) so the cut never splits a scalar into a
        // trailing U+FFFD. Cut before decoding: a plain text can be far longer than its preview.
        var end = data.startIndex + left
        while end > data.startIndex, data[end] & 0xC0 == 0x80 { end -= 1 }
        parts[at].data = data[data.startIndex..<end]
        parts.removeSubrange((end == data.startIndex && at > 0 ? at : at + 1)...)
        isCut = true
        break
      }
      left = max(0, left - data.count - 1)
    }
    guard let text = joined(parts) else { return fallbackTitle }
    return isCut ? text + "\n…" : text
  }

  /// A rich text, or nil when all of it is blank. A blank start that was cut doesn't say so: only
  /// then is the rest read too, so that a preview is of the text that a paste and search use.
  private static func readable(_ limit: Int?, _ read: (Int?) -> String) -> Data? {
    let text = read(limit)
    if isBlank(text), text.utf8.count <= limit ?? Int.max || isBlank(read(nil)) { return nil }
    return Data(text.utf8)
  }

  /// A clip's plain text for its title, search and the ignore rules. Bytes that aren't UTF-8 become
  /// U+FFFD, as in the preview, so that one wrong byte doesn't hide the rest from them. The strict
  /// reading goes first: it drops a byte order mark, which would keep a rule with `^` from matching.
  static func plain(_ data: Data) -> String {
    if let text = String(data: data, encoding: .utf8) { return text }
    let mark: [UInt8] = [0xEF, 0xBB, 0xBF]
    return String(decoding: data.starts(with: mark) ? data.dropFirst(mark.count) : data, as: UTF8.self)
  }

  /// Whether a text holds only spaces, line ends and invisible marks. Reads no further than its first
  /// other character.
  static func isBlank(_ data: Data) -> Bool {
    for (at, byte) in data.enumerated() where byte != 0x20 && !(0x09...0x0D).contains(byte) {
      guard byte >= 0x80 else { return false }
      return isBlank(plain(data.dropFirst(at)))
    }
    return true
  }

  static func isBlank(_ text: String) -> Bool { text.unicodeScalars.allSatisfy(blank.contains) }

  /// The marks are the soft hyphen, joiners, spaces of no width and the marks of a writing direction.
  private static let blank = CharacterSet.whitespacesAndNewlines
    .union(CharacterSet(charactersIn: "\u{AD}\u{61C}\u{FEFF}"))
    .union(CharacterSet(charactersIn: "\u{200B}"..."\u{200F}"))
    .union(CharacterSet(charactersIn: "\u{202A}"..."\u{202E}"))
    .union(CharacterSet(charactersIn: "\u{2060}"..."\u{2069}"))

  /// The visible text of an RTF document: groups like the font and colour tables, and
  /// any `\*` destination, are skipped, and so is text that `\v` hides; `\par`/`\line` become newlines, `\tab` a tab, and words such as
  /// `\rquote` their character; a tab stands between the cells of a table's row, a newline after it;
  /// `\'hh` is read by the code page of the current font, or else of the document, and `\uN` as
  /// UTF-16 (skipping its stand-in).
  /// With a `limit`, scanning stops once the text passes `limit` UTF-8 bytes (previews need
  /// only a prefix); the result is then a prefix of the full extraction, longer than `limit`.
  public static func rtf(_ data: Data, limit: Int? = nil) -> String {
    let bytes = [UInt8](data)
    let stopAfter = limit ?? Int.max
    var emitted = 0
    var out = String.UnicodeScalarView()
    var groups: [(skipping: Bool, inRowEnd: Bool, hidden: Bool, ucSkip: Int, page: Int?, inFontTable: Bool)] = []
    var documentPage = 1252
    var page: Int?  // the current font's code page, when its font table entry names one
    var fontPages: [Int: Int] = [:]
    var listedFont: Int?
    var inFontTable = false
    var readBytes: [Int: String] = [:]  // by code page and one or two bytes
    var skipping = false
    var inRowEnd = false  // skipped as well, but for the \nestrow in it
    var hidden = false  // by \v: a cell in it still has its place in the row
    var ucSkip = 1
    var pendingSkip = 0
    var pendingHighSurrogate: UInt16?
    // The tab after a cell, or the line break after a row in a cell: written once more follows.
    var cellEnd: Unicode.Scalar?
    var i = 0

    func emit(_ scalar: Unicode.Scalar) {
      if pendingSkip > 0 { pendingSkip -= 1; return }
      pendingHighSurrogate = nil
      if !skipping, !hidden { write(scalar) }
    }

    func write(_ scalar: Unicode.Scalar) {
      if cellEnd != nil {
        writeCellEnd()
        if emitted > stopAfter { return }  // the limit and one character, no more
      }
      out.append(scalar)
      emitted += scalar.utf8.count
    }

    func writeCellEnd() {
      if let end = cellEnd { out.append(end); emitted += 1 }
      cellEnd = nil
    }

    func read(_ page: Int, _ first: UInt8, _ second: UInt8? = nil) -> String {
      let key = page << 17 | Int(first) << 9 | (second.map { Int($0) + 1 } ?? 0)  // a zero byte isn't "none"
      if let known = readBytes[key] { return known }
      let text = String(data: Data([first] + (second.map { [$0] } ?? [])), encoding: Self.encoding(page)) ?? ""
      readBytes[key] = text
      return text
    }

    /// Emits a byte of the current code page, with the second byte of a Chinese, Japanese or Korean
    /// letter: another \'hh or a plain character. `next` is where it would be; returns where to go on.
    func emitByte(_ byte: UInt8, before next: Int) -> Int {
      if pendingSkip > 0 { pendingSkip -= 1; return next }
      let page = page ?? documentPage
      var text = "", end = next
      if Self.startsPair(byte, page: page) {
        while end < bytes.count, bytes[end] == UInt8(ascii: "\r") || bytes[end] == UInt8(ascii: "\n") { end += 1 }
        if end < bytes.count, bytes[end] != UInt8(ascii: "{"), bytes[end] != UInt8(ascii: "}") {
          var second: UInt8? = bytes[end]
          end += 1
          if second == UInt8(ascii: "\\") {
            second = end < bytes.count ? bytes[end] : nil
            end += 1
            if second == UInt8(ascii: "'") {
              second = Self.hexByte(bytes, at: end)
              end += 2
            } else if let sign = second, !"\\{}".utf8.contains(sign) {
              second = nil  // a control word or symbol, such as \~
            }
          }
          if let second { text = read(page, byte, second) }
        }
      }
      if text.isEmpty { (text, end) = (read(page, byte), next) }
      if text.isEmpty { text = read(1252, byte) }
      // Not forEach(emit): `emit` as a value makes every letter of the document slower.
      for scalar in text.unicodeScalars where emitted <= stopAfter { emit(scalar) }
      return end
    }

    while i < bytes.count, emitted <= stopAfter {
      let c = bytes[i]
      switch c {
      case UInt8(ascii: "{"):
        groups.append((skipping, inRowEnd, hidden, ucSkip, page, inFontTable))
        pendingSkip = 0  // a brace ends the stand-in
        i = Self.afterLineEnds(bytes, from: i + 1)
        // A group that starts with a known non-text destination is skipped whole.
        if let word = Self.controlWord(bytes, at: i), Self.skippedDestinations.contains(word) { skipping = true }
        if i + 1 < bytes.count, bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "*") {
          // This one holds the end of a row of a table in a cell.
          inRowEnd = !skipping && Self.controlWord(bytes, at: Self.afterLineEnds(bytes, from: i + 2)) == "nesttableprops"
          skipping = true
        }
      case UInt8(ascii: "}"):
        (skipping, inRowEnd, hidden, ucSkip, page, inFontTable) = groups.popLast() ?? (false, false, false, 1, nil, false)
        pendingSkip = 0
        i += 1
      case UInt8(ascii: "\\"):
        i += 1
        guard i < bytes.count else { break }
        let next = bytes[i]
        if next == UInt8(ascii: "\\") || next == UInt8(ascii: "{") || next == UInt8(ascii: "}") {
          emit(Unicode.Scalar(next))
          i += 1
        } else if next == UInt8(ascii: "'") {
          if let byte = Self.hexByte(bytes, at: i + 1) { i = emitByte(byte, before: i + 3) } else { i += 1 }
        } else if Self.isLetter(next) {
          var j = i
          while j < bytes.count, Self.isLetter(bytes[j]) { j += 1 }
          let word = String(decoding: bytes[i..<j], as: UTF8.self)
          var k = j
          if k < bytes.count, bytes[k] == UInt8(ascii: "-") { k += 1 }
          while k < bytes.count, bytes[k] >= 48, bytes[k] <= 57 { k += 1 }
          let parameter = k > j ? Int(String(decoding: bytes[j..<k], as: UTF8.self)) : nil
          if k < bytes.count, bytes[k] == UInt8(ascii: " ") { k += 1 }  // the delimiter space
          i = k
          // As a stand-in a whole control word counts as one character, and still does its work. Another
          // \uN is never a stand-in: an emoji can be two codes in a row.
          let isStandIn = pendingSkip > 0, left = max(0, pendingSkip - 1)
          pendingSkip = 0
          defer { if word != "u" { pendingSkip = left } }
          switch word {
          case "par", "line": emit("\n")
          case "tab": emit("\t")
          case "uc": ucSkip = max(0, parameter ?? 1)
          case "u":
            if let parameter {
              let unit = UInt16(truncatingIfNeeded: parameter < 0 ? parameter + 65_536 : parameter)
              if UTF16.isLeadSurrogate(unit) {
                pendingHighSurrogate = hidden ? nil : unit
              } else if let high = pendingHighSurrogate, UTF16.isTrailSurrogate(unit) {
                let value = 0x10000 + ((UInt32(high) - 0xD800) << 10) + (UInt32(unit) - 0xDC00)
                if let scalar = Unicode.Scalar(value) { emit(scalar) }
              } else if let scalar = Unicode.Scalar(unit) {
                emit(scalar)
              }
              pendingSkip = ucSkip
            }
          case "pc": documentPage = 437
          case "f": if inFontTable { listedFont = parameter } else { page = parameter.flatMap { fontPages[$0] } }
          default:
            // Looked up, as each further case makes every word slower. The shortest has 3 letters. Many
            // words are shorter (\f, \fs, \cf, \b) and needn't be looked up.
            guard word.utf8.count > 2 else {
              if word == "v" { hidden = parameter != 0 }
              break
            }
            guard let meaning = Self.wordMeanings[word] else { break }
            switch meaning {
            case .character(let character): if !isStandIn { emit(character) }
            case .hiddenGroup: skipping = true
            case .lineBreak: emit("\n")
            case .documentPage(let known): documentPage = known ?? parameter ?? 1252
            case .fontTable: (skipping, inFontTable) = (true, true)
            case .fontCharset:
              if inFontTable, let listedFont { fontPages[listedFont] = parameter.flatMap { Self.charsetPages[$0] } }
            case .plain: (page, hidden) = (nil, false)
            // That many bytes follow which aren't RTF: a brace in them is no brace.
            // A count too big for an Int is past the end as well.
            case .binaryData:
              let tooBig = parameter == nil && j < k && Self.isDigit(bytes[j])
              i += min(max(0, parameter ?? (tooBig ? .max : 0)), bytes.count - i)
            case .cell where !skipping:
              // The last row of a table in this cell needs no line break of its own.
              if cellEnd == "\t" { writeCellEnd() }
              cellEnd = "\t"
            case .nestedCell where !skipping:
              writeCellEnd()
              cellEnd = "\t"
            case .nestedRow where !skipping || inRowEnd: cellEnd = "\n"
            case .row where !skipping:
              (cellEnd, pendingHighSurrogate) = (nil, nil)
              write("\n")
            case .cell, .nestedCell, .nestedRow, .row: break
            }
          }
        } else {
          // Control symbols: \~ and \_ don't break a line, \- (nothing) only allows a break.
          switch next {
          case UInt8(ascii: "~"): emit(" ")
          case UInt8(ascii: "_"): emit("-")
          case UInt8(ascii: "\r"), UInt8(ascii: "\n"):
            // The same as \par, and like it a break even as a stand-in. Of \r\n, the \n is no text.
            let left = max(0, pendingSkip - 1)
            pendingSkip = 0
            emit("\n")
            pendingSkip = left
          default: if pendingSkip > 0 { pendingSkip -= 1 }
          }
          i += 1
        }
      case UInt8(ascii: "\r"), UInt8(ascii: "\n"):
        i += 1
      default:
        guard c >= 0x80 else {
          let isText = pendingSkip == 0 && !skipping && !hidden
          emit(Unicode.Scalar(c))
          i += 1
          // Most of a document is runs of plain letters, and nothing waits any more once one is written.
          if isText {
            let start = i, end = min(bytes.count, i + min(bytes.count, max(0, stopAfter - emitted + 1)))
            while i < end, Self.isPlainRTF(bytes[i]) {
              out.append(Unicode.Scalar(bytes[i]))
              i += 1
            }
            emitted += i - start
          }
          break
        }
        // Raw non-ASCII bytes: a valid UTF-8 sequence if there is one (some writers emit
        // UTF-8 directly), otherwise a byte of the code page.
        let length = c >= 0xF0 ? 4 : c >= 0xE0 ? 3 : c >= 0xC0 ? 2 : 1
        if length > 1, i + length <= bytes.count,
           let scalar = String(bytes: bytes[i..<(i + length)], encoding: .utf8)?.unicodeScalars.first {
          emit(scalar)
          i += length
        } else {
          i = emitByte(c, before: i + 1)
        }
      }
    }
    return String(out)
  }

  /// The visible text of an HTML fragment: tags dropped, `script`/`style`/`head` contents
  /// skipped, `<br>`, the end of a block and text beside one give newlines, common entities decoded. A tab stands between the
  /// cells of a table's row, a newline after it.
  /// Runs in linear time even on inputs with many unmatched `<` characters.
  /// With a `limit`, scanning stops once the text passes `limit` UTF-8 bytes (previews need
  /// only a prefix); the result is then a prefix of the full extraction, longer than `limit`.
  public static func html(_ data: Data, limit: Int? = nil) -> String {
    let bytes = [UInt8](data)
    let stopAfter = limit ?? Int.max
    var out: [UInt8] = []
    var i = 0
    var inHead = false
    var hasClosingAngle = true
    var quotesEnd = true
    var tables = OpenTables(limit: stopAfter)
    var inTable = false
    var line = OpenLine(limit: stopAfter)
    while i < bytes.count, out.count <= stopAfter {
      let c = bytes[i]
      if c == UInt8(ascii: "<"), hasClosingAngle, i + 1 < bytes.count {
        let next = bytes[i + 1]
        let closing = next == UInt8(ascii: "/")
        let nameStart = closing ? i + 2 : i + 1
        if next == UInt8(ascii: "!"), bytes[(i + 1)...].starts(with: "!--".utf8) {
          // From the "--" on, as "<!-->" is a whole comment.
          i = Self.endOfComment(in: bytes, from: i + 2)
          continue
        }
        // "a < b > c" does not start a tag name. Keep the "<" without scanning ahead for ">".
        if (nameStart < bytes.count && isLetter(bytes[nameStart])) || next == UInt8(ascii: "!") || next == UInt8(ascii: "?") {
          var tagEnd = quotesEnd && isLetter(next) ? Self.endOfTag(in: bytes, from: nameStart) : nil
          if tagEnd == nil {
            tagEnd = bytes[nameStart...].firstIndex(of: UInt8(ascii: ">"))
            if isLetter(next) { quotesEnd = false }
          }
          if let close = tagEnd {
            // The whole name, up to a space or a "/": <td-box> is no cell.
            let nameEnd = bytes[nameStart..<close].firstIndex { isSpace($0) || $0 == UInt8(ascii: "/") } ?? close
            let name = String(decoding: bytes[nameStart..<nameEnd], as: UTF8.self).lowercased()
            i = close + 1
            guard let meaning = Self.tagMeanings[name] else { continue }
            if !closing, meaning == .rawText, bytes[close - 1] != UInt8(ascii: "/") {
              // Only its own end tag ends it: a "<" inside is text, as in "if (a < b)" or "a<b".
              i = Self.endOfRawText(name, in: bytes, from: close + 1)
              continue
            }
            if inHead {
              // The end tag may be left out: the body ends the head too.
              if meaning == (closing ? .head : .body) { inHead = false }
              continue
            }
            switch meaning {
            case .head:
              if !closing, bytes[close - 1] != UInt8(ascii: "/") { inHead = true }
            case .table:
              if name == "table" {
                if !inTable, !closing { line.start(after: out) }
              } else if closing {
                if name == "tr" { line.end(to: &out) }
              } else if name != "tr" {
                line.breakLine(to: &out)
              }
              let isLayout = !closing && name == "table" && Self.isLayoutTable(bytes[nameEnd..<close])
              tables.read(name, closing: closing, isLayout: isLayout, to: &out)
              inTable = tables.isOpen
            case .preformatted where !closing:
              if inTable { tables.openPre() } else { line.start(after: out) }
              // As in browsers, a line end right after the tag is no text. After text it is the line break.
              if !(inTable ? tables.breakWaits : line.waits) {
                if bytes[i...].starts(with: "\r\n".utf8) { i += 2 } else if i < bytes.count, isLineEnd(bytes[i]) { i += 1 }
              }
            case .preformatted where inTable: tables.closePre(after: out)
            case .paragraph where !closing: break
            case .lineBreak, .paragraph, .block, .preformatted, .section:
              if meaning == .section || (!closing && meaning != .lineBreak) {
                if inTable { tables.startLine() } else { line.start(after: out) }
              } else if inTable {
                tables.hold([UInt8(ascii: "\n")], after: out)
              } else {
                line.end(to: &out)
                if out.count <= stopAfter { out.append(UInt8(ascii: "\n")) }
              }
            case .rawText, .body: break
            }
            continue
          }
          hasClosingAngle = false
        }
      }
      if !inHead, c == UInt8(ascii: "&"),
         let semicolon = bytes[(i + 1)..<min(i + 12, bytes.count)].firstIndex(of: UInt8(ascii: ";")),
         let decoded = Self.entity(String(decoding: bytes[(i + 1)..<semicolon], as: UTF8.self)) {
        i = semicolon + 1
        let text = Array(decoded.utf8)
        if line.waits, !(inTable && isSpace(text[0])) {
          if isSpace(text[0]) {
            _ = line.holdSpaces(in: text, from: 0, to: &out)
            if line.waits { continue }
          } else {
            line.breakLine(to: &out)
          }
        }
        if inTable { tables.add(text[...], to: &out) } else { append(text[...], limit: stopAfter, to: &out) }
        continue
      }
      if inTable, !inHead, isSpace(c) {
        i = tables.holdSpaces(in: bytes, from: i, after: out)
        continue
      }
      if line.waits, !inHead {
        if isSpace(c) { i = line.holdSpaces(in: bytes, from: i, to: &out) } else { line.breakLine(to: &out) }
        continue
      }
      // The text up to the next "<" or "&", or until the limit is passed. A letter goes in whole, so
      // that a limit never cuts one. It has 4 bytes at most: a longer run is wrong bytes, and the limit
      // has to see those too.
      let start = i, end = min(bytes.count, i + 1 + min(bytes.count, stopAfter - out.count))
      repeat { i += 1 } while i < end && bytes[i] != UInt8(ascii: "<") && bytes[i] != UInt8(ascii: "&")
      let letterEnd = min(i + 3, bytes.count)
      while i < letterEnd, bytes[i] & 0xC0 == 0x80 { i += 1 }
      if inHead { continue }
      if inTable { tables.add(bytes[start..<i], to: &out) } else { out += bytes[start..<i] }
    }
    if i >= bytes.count {
      if inTable { tables.endCell(to: &out) }
      line.end(to: &out)
    }
    return String(decoding: out, as: UTF8.self)
  }

  /// Whether the attributes of a `<table>` say that it only lays out a page, as in many mails: its
  /// role is "presentation" or "none".
  private static func isLayoutTable(_ attributes: ArraySlice<UInt8>) -> Bool {
    var rest = attributes
    while let start = rest.firstIndex(where: { !isSpace($0) && $0 != UInt8(ascii: "/") }) {
      rest = rest[start...]
      let nameEnd = rest.dropFirst().firstIndex { isSpace($0) || "=/".utf8.contains($0) } ?? rest.endIndex
      let name = rest[..<nameEnd]
      rest = rest[nameEnd...].drop(while: isSpace)
      guard rest.first == UInt8(ascii: "=") else { continue }
      rest = rest.dropFirst().drop(while: isSpace)
      let value: ArraySlice<UInt8>
      if let quote = rest.first, quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") {
        value = rest.dropFirst().prefix { $0 != quote }
        rest = rest[value.endIndex...].dropFirst()
      } else {
        value = rest.prefix { !isSpace($0) }
        rest = rest[value.endIndex...]
      }
      if String(decoding: name, as: UTF8.self).lowercased() == "role" {
        let role = String(decoding: value.drop(while: isSpace).prefix { !isSpace($0) }, as: UTF8.self).lowercased()
        return role == "presentation" || role == "none"
      }
    }
    return false
  }

  /// The `>` that ends a start tag: not one in a quoted value. A quote counts only right after a `=`,
  /// so the one in `title=it's` doesn't. Nil when a quote is never closed.
  private static func endOfTag(in bytes: [UInt8], from start: Int) -> Int? {
    var quote: UInt8?
    var last: UInt8 = 0
    for i in start..<bytes.count {
      let c = bytes[i]
      if let open = quote {
        if c == open { (quote, last) = (nil, 0) }
      } else if c == UInt8(ascii: ">") {
        return i
      } else if last == UInt8(ascii: "="), c == UInt8(ascii: "\"") || c == UInt8(ascii: "'") {
        quote = c
      } else if c > 0x20 {
        last = c
      }
    }
    return nil
  }

  /// Where the text after the next `-->` starts, or the end when there is none, as in browsers.
  private static func endOfComment(in bytes: [UInt8], from start: Int) -> Int {
    var i = start + 2
    while i < bytes.count, let close = bytes[i...].firstIndex(of: UInt8(ascii: ">")) {
      if bytes[close - 1] == UInt8(ascii: "-"), bytes[close - 2] == UInt8(ascii: "-") { return close + 1 }
      i = close + 1
    }
    return bytes.count
  }

  /// Where the text after `</name …>` starts, or the end when `name` is never closed.
  private static func endOfRawText(_ name: String, in bytes: [UInt8], from start: Int) -> Int {
    let name = Array(name.utf8)
    var i = start
    while let open = bytes[i...].firstIndex(of: UInt8(ascii: "<")) {
      i = open + 1
      let end = open + 2 + name.count
      // Only a space, a "/" or a ">" ends the name: `"</script" + ">"` is a script's own text.
      guard end < bytes.count, bytes[i] == UInt8(ascii: "/"), " \t\n\u{C}\r/>".utf8.contains(bytes[end]),
            zip(bytes[(open + 2)..<end], name).allSatisfy({ $0 | 0x20 == $1 }) else { continue }
      return bytes[end...].firstIndex(of: UInt8(ascii: ">")).map { $0 + 1 } ?? bytes.count
    }
    return bytes.count
  }

  private static let skippedDestinations: Set<String> = [
    "fonttbl", "colortbl", "stylesheet", "info", "pict", "header", "footer", "headerl", "headerr",
    "footerl", "footerr", "footnote", "listtable", "listoverridetable", "rsidtbl", "generator",
    "xmlnstbl", "themedata", "colorschememapping", "latentstyles", "datastore", "object", "fldinst",
    "nonesttables",
  ]
  /// The control words that stand for a character (RTF 1.9.1, pages 142 to 144). Not those whose text
  /// only a printed page has, such as `\chdate` and `\chpgn`.
  private static let characterWords: [String: Unicode.Scalar] = [
    "emdash": "—", "endash": "–", "bullet": "•", "lquote": "‘", "rquote": "’", "ldblquote": "“", "rdblquote": "”",
    "emspace": "\u{2003}", "enspace": "\u{2002}", "qmspace": "\u{2005}", "zwbo": "\u{200B}", "zwnbo": "\u{2060}",
    "zwj": "\u{200D}", "zwnj": "\u{200C}", "ltrmark": "\u{200E}", "rtlmark": "\u{200F}", "column": "\n",
  ]
  private enum WordMeaning {
    case character(Unicode.Scalar), hiddenGroup, binaryData, cell, row, nestedCell, nestedRow
    case lineBreak, documentPage(Int?), fontTable, fontCharset, plain
  }
  /// All in one table, so that a word is looked up once.
  private static let wordMeanings: [String: WordMeaning] = characterWords.mapValues(WordMeaning.character)
    .merging(skippedDestinations.map { ($0, .hiddenGroup) }) { character, _ in character }
    .merging([
      "bin": .binaryData, "cell": .cell, "row": .row, "nestcell": .nestedCell, "nestrow": .nestedRow,
      "sect": .lineBreak, "page": .lineBreak, "ansicpg": .documentPage(nil), "mac": .documentPage(10000),
      "pca": .documentPage(850), "fonttbl": .fontTable, "fcharset": .fontCharset, "plain": .plain,
    ]) { $1 }

  /// The code page of each `\fcharsetN` (RTF 1.9.1, page 19). 1, the default, is the document's own.
  /// Symbol (2) has no letters of its own to look up; its bullets read well as Windows-1252.
  private static let charsetPages: [Int: Int] = [
    0: 1252, 2: 1252, 77: 10000, 78: 10001, 79: 10003, 80: 10008, 81: 10002, 83: 10005, 84: 10004, 85: 10006,
    86: 10081, 87: 10021, 88: 10029, 89: 10007, 128: 932, 129: 949, 130: 1361, 134: 936, 136: 950, 161: 1253,
    162: 1254, 163: 1258, 177: 1255, 178: 1256, 186: 1257, 204: 1251, 222: 874, 238: 1250, 254: 437, 255: 850,
  ]

  /// Windows-1252 for a code page that macOS doesn't know.
  private static func encoding(_ page: Int) -> String.Encoding {
    let known = CFStringConvertWindowsCodepageToEncoding(UInt32(clamping: page))
    guard known != kCFStringEncodingInvalidId else { return .windowsCP1252 }
    return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(known))
  }

  /// Whether `byte` is the first of the two bytes of a letter.
  private static func startsPair(_ byte: UInt8, page: Int) -> Bool {
    switch page {
    case 932, 10001: (0x81...0x9F).contains(byte) || (0xE0...0xFC).contains(byte)
    case 936, 949, 950, 1361, 10002, 10003, 10008: (0x81...0xFE).contains(byte)
    default: false
    }
  }

  private static func hexByte(_ bytes: [UInt8], at index: Int) -> UInt8? {
    guard index + 1 < bytes.count else { return nil }
    return UInt8(String(decoding: bytes[index...(index + 1)], as: UTF8.self), radix: 16)
  }

  private enum TagMeaning { case rawText, head, body, table, preformatted, lineBreak, paragraph, block, section }
  /// All in one table, so that a tag is looked up once. The end of a block is always a line break, that
  /// of a section only after text: its last block has written one already. The start of a block or a
  /// section is one after text, but that of a paragraph isn't: HTMLReadingTests has "After<p>more" as
  /// "Aftermore".
  private static let tagMeanings: [String: TagMeaning] = [
    "script": .rawText, "style": .rawText, "title": .rawText, "head": .head, "body": .body,
    "table": .table, "tr": .table, "td": .table, "th": .table, "pre": .preformatted, "br": .lineBreak,
    "p": .paragraph, "div": .block, "li": .block, "blockquote": .block,
    "h1": .block, "h2": .block, "h3": .block, "h4": .block, "h5": .block, "h6": .block,
    "address": .section, "article": .section, "aside": .section, "center": .section, "dd": .section,
    "details": .section, "dl": .section, "dt": .section, "fieldset": .section, "figcaption": .section,
    "figure": .section, "footer": .section, "form": .section, "header": .section, "hr": .section,
    "main": .section, "nav": .section, "ol": .section, "section": .section, "summary": .section, "ul": .section,
  ]

  /// Writes up to the limit and one character more, and nothing at all once the limit is passed. So
  /// what follows a part that was cut is never written, and the text stays a prefix of the full one.
  private static func append(_ text: ArraySlice<UInt8>, limit: Int, to out: inout [UInt8]) {
    let room = limit - out.count
    guard room >= 0 else { return }
    guard room < text.count else { out += text; return }
    var end = text.startIndex + room + 1
    let letterEnd = min(end + 3, text.endIndex)  // see `html` for wrong bytes
    while end < letterEnd, text[end] & 0xC0 == 0x80 { end += 1 }
    out += text[..<end]
  }

  /// The last line of the text outside tables. Text beside a block needs a line break between them, but
  /// only one: it waits for the next word, and a line end that comes before the word takes its place.
  private struct OpenLine {
    private(set) var waits = false
    private var spaces: [UInt8] = []  // those after the break that waits
    private let limit: Int
    private var readTo = 0  // no space is read twice, also with many tags after many spaces
    private var hadText = false

    init(limit: Int) { self.limit = limit }

    /// A block starts or ends here.
    mutating func start(after out: [UInt8]) {
      if !waits { waits = hasText(in: out) }
    }

    /// Holds the spaces from `start` on, up to a line end. Returns where they end.
    mutating func holdSpaces(in bytes: [UInt8], from start: Int, to out: inout [UInt8]) -> Int {
      var i = start
      while i < bytes.count, isSpace(bytes[i]), !isLineEnd(bytes[i]) { i += 1 }
      let room = limit - out.count - spaces.count
      spaces += room < i - start ? bytes[start..<i].prefix(max(0, room + 1)) : bytes[start..<i]
      if i < bytes.count, isLineEnd(bytes[i]) { end(to: &out) }
      return i
    }

    mutating func breakLine(to out: inout [UInt8]) {
      if waits { append([UInt8(ascii: "\n")], limit: limit, to: &out) }
      end(to: &out)
    }

    /// The line, or the whole text, ends without the break.
    mutating func end(to out: inout [UInt8]) {
      guard waits else { return }
      append(spaces[...], limit: limit, to: &out)
      spaces.removeAll(keepingCapacity: true)
      waits = false
    }

    private mutating func hasText(in out: [UInt8]) -> Bool {
      if let last = out[min(readTo, out.count)...].last(where: { isLineEnd($0) || !isSpace($0) }) {
        hadText = !isLineEnd(last)
      }
      readTo = out.count
      return hadText
    }
  }

  /// The HTML tables around the place that is being read, with what isn't yet known to be text. Its own
  /// type, so that a text without tables pays nothing for it.
  private struct OpenTables {
    /// Text can also stand outside a table's cells, as a caption does.
    private struct Table {
      var hasCell = false  // its current row
      var inCell = false
      var hasText = false  // the current cell, or the place between two cells
      var inPre = false  // its spaces are text, also with a line end among them
      var isLayout = false  // one space between cells, and none at their edges
      var rowStart = 0  // where the text of the current row starts, in a layout table
    }
    private var outer: [Table] = []
    private var table = Table()  // the innermost
    private(set) var isOpen = false
    private var held: [UInt8] = []  // spaces and line ends, until it's clear whether they are text
    private var heldLineEnd = false  // whether a line end is among them, also among those past the limit
    private var breakAt: Int?  // where among them a block starts or ends: a line break, if they hold none
    private var rowEnd = false  // the line break after a row of a table in a cell: written once more follows
    private var spaceWaits = false  // the space between the cells of a layout table: likewise
    private let limit: Int

    init(limit: Int) { self.limit = limit }

    private func write(_ text: ArraySlice<UInt8>, to out: inout [UInt8]) { append(text, limit: limit, to: &out) }

    private func write(_ sign: Unicode.Scalar, to out: inout [UInt8]) {
      if out.count <= limit { out.append(UInt8(ascii: sign)) }
    }

    mutating func hold(_ spaces: ArraySlice<UInt8>, after out: [UInt8]) {
      if !heldLineEnd { heldLineEnd = spaces.contains(where: isLineEnd) }
      keep(spaces, after: out)
    }

    /// Keeps no more than can be written.
    private mutating func keep(_ spaces: ArraySlice<UInt8>, after out: [UInt8]) {
      let room = limit - out.count - held.count
      guard room < spaces.count else { held += spaces; return }
      var end = spaces.startIndex + max(0, room + 1)
      if end < spaces.endIndex, spaces[end] & 0xC0 == 0x80 { end += 1 }  // the whole of a U+00A0
      held += spaces[..<end]
    }

    /// Holds all the spaces from `start` on, read only once. Returns where they end.
    mutating func holdSpaces(in bytes: [UInt8], from start: Int, after out: [UInt8]) -> Int {
      var i = start
      while i < bytes.count, bytes[i] == 0x20 { i += 1 }
      while i < bytes.count, isSpace(bytes[i]) {
        if isLineEnd(bytes[i]) { heldLineEnd = true }
        i += 1
      }
      keep(bytes[start..<i], after: out)
      return i
    }

    private mutating func dropHeld() {
      held.removeAll(keepingCapacity: true)
      (heldLineEnd, breakAt) = (false, nil)
    }

    mutating func add(_ text: ArraySlice<UInt8>, to out: inout [UInt8]) {
      let words = withoutEdges(text)
      guard !words.isEmpty else {
        hold(text, after: out)
        return
      }
      if words.startIndex > text.startIndex { hold(text[..<words.startIndex], after: out) }
      if spaceWaits, !rowEnd { write(" ", to: &out) }
      spaceWaits = false
      writeRowEnd(to: &out)
      let isIndent = table.inPre || (!heldLineEnd && !table.isLayout)
      if table.hasText, !heldLineEnd, let breakAt {
        write(held[..<breakAt], to: &out)
        write("\n", to: &out)
        write(held[breakAt...], to: &out)
      } else if table.hasText || (table.inCell && isIndent) {
        write(held[...], to: &out)
      }
      write(words, to: &out)
      dropHeld()
      if words.endIndex < text.endIndex { hold(text[words.endIndex...], after: out) }
      table.hasText = true
    }

    /// The text without the spaces at its edges. In a layout table U+00A0 (C2 A0) is one of them, as
    /// `&nbsp;` is, which is read as a plain space.
    private func withoutEdges(_ text: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
      var start = text.startIndex, end = text.endIndex
      while start < end {
        if isSpace(text[start]) {
          start += 1
        } else if table.isLayout, start + 1 < end, text[start] == 0xC2, text[start + 1] == 0xA0 {
          start += 2
        } else {
          break
        }
      }
      while start < end {
        if isSpace(text[end - 1]) {
          end -= 1
        } else if table.isLayout, start + 1 < end, text[end - 2] == 0xC2, text[end - 1] == 0xA0 {
          end -= 2
        } else {
          break
        }
      }
      return text[start..<end]
    }

    /// Ends the text of a cell, or of a place between cells. Spaces at its edge are the page's own
    /// layout when a line end is among them. Without one they stay, such as the indent of a line of code.
    mutating func endCell(to out: inout [UInt8]) {
      if table.inCell {
        if !heldLineEnd, !table.isLayout { write(held[...], to: &out) }
        rowEnd = false
      } else if table.hasText {
        rowEnd = true  // a caption, say, has its own line
      }
      dropHeld()
      (table.inCell, table.hasText, table.inPre) = (false, false, false)
    }

    /// Text beside a block has its own line.
    mutating func startLine() {
      if table.hasText, !breakWaits { breakAt = held.count }
    }

    var breakWaits: Bool { breakAt != nil }

    /// Preformatted text starts on a line of its own. The spaces before it are the page's layout.
    mutating func openPre() {
      dropHeld()
      startLine()
      table.inPre = true
    }

    mutating func closePre(after out: [UInt8]) {
      hold([UInt8(ascii: "\n")], after: out)
      table.inPre = false
    }

    private mutating func endRow(to out: inout [UInt8]) {
      endCell(to: &out)
      if outer.isEmpty { write("\n", to: &out) }
      rowEnd = !outer.isEmpty && (rowEnd || table.hasCell)
      if table.hasCell { spaceWaits = false }
      table.hasCell = false
    }

    private mutating func writeRowEnd(to out: inout [UInt8]) {
      if rowEnd { write("\n", to: &out) }
      rowEnd = false
    }

    mutating func read(_ name: String, closing: Bool, isLayout: Bool, to out: inout [UInt8]) {
      switch (name, closing) {
      case ("table", false):
        if isOpen {
          if table.hasText { rowEnd = true }  // a table starts on a line of its own
          dropHeld()
          outer.append(table)
        }
        (table, isOpen) = (Table(isLayout: isLayout), true)
      case ("table", true):
        guard isOpen else { return }
        if table.hasCell { endRow(to: &out) } else { endCell(to: &out) }
        if let around = outer.popLast() {
          table = around
          table.hasText = false
        } else {
          isOpen = false
          writeRowEnd(to: &out)
        }
      case ("tr", true):
        if isOpen { endRow(to: &out) } else { write("\n", to: &out) }
      case (_, true):
        if isOpen { endCell(to: &out) }
      case ("tr", false):
        isOpen = true  // perhaps a part of a table, without its own tag
        if table.hasCell { endRow(to: &out) } else { endCell(to: &out) }
      default:
        isOpen = true
        endCell(to: &out)
        writeRowEnd(to: &out)
        if table.isLayout {
          if !table.hasCell { table.rowStart = out.count }
          if out.count > table.rowStart { spaceWaits = true }  // an empty cell adds no second space
        } else if table.hasCell {
          spaceWaits = false
          write("\t", to: &out)
        }
        (table.hasCell, table.inCell) = (true, true)
      }
    }
  }

  private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }
  private static func isLineEnd(_ byte: UInt8) -> Bool { byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") }

  /// A character that is only itself in RTF: ASCII, but no line end, backslash or brace.
  private static func isPlainRTF(_ byte: UInt8) -> Bool {
    byte >= 0x20 && byte < 0x7B && byte != UInt8(ascii: "\\")
  }

  private static func isLetter(_ byte: UInt8) -> Bool {
    (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
  }

  private static func isDigit(_ byte: UInt8) -> Bool { byte >= 48 && byte <= 57 }

  /// A line end in the source of RTF means nothing.
  private static func afterLineEnds(_ bytes: [UInt8], from start: Int) -> Int {
    var i = start
    while i < bytes.count, isLineEnd(bytes[i]) { i += 1 }
    return i
  }

  private static func controlWord(_ bytes: [UInt8], at index: Int) -> String? {
    guard index + 1 < bytes.count, bytes[index] == UInt8(ascii: "\\"), isLetter(bytes[index + 1]) else { return nil }
    var j = index + 1
    while j < bytes.count, isLetter(bytes[j]) { j += 1 }
    return String(decoding: bytes[(index + 1)..<j], as: UTF8.self)
  }

  private static func entity(_ name: String) -> String? {
    switch name {
    case "amp": return "&"
    case "lt": return "<"
    case "gt": return ">"
    case "quot": return "\""
    case "apos": return "'"
    case "nbsp": return " "
    default:
      guard name.hasPrefix("#") else {
        // The 253 names of HTML 4, from macOS's own table. To C a name ends at a NUL.
        guard !name.utf8.contains(0) else { return nil }
        return htmlEntityLookup(name).flatMap { Unicode.Scalar($0.pointee.value) }.map { String(Character($0)) }
      }
      let digits = name.dropFirst()
      let value = digits.first == "x" || digits.first == "X"
        ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits, radix: 10)
      // As in browsers, these numbers mean the characters of Windows-1252, where it has one.
      if let value, 0x80...0x9F ~= value, let text = String(data: Data([UInt8(value)]), encoding: .windowsCP1252) { return text }
      return value.flatMap(Unicode.Scalar.init).map { String(Character($0)) }
    }
  }
}
