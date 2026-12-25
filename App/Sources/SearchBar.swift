import AppKit
import Carbon.HIToolbox
import ClipCore

/// The search bar at the top of the text panel. It filters both panels.
///
/// In hover mode it shows only its placeholder, and a click anywhere on it promotes the panels
/// to keyboard mode. In keyboard mode the text panel is key (it never activates Orbit), the bar
/// rests as first responder, and the first typed character starts the real field editor.
@MainActor
final class SearchBar: NSView, NSTextFieldDelegate {
  enum Action {
    case escape, preview, navigate(Int), page(Bool), paste(NSEvent.ModifierFlags), pins(PinShortcuts.Action)
  }

  nonisolated static let height: CGFloat = 35

  private let field = NSTextField()
  private let icon = NSImageView()
  private let previous = NSButton()
  private let next = NSButton()
  private let pausedTag = NSTextField(labelWithString: "Paused")
  private(set) var keyboard = false
  private var hasPages = false
  var onAction: ((Action) -> Void)?
  /// Asked first: a key that moves the open preview goes no further.
  var onPreviewKey: ((NSEvent) -> Bool)?
  var onQuery: ((String) -> Void)?
  /// A click on the bar while the panels are in hover mode.
  var onPromote: (() -> Void)?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.cornerCurve = .continuous
    layer?.cornerRadius = 12
    layer?.backgroundColor = NSColor(PanelBackgroundPalette.search).cgColor
    layer?.borderColor = NSColor(PanelBackgroundPalette.focusBorder).cgColor
    setAccessibilityElement(false)

    icon.image = StudyIcon.search.image(17)
    icon.contentTintColor = NSColor(PanelBackgroundPalette.primary)
    addSubview(icon)

