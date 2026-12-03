import KeyboardShortcuts

@MainActor
enum Hotkey {
  static let defaultShortcut = KeyboardShortcuts.Shortcut(.v, modifiers: [.control, .command])
  static let name = KeyboardShortcuts.Name("OrbitOpenHistory", initial: defaultShortcut)

  static func register(action: @escaping () -> Void) {
    KeyboardShortcuts.onKeyDown(for: name, action: action)
  }
}
