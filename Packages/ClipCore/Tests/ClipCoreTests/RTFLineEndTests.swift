import ClipCore
import Foundation
import Testing

@Suite("A line end in the source of RTF means nothing")
struct RTFLineEndTests {
  private func read(_ body: String) -> String { TextExtraction.rtf(Data(("{\\rtf1\\ansi " + body + "}").utf8)) }

  /// END is the line end.
  @Test("A group is known by its name, whatever line ends stand before it", arguments: ["\r\n", "\n", "\r", "\r\n\r\n"], [
    (#"A{END\*\nesttableprops metadata\nestrow}B"#, "A\nB"), (#"A{\*END\nesttableprops metadata\nestrow}B"#, "A\nB"),
    (#"A{END\*\note secret}B"#, "AB"), (#"A{\*END\note secret}B"#, "AB"), (#"{END\fonttbl{\f0 Font;}}A"#, "A"),
    (#"A\nestcell{\*END\nesttableprops\nestrow}B\nestcell{END\*END\nesttableprops\nestrow}\cell\row"#, "A\nB\n"),
    (#"A{\*\note{END\*END\nesttableprops x\nestrow}}B"#, "AB"), (#"A{END b}"#, "A b"),
  ])
  func destinations(end: String, example: (String, String)) {
    #expect(read(example.0.replacingOccurrences(of: "END", with: end)) == example.1)
  }
}
