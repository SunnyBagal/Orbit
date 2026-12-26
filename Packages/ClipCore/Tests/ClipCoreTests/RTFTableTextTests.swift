import ClipCore
import Foundation
import Testing

/// A tab between the cells of a row and a line break after it, as spreadsheets write plain text.
/// macOS's own reader gives every cell a line of its own ("A\nB\n"), so it is a guide for the cells'
/// own text here, not for what stands between them.
@Suite("Cells of a table in RTF stay apart")
struct RTFTableTextTests {
  /// ROW in a body is the start of a table's row.
  private func read(_ body: String) -> String {
    let body = body.replacingOccurrences(of: "ROW", with: #"\trowd\cellx1000\cellx2000\cellx3000\pard\intbl"#)
    return TextExtraction.rtf(Data(("{\\rtf1\\ansi\\pard " + body + "}").utf8))
  }

  @Test("A tab between cells, a line break after a row", arguments: [
    (#"ROW A\cell B\cell C\cell\row\pard after"#, "A\tB\tC\nafter"),
    (#"ROW {A\cell }{B\cell }{\trowd\cellx1000\row }ROW C\cell D\cell\row"#, "A\tB\nC\tD\n"),
    (#"before\par ROW A\par A2\cell B\cell\row"#, "before\nA\nA2\tB\n"),
    (#"ROW A\cell B"#, "A\tB"),
  ])
  func cells(body: String, text: String) { #expect(read(body) == text) }

  @Test("Empty cells keep their place")
  func emptyCells() {
    #expect(read(#"ROW A\cell\cell C\cell\row\cell B\cell\cell\row after"#) == "A\t\tC\n\tB\t\nafter")
  }

  @Test("A table in a hidden group stays hidden")
  func hidden() { #expect(read(#"a{\*\note A\cell B\cell\row}b"#) == "ab") }

  /// The skipped row writes nothing, so nothing stands between the two halves. Main reads it so too.
  @Test("A row in a hidden group doesn't part the two halves of an emoji")
  func hiddenRowBetweenHalves() { #expect(read(#"\u-10179?{\*\x\row}\u-8704?"#) == "😀") }

  @Test("Removing extra spaces from a table's text keeps its columns")
  func extraSpaces() {
    #expect(TextChange.spaces.apply(to: read(#"ROW A  a \cell\cell C\cell\row"#)) == "A a\t\tC")
  }

  @Test("A limited reading is still a prefix of the full one")
  func limits() {
    let rows = String(repeating: #"\trowd A\rquote\cell\cell 1\nestcell 2\nestcell{\*\nesttableprops\nestrow}\cell\row "#, count: 30)
    let data = Data(("{\\rtf1 " + rows + "}").utf8), full = TextExtraction.rtf(data)
    #expect(full.hasPrefix("A’\t\t1"))
    for limit in 0..<80 {
      let part = TextExtraction.rtf(data, limit: limit)
      #expect(full.hasPrefix(part) && part.utf8.count > limit && part.utf8.count < limit + 8)
    }
  }

  @Test("Broken and endless tables are read in linear time", arguments: [
    "\\cell", "\\row", "\\nestcell", "{\\*\\nesttableprops\\nestrow}", "{\\*\\nesttableprops",
  ])
  func staysLinear(piece: String) {
    let data = Data(String(repeating: piece, count: 60_000).utf8), start = DispatchTime.now().uptimeNanoseconds
    _ = TextExtraction.rtf(data)
    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
    #expect(elapsedMs < 1_000, "\(piece) took \(elapsedMs) ms")
  }

  @Test("A table in a cell keeps its own cells and rows apart")
  func nested() {
    let end = #"{\nonesttables\par}"#, last = #"{\*\nesttableprops\trowd\cellx400\nestrow}"# + end
    let rowOne = #"\itap2 1\nestcell"# + end + #"2\nestcell"# + end + last
    let table = rowOne + #"\nestcell"# + end + #"4\nestcell"# + end + last
    #expect(read(#"ROW A\par"# + table + #"\pard\intbl\itap1\cell B\cell\row after"#) == "A\n1\t2\n\t4\tB\nafter")
    #expect(read("ROW " + table + #"\pard\intbl x\cell B\cell\row"#) == "1\t2\n\t4\nx\tB\n")
  }
}
