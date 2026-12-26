import ClipCore
import Foundation
import Testing

/// A preview needs the start of a clip only. What is written to find it is measured here, before it is clipped.
@Suite("A limited reading writes no more than its limit and one character")
struct WrittenSizeTests {
  private static let spaces = String(repeating: " ", count: 200_000), letters = String(repeating: "z", count: 70_000)

  private func check(_ data: Data, isRTF: Bool, limits: some Sequence<Int>) {
    let full = isRTF ? TextExtraction.rtf(data) : TextExtraction.html(data)
    for limit in limits {
      let part = isRTF ? TextExtraction.rtf(data, limit: limit) : TextExtraction.html(data, limit: limit)
      #expect(part.unicodeScalars.dropLast().reduce(0) { $0 + $1.utf8.count } <= limit, "\(part.utf8.count) bytes for a limit of \(limit)")
      #expect(Array(full.utf8).starts(with: Array(part.utf8)), "limit \(limit)")
      #expect(part.utf8.count > limit || part == full, "limit \(limit)")
    }
  }

  @Test("Spaces that wait in a table, and the long run after them", arguments: [
    "<table><tr><td>\(spaces)<span>\(letters)</span></td></tr></table>",
    "<td>\(spaces)</td>", "<td>a\(spaces)</td><td>b</td>", "<td>\(spaces)", "<td>a\(spaces)<b>\(letters)</b></td>",
    "<td>\(spaces)\n\(letters)</td>", "<table>a\(spaces)b", "<td>a<td>\(letters)", "<td><pre>\(spaces)\(letters)</pre></td>",
    "<table role=none><tr><td>a\(spaces)</td><td>\(spaces)\(letters)</td></tr></table>",
  ])
  func waitingSpaces(markup: String) { check(Data(markup.utf8), isRTF: false, limits: [0, 1, 8, 65_536]) }

  @Test("The tabs and line breaks of a table, before a letter of several bytes")
  func tableSigns() {
    let html = "<table><tr><td> é</td><td></td><td>  <table><tr><td></td><td>—</td></tr><tr><td>😀 </table></td><td>b</td></tr></table>c"
    check(Data(String(repeating: html, count: 4).utf8), isRTF: false, limits: 0..<120)
    let rtf = #"\'e9\cell\cell\u8212?\nestcell\nestcell{\*\nesttableprops\nestrow}\u-10179?\u-8704?\cell\row "#
    check(Data(("{\\rtf1 " + String(repeating: rtf, count: 4) + "}").utf8), isRTF: true, limits: 0..<120)
  }
}
