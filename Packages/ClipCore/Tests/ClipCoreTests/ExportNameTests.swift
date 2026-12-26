import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Names of saved texts")
struct ExportNameTests {
  private func name(_ label: String) throws -> String {
    let folder = try makeTemporaryStoreDirectory("export-name")
    return try ClipboardExporter.exportSecureTextBundle([], into: folder, label: label).lastPathComponent
  }

  @Test("Accents and joined letters stay", arguments: [
    "Cafe\u{301}", "नमस्ते", "عَرَبِيّ", "ที่นี่", "한글", "می\u{200C}خواهم", "क्\u{200D}ष",
  ])
  func lettersStay(label: String) throws { #expect(try name(label).contains("-\(label)-")) }

  @Test("Signs and spaces still become one hyphen")
  func signs() throws { #expect(try name("a / b: 👩‍👩‍👧 c").contains("-a-b-c-")) }
}
