import AppKit
import Carbon.HIToolbox

@MainActor
final class SearchPillPanel: NSPanel, NSTextFieldDelegate {
  enum Action {
    case escape, preview, navigate(Int), page(Bool), paste(NSEvent.ModifierFlags), pins(PinShortcuts.Action)
  }

  private final class PillContent: NSView {
    override var acceptsFirstResponder: Bool { true }
  }
  private final class Magnifier: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  }

  private let pill = PillContent()
  private let field = NSTextField()
  private let magnifier = Magnifier()
  private let previous = NSButton()
  private let next = NSButton()
  private var keyboard = false
  private var hasPages = false
  var onAction: ((Action) -> Void)?
  var onQuery: ((String) -> Void)?
  var onMagnifier: (() -> Void)?
  var onLostKey: (() -> Void)?

  init() {
    super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    hidesOnDeactivate = false
    level = .statusBar
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .stationary, .ignoresCycle]
    pill.wantsLayer = true
    pill.layer?.cornerCurve = .continuous
    pill.layer?.cornerRadius = 15
    pill.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    contentView = pill
    initialFirstResponder = pill

    field.placeholderString = "Type to search"
    field.setAccessibilityLabel("Search clipboard history")
    field.delegate = self
    field.isBordered = false
    field.drawsBackground = false
    field.usesSingleLineMode = true
    field.font = .systemFont(ofSize: 13)
    (field.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false
    pill.addSubview(field)

    configure(magnifier, symbol: "magnifyingglass", label: "Search clipboard history", action: #selector(magnifierPressed))
    configure(previous, symbol: "chevron.left", label: "Previous results page", action: #selector(previousPressed))
    configure(next, symbol: "chevron.right", label: "Next results page", action: #selector(nextPressed))
    updatePaging(previous: false, next: false)
  }

  override var canBecomeKey: Bool { keyboard }
  override var canBecomeMain: Bool { false }

  func show(in geometry: NotchGeometry, keyboard: Bool) {
    self.keyboard = keyboard
    let width = keyboard ? max(100, min(184, geometry.notchRect.width - 12)) : 30
    setFrame(NSRect(x: geometry.notchRect.midX - width / 2, y: geometry.notchRect.minY - 38,
                    width: width, height: 30), display: false)
    updateControls()
    if keyboard {
      makeFirstResponder(pill)
      makeKeyAndOrderFront(nil)
    } else {
      orderFrontRegardless()
    }
  }

  func dismiss() {
    keyboard = false
    orderOut(nil)
    clearField()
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

  override func resignKey() {
    super.resignKey()
    if keyboard { onLostKey?() }
  }

  override func keyDown(with event: NSEvent) {
    guard keyboard else { return super.keyDown(with: event) }
    // With the resting pill as first responder, the first typed character gives the real
    // AppKit field editor focus. Subsequent edits and input methods work through that editor.
    if field.currentEditor() == nil,
       event.modifierFlags.intersection([.control, .command]).isEmpty,
       !event.modifierFlags.contains(.function),
       makeFirstResponder(field), let editor = field.currentEditor() {
      editor.keyDown(with: event)
    } else {
      super.keyDown(with: event)
    }
  }

  override func sendEvent(_ event: NSEvent) {
    let composing = (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
    if keyboard, event.type == .keyDown, let action = Self.action(for: event, query: query, composing: composing) {
      if case .preview = action, event.isARepeat { return }
      if case .pins = action, event.isARepeat { return }
      onAction?(action)
    } else {
      super.sendEvent(event)
    }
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

  private func configure(_ button: NSButton, symbol: String, label: String, action: Selector) {
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
    button.setAccessibilityLabel(label)
    button.toolTip = label
    button.isBordered = false
    button.target = self
    button.action = action
    pill.addSubview(button)
  }

  private func updateControls() {
    let width = pill.bounds.width
    field.frame = NSRect(x: 12, y: 6, width: max(0, width - (hasPages ? 60 : 22)), height: 17)
    magnifier.frame = pill.bounds
    previous.frame = NSRect(x: width - 43, y: 3, width: 20, height: 24)
    next.frame = NSRect(x: width - 23, y: 3, width: 20, height: 24)
    field.isHidden = !keyboard
    magnifier.isHidden = keyboard
    previous.isHidden = !keyboard || !hasPages
    next.isHidden = previous.isHidden
  }

  @objc private func magnifierPressed() { onMagnifier?() }
  @objc private func previousPressed() { onAction?(.page(false)) }
  @objc private func nextPressed() { onAction?(.page(true)) }
}
