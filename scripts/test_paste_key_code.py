"""Exercise the standalone guard without posting keys or changing input sources."""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent


class PasteKeyCodeTests(unittest.TestCase):
    def test_layout_lookup_and_command_v_events(self):
        with tempfile.TemporaryDirectory(prefix="orbit-layout-test-") as directory:
            work = Path(directory)
            main = work / "main.swift"
            main.write_text(r'''
import AppKit
import Carbon.HIToolbox

@MainActor
func verify() {
  for (id, expected): (String, CGKeyCode) in [
    ("com.apple.keylayout.US", 0x09),
    ("com.apple.keylayout.Dvorak", 0x2F),
    ("com.apple.keylayout.DVORAK-QWERTYCMD", 0x09),
  ] {
    let properties = [kTISPropertyInputSourceID as String: id] as CFDictionary
    let sources = TISCreateInputSourceList(properties, true).takeRetainedValue() as! [TISInputSource]
    precondition(!sources.isEmpty, "Required built-in test layout unavailable")
    let keyCode = PasteTrialKeyCode.keyCode(for: sources[0])
    precondition(keyCode == expected, "Unexpected layout V key")
    for down in [true, false] {
      let event = CGEvent(keyboardEventSource: nil, virtualKey: expected, keyDown: down)!
      event.flags = .maskCommand
      precondition(PasteTrialKeyCode.isCommandV(event, keyCode: keyCode))
      event.setIntegerValueField(.keyboardEventKeycode, value: Int64((expected + 1) % 128))
      precondition(!PasteTrialKeyCode.isCommandV(event, keyCode: keyCode))
    }
  }
  let current = PasteTrialKeyCode.current()
  for down in [true, false] {
    let event = CGEvent(keyboardEventSource: nil, virtualKey: current, keyDown: down)!
    event.flags = .maskCommand
    precondition(PasteTrialKeyCode.isCommandV(event))
    event.flags = [.maskCommand, .maskShift]
    precondition(PasteTrialKeyCode.isCommandV(event))
    event.flags = []
    precondition(!PasteTrialKeyCode.isCommandV(event))
    event.flags = .maskCommand
    event.setIntegerValueField(.keyboardEventKeycode, value: Int64((current + 1) % 128))
    precondition(!PasteTrialKeyCode.isCommandV(event))
  }
}
verify()
''')
            binary = work / "layout-check"
            subprocess.run([
                "xcrun", "swiftc", "-swift-version", "6", "-module-cache-path", str(work / "modules"),
                str(ROOT / "scripts/paste-key-code.swift"),
                str(ROOT / "Packages/ClipCore/Sources/ClipCore/PasteKeyCode.swift"),
                str(main), "-o", str(binary),
            ], check=True, stdout=subprocess.PIPE, text=True)
            subprocess.run([str(binary)], check=True, stdout=subprocess.PIPE, text=True)


if __name__ == "__main__":
    unittest.main()
