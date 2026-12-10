import AppKit
import Carbon.HIToolbox

/// Standalone runner counterpart of Paster's Carbon lookup; policy is shared with ClipCore.
@MainActor
enum PasteTrialKeyCode {
  static func isCommandV(_ event: CGEvent, keyCode: CGKeyCode = current()) -> Bool {
    event.flags.contains(.maskCommand)
      && event.getIntegerValueField(.keyboardEventKeycode) == Int64(keyCode)
  }

  /// Resolves the active keyboard layout's virtual keycode for ⌘V via Carbon TIS/UCKeyTranslate.
  static func current() -> CGKeyCode {
    guard let current = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else {
      return CGKeyCode(PasteKeyCode.qwertyV)
    }
    return keyCode(for: current)
  }

  static func keyCode(for current: TISInputSource) -> CGKeyCode {
    let layout = PasteKeyCode.LayoutInfo(
      inputSourceID: stringProperty(current, kTISPropertyInputSourceID),
      localizedName: stringProperty(current, kTISPropertyLocalizedName),
      keyCodeForV: virtualKeyCode(for: "v", in: current)
    )
    let fallback: UInt16?
    if layout.commandSwitchesToQWERTY || layout.keyCodeForV != nil {
      fallback = nil
    } else if let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() {
      fallback = virtualKeyCode(for: "v", in: ascii)
    } else {
      fallback = nil
    }
    return CGKeyCode(PasteKeyCode.resolve(layout: layout, fallbackKeyCodeForV: fallback))
  }

  private static func stringProperty(_ source: TISInputSource, _ key: CFString) -> String {
    guard let raw = TISGetInputSourceProperty(source, key) else { return "" }
    return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
  }

  private static func virtualKeyCode(for character: Character, in source: TISInputSource) -> UInt16? {
    guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
    let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
    let keyboardType = UInt32(LMGetKbdType())
    return data.withUnsafeBytes { buffer -> UInt16? in
      guard let layoutPtr = buffer.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
      for code in UInt16(0)..<UInt16(128) {
        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = UCKeyTranslate(
          layoutPtr,
          code,
          UInt16(kUCKeyActionDisplay),
          0,
          keyboardType,
          OptionBits(kUCKeyTranslateNoDeadKeysMask),
          &deadKeyState,
          chars.count,
          &length,
          &chars
        )
        guard status == noErr, length == 1 else { continue }
        if let scalar = UnicodeScalar(chars[0]), Character(scalar) == character {
          return code
        }
      }
      return nil
    }
  }
}
