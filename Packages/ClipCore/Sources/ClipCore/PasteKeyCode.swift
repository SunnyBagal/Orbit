import Foundation

/// Resolves the virtual keycode for ⌘V paste across keyboard layouts
/// (SPEC: Paste, user story 42, Copy exactly #12 / Maccy 2.8.0 §6).
///
/// Layouts that switch to QWERTY while ⌘ is held (e.g. "Dvorak - QWERTY ⌘",
/// "bépo 1.1 - Azerty ⌘", identified by a trailing "⌘" in the localized name
/// or `com.apple.keylayout.DVORAK-QWERTYCMD`) always use the ANSI QWERTY V
/// keycode (`0x09`). Other layouts use the virtual keycode producing `"v"`
/// on the active layout (or ASCII-capable fallback for non-Latin layouts),
/// falling back to `qwertyV` when unavailable.
public enum PasteKeyCode {
  /// ANSI QWERTY virtual keycode for `V` (`kVK_ANSI_V`).
  public static let qwertyV: UInt16 = 0x09

  public struct LayoutInfo: Equatable, Sendable {
    public let inputSourceID: String
    public let localizedName: String
    public let keyCodeForV: UInt16?

    public init(inputSourceID: String, localizedName: String, keyCodeForV: UInt16?) {
      self.inputSourceID = inputSourceID
      self.localizedName = localizedName
      self.keyCodeForV = keyCodeForV
    }

    /// True when macOS switches the layout back to QWERTY while ⌘ is held.
    public var commandSwitchesToQWERTY: Bool {
      localizedName.hasSuffix("⌘")
        || inputSourceID.caseInsensitiveCompare("com.apple.keylayout.DVORAK-QWERTYCMD") == .orderedSame
    }
  }

  /// Resolves the virtual keycode to post with ⌘ for paste.
  public static func resolve(layout: LayoutInfo, fallbackKeyCodeForV: UInt16? = nil) -> UInt16 {
    if layout.commandSwitchesToQWERTY {
      return qwertyV
    }
    return layout.keyCodeForV ?? fallbackKeyCodeForV ?? qwertyV
  }
}
