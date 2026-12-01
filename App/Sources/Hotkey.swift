import AppKit
import Carbon.HIToolbox

/// Global hotkey via Carbon `RegisterEventHotKey`, the API that
/// sindresorhus/KeyboardShortcuts wraps. Walking skeleton: fixed ⌃⌘V (shadow-week key).
/// The configurable recorder (KeyboardShortcuts, ADR-0001) arrives with Settings,
/// pending the owner's approval to add that dependency.
@MainActor
final class Hotkey {
  private var ref: EventHotKeyRef?
  private var handler: EventHandlerRef?
  private let action: () -> Void

  init(keyCode: Int = kVK_ANSI_V, modifiers: Int = controlKey | cmdKey, action: @escaping () -> Void) {
    self.action = action
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    let context = Unmanaged.passUnretained(self).toOpaque()
    InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
      guard let context else { return OSStatus(eventNotHandledErr) }
      let hotkey = Unmanaged<Hotkey>.fromOpaque(context).takeUnretainedValue()
      MainActor.assumeIsolated { hotkey.action() }
      return noErr
    }, 1, &spec, context, &handler)
    let id = EventHotKeyID(signature: OSType(0x4F524254), id: 1)  // 'ORBT'
    RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), id, GetApplicationEventTarget(), 0, &ref)
  }
}

// temporary CI-32 proof: mixed docs + code must not skip tests
