import ClipCore
import Testing

@Suite("Paste virtual keycode resolution (copy-exactly #12, issue 182)")
struct PasteKeyCodeTests {
  @Test("QWERTY-under-⌘ layouts force ANSI QWERTY V keycode")
  func qwertyUnderCommandUsesQwertyV() {
    let dvorakQwerty = PasteKeyCode.LayoutInfo(
      inputSourceID: "com.apple.keylayout.DVORAK-QWERTYCMD",
      localizedName: "Dvorak - QWERTY ⌘",
      keyCodeForV: 0x2F
    )
    #expect(dvorakQwerty.commandSwitchesToQWERTY)
    #expect(PasteKeyCode.resolve(layout: dvorakQwerty) == PasteKeyCode.qwertyV)

    let bepoAzerty = PasteKeyCode.LayoutInfo(
      inputSourceID: "org.example.keylayout.bepo-azerty-cmd",
      localizedName: "bépo 1.1 - Azerty ⌘",
      keyCodeForV: 0x0D
    )
    #expect(bepoAzerty.commandSwitchesToQWERTY)
    #expect(PasteKeyCode.resolve(layout: bepoAzerty) == PasteKeyCode.qwertyV)

    // Matches DVORAK-QWERTYCMD even if localized name omits the ⌘ glyph.
    let localizedIDOnly = PasteKeyCode.LayoutInfo(
      inputSourceID: "com.apple.keylayout.DVORAK-QWERTYCMD",
      localizedName: "Dvorak - QWERTY",
      keyCodeForV: 0x2F
    )
    #expect(localizedIDOnly.commandSwitchesToQWERTY)
    #expect(PasteKeyCode.resolve(layout: localizedIDOnly) == PasteKeyCode.qwertyV)
  }

  @Test("Plain non-QWERTY layouts use their active layout keycode for V")
  func plainNonQwertyUsesLayoutVKeyCode() {
    let plainDvorak = PasteKeyCode.LayoutInfo(
      inputSourceID: "com.apple.keylayout.Dvorak",
      localizedName: "Dvorak",
      keyCodeForV: 0x2F
    )
    #expect(!plainDvorak.commandSwitchesToQWERTY)
    #expect(PasteKeyCode.resolve(layout: plainDvorak) == 0x2F)

    let usQwerty = PasteKeyCode.LayoutInfo(
      inputSourceID: "com.apple.keylayout.US",
      localizedName: "U.S.",
      keyCodeForV: PasteKeyCode.qwertyV
    )
    #expect(!usQwerty.commandSwitchesToQWERTY)
    #expect(PasteKeyCode.resolve(layout: usQwerty) == PasteKeyCode.qwertyV)
  }

  @Test("Non-Latin layouts fall back to ASCII-capable layout V keycode, then ANSI V")
  func nonLatinFallsBackToAsciiLayoutThenAnsiV() {
    let russian = PasteKeyCode.LayoutInfo(
      inputSourceID: "com.apple.keylayout.Russian",
      localizedName: "Russian",
      keyCodeForV: nil
    )
    #expect(!russian.commandSwitchesToQWERTY)
    #expect(PasteKeyCode.resolve(layout: russian, fallbackKeyCodeForV: 0x2F) == 0x2F)
    #expect(PasteKeyCode.resolve(layout: russian, fallbackKeyCodeForV: nil) == PasteKeyCode.qwertyV)
  }
}
