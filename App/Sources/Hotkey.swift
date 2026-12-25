import KeyboardShortcuts

@MainActor
enum Hotkey {
  static let defaultShortcut = KeyboardShortcuts.Shortcut(.v, modifiers: [.control, .command])
  static let name = KeyboardShortcuts.Name("OrbitOpenHistory", initial: defaultShortcut)

  /// Turns Collect on and off. Nothing until the person sets one in Settings.
  static let collect = KeyboardShortcuts.Name("OrbitCollect")

  static func registerCollect(action: @escaping () -> Void) {
    KeyboardShortcuts.onKeyDown(for: collect, action: action)
  }

  static func register(action: @escaping () -> Void) {
    KeyboardShortcuts.onKeyDown(for: name, action: action)
  }
}