    field.placeholderAttributedString = NSAttributedString(string: "Search clipboard", attributes: [
      .foregroundColor: NSColor(PanelBackgroundPalette.placeholder),
      .font: NSFont.systemFont(ofSize: 14),
    ])
    field.setAccessibilityLabel("Search clipboard history")
    field.delegate = self
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.usesSingleLineMode = true
    field.lineBreakMode = .byTruncatingTail
    field.textColor = NSColor(PanelBackgroundPalette.primary)
    field.font = .systemFont(ofSize: 14)
    (field.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false
    addSubview(field)

    pausedTag.font = .systemFont(ofSize: 10, weight: .semibold)
    pausedTag.textColor = .black
    pausedTag.alignment = .center
    pausedTag.wantsLayer = true
    pausedTag.drawsBackground = true
    pausedTag.backgroundColor = NSColor(srgbRed: 238 / 255, green: 173 / 255, blue: 42 / 255, alpha: 0.96)
    pausedTag.layer?.cornerRadius = 8
    pausedTag.layer?.cornerCurve = .continuous
    pausedTag.layer?.masksToBounds = true
    pausedTag.setAccessibilityLabel("Soltro capture paused")
    pausedTag.isHidden = true
    addSubview(pausedTag)

    configure(previous, symbol: "chevron.left", label: "Previous results page", action: #selector(previousPressed))
    configure(next, symbol: "chevron.right", label: "Next results page", action: #selector(nextPressed))
    updatePaging(previous: false, next: false)
  }

  required init?(coder: NSCoder) { nil }

  override var acceptsFirstResponder: Bool { keyboard }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  /// In hover mode the whole bar is one button that promotes to keyboard mode.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard !keyboard else { return super.hitTest(point) }
    return frame.contains(point) ? self : nil
  }

  override func mouseDown(with event: NSEvent) {
    if keyboard {
      window?.makeFirstResponder(field)
    } else {
      onPromote?()
    }
  }

  /// Hover mode shows the placeholder only; keyboard mode takes typing.
  func setKeyboard(_ keyboard: Bool) {
    self.keyboard = keyboard
    field.isEditable = keyboard
    field.isSelectable = keyboard
    // Like the Library's search field: an accent border while it takes the keyboard.
    layer?.borderWidth = keyboard ? 1 : 0
    updateControls()
  }

  func setPaused(_ paused: Bool) {
    pausedTag.isHidden = !paused
    updateControls()
  }

  var isPausedTagVisible: Bool { !pausedTag.isHidden }

  /// Rests the bar as first responder, ready for the first typed character.
  func rest() {
    window?.makeFirstResponder(self)
  }

  func clearField() {
    (field.currentEditor() as? NSTextView)?.string = ""
    field.stringValue = ""
  }

  func updatePaging(previous: Bool, next: Bool) {
    self.previous.isEnabled = previous
    self.next.isEnabled = next
    hasPages = previous || next
    updateControls()
  }

  var placeholder: String { field.placeholderAttributedString?.string ?? "" }
  var arePagingControlsVisible: Bool { !previous.isHidden }

  override func keyDown(with event: NSEvent) {
    guard keyboard else { return super.keyDown(with: event) }
    // With the resting bar as first responder, the first typed character gives the real
    // AppKit field editor focus. Subsequent edits and input methods work through that editor.
    if field.currentEditor() == nil,
       event.modifierFlags.intersection([.control, .command]).isEmpty,
       !event.modifierFlags.contains(.function),
       window?.makeFirstResponder(field) == true, let editor = field.currentEditor() {
      editor.keyDown(with: event)
    } else {
      super.keyDown(with: event)
    }
  }

  /// Called by the text panel for every key-down while it is key. Returns `true` when the
  /// event was an Orbit command, so the panel doesn't deliver it.
  func handleKeyDown(_ event: NSEvent) -> Bool {
    guard keyboard else { return false }
    let composing = (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
    if !composing, onPreviewKey?(event) == true { return true }
    guard let action = Self.action(for: event, query: query, composing: composing) else {
      // Typing while something else in the panel holds focus still goes to search.
      if let window, field.currentEditor() == nil, window.firstResponder !== self {
        rest()
      }
      return false
    }
    if case .preview = action, event.isARepeat { return true }
    if case .pins = action, event.isARepeat { return true }
    onAction?(action)
    return true
  }

  static func action(for event: NSEvent, query: String, composing: Bool = false) -> Action? {
    if composing { return nil }
    let key = Int(event.keyCode)
    let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
    if let pins = PinShortcuts.action(key, event.charactersIgnoringModifiers, flags) { return .pins(pins) }
    if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "y" { return .preview }
    switch key {
    case kVK_Return, kVK_ANSI_KeypadEnter: return .paste(flags)
    case kVK_Escape: return .escape
    case kVK_Space where query.isEmpty && flags.isEmpty: return .preview
    case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
      return flags.isEmpty ? .navigate(key) : nil
    case kVK_PageUp, kVK_PageDown: return flags.isEmpty ? .page(key == kVK_PageDown) : nil
    default: return nil
    }
  }

  private var query: String { field.currentEditor()?.string ?? field.stringValue }

  func controlTextDidChange(_ notification: Notification) {
    guard (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
    onQuery?(query)
  }

  override func layout() {
    super.layout()
    updateControls()
  }

  private func configure(_ button: NSButton, symbol: String, label: String, action: Selector) {
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
    button.setAccessibilityLabel(label)
    button.toolTip = label
    button.isBordered = false
    button.contentTintColor = NSColor(PanelBackgroundPalette.primary)
    button.target = self
    button.action = action
    addSubview(button)
  }

  private func updateControls() {
    let width = bounds.width
    let height = bounds.height
    icon.frame = NSRect(x: 13, y: (height - 17) / 2, width: 17, height: 17)
    previous.isHidden = !keyboard || !hasPages
    next.isHidden = previous.isHidden
    var trailing = width - 8
    if !next.isHidden {
      next.frame = NSRect(x: trailing - 20, y: (height - 24) / 2, width: 20, height: 24)
      previous.frame = NSRect(x: trailing - 40, y: (height - 24) / 2, width: 20, height: 24)
      trailing -= 44
    }
    if !pausedTag.isHidden {
      let tagWidth: CGFloat = 52
      pausedTag.frame = NSRect(x: trailing - tagWidth, y: (height - 16) / 2, width: tagWidth, height: 16)
      trailing -= tagWidth + 6
    }
    let fieldX: CGFloat = 38
    field.frame = NSRect(x: fieldX, y: (height - 17) / 2, width: max(0, trailing - fieldX), height: 17)
  }

  @objc private func previousPressed() { onAction?(.page(false)) }
  @objc private func nextPressed() { onAction?(.page(true)) }
}
