import AppKit
import ClipCore

struct ShelfDraft: Equatable {
  var name: String
  var group: String
  var tint: ShelfTint
  var asGrid: Bool
  var shake: ShakeLevel
}

/// The study's small dark sheet for a shelf's name, collection, colour and behaviour.
@MainActor
final class ShelfSheet: NSObject, NSTextFieldDelegate {
  enum Kind { case create, edit, collection }
  enum Result { case save(ShelfDraft), delete }
  /// Checks answer here instead of opening a window.
  static var answer: ((Kind, ShelfDraft) -> Result?)?

  static func ask(_ kind: Kind, _ draft: ShelfDraft, groups: [String], canDelete: Bool, taken: @escaping (ShelfDraft) -> Bool) -> Result? {
    if let answer { return answer(kind, draft) }
    guard !LibraryWindow.benchOffscreen else { return nil }
    return ShelfSheet(kind, draft, groups: groups, canDelete: canDelete, taken: taken).run()
  }

  final class Panel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
  }

  let panel: Panel
  private let kind: Kind, taken: (ShelfDraft) -> Bool
  private var draft: ShelfDraft
  private var result: Result?
  private let name = NSTextField(), newGroup = NSTextField()
  private let group: StudyPopUp, look: StudyPopUp, shake: StudyPopUp
  private var swatches: [Swatch] = []
  private lazy var confirm = StudyButton(kind == .edit ? "Save" : "Create", look: .notchHot, palette: .night) { [weak self] in self?.finish() }
  private lazy var cancel = StudyButton("Cancel", look: .notch, palette: .night) { [weak self] in self?.stop(nil) }
  private lazy var delete = StudyButton("Delete", look: .notch, palette: .night) { [weak self] in self?.remove() }
  private let warning = Study.label("", 12, 400, .study(0xFF9589))
  private static let newGroupTitle = "New collection…"

  /// A colour as a radio button.
  final class Swatch: NSButton {
    let tint: ShelfTint
    var run: (() -> Void)?
    var chosen = false { didSet { needsDisplay = true } }
    init(_ tint: ShelfTint) {
      self.tint = tint
      super.init(frame: .zero)
      title = ""
      isBordered = false
      setButtonType(.momentaryChange)
      target = self
      action = #selector(press)
      toolTip = tint.rawValue
      setAccessibilityLabel(tint.rawValue)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func press() { run?() }
    override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
    override func accessibilityValue() -> Any? { chosen ? 1 : 0 }
    override func drawFocusRingMask() { NSBezierPath(ovalIn: bounds).fill() }
    override var focusRingMaskBounds: NSRect { bounds }
    override func draw(_ dirtyRect: NSRect) {
      tint.dot.setFill()
      NSBezierPath(ovalIn: bounds.insetBy(dx: 4, dy: 4)).fill()
      guard chosen else { return }
      NSColor.white.setStroke()
      let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
      ring.lineWidth = 2
      ring.stroke()
    }
  }

  init(_ kind: Kind, _ draft: ShelfDraft, groups: [String], canDelete: Bool, taken: @escaping (ShelfDraft) -> Bool) {
    self.kind = kind
    self.draft = draft
    self.taken = taken
    group = StudyPopUp(palette: .night)
    look = StudyPopUp(palette: .night)
    shake = StudyPopUp(palette: .night)
    let height: CGFloat = kind == .collection ? 190 : 372
    panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 390, height: height), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    super.init()
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.level = .modalPanel
    panel.isMovableByWindowBackground = true
    // Or Quit and logging out would wait for an answer.
    panel.preventsApplicationTerminationWhenModal = false
    panel.appearance = NSAppearance(named: .darkAqua)
    panel.title = kind == .collection ? "New collection" : kind == .create ? "New shelf" : "Customize shelf"
    panel.onCancel = { [weak self] in self?.stop(nil) }
    let base = StudyBox(fill: .study(0x17171A, 0xFC), stroke: NSColor.white.withAlphaComponent(0.14), radius: 24)
    base.clips = true
    base.frame = NSRect(x: 0, y: 0, width: 390, height: height)
    panel.contentView = base
    let heading = Study.label(panel.title, 18, 600, .white, kern: -0.4)
    Study.place(heading, x: 20, midY: 33, width: 340)
    base.addSubview(heading)
    var y: CGFloat = 60
    func row(_ title: String, _ control: NSView, height: CGFloat = 34) {
      let label = Study.label(title, 14, 400, .white)
      Study.place(label, x: 20, midY: y + height / 2, width: 130)
      control.frame = NSRect(x: 390 - 22 - 208, y: y, width: 208, height: height)
      base.addSubview(label)
      base.addSubview(control)
      control.setAccessibilityLabel(title)
      y += height + 14
    }
    func field(_ field: NSTextField, _ value: String, _ hint: String) -> NSView {
      let box = StudyBox(fill: .study(0x303034), radius: 9)
      field.stringValue = value
      field.placeholderString = hint
      field.font = .study(13)
      field.textColor = .white
      field.isBordered = false
      field.drawsBackground = false
      field.focusRingType = .none
      field.delegate = self
      field.frame = NSRect(x: 10, y: 8, width: 188, height: 18)
      field.setAccessibilityLabel(hint)
      box.addSubview(field)
      return box
    }
    if kind == .collection {
      row("Name", field(newGroup, "", "Collection name"))
    } else {
      row("Name", field(name, draft.name, "Shelf name"))
      group.fontSize = 13
      group.setChoices(groups + [Self.newGroupTitle], selected: groups.firstIndex(of: draft.group) ?? 0)
      group.onPick = { [weak self] _ in self?.askGroup() }
      row("Collection", group)
      let wells = StudyBox()
      for (i, tint) in ShelfTint.allCases.enumerated() {
        let well = Swatch(tint)
        well.chosen = tint == draft.tint
        well.frame = NSRect(x: 208 - CGFloat(ShelfTint.allCases.count - i) * 33, y: 0, width: 31, height: 31)
        well.run = { [weak self] in
          self?.draft.tint = tint
          self?.swatches.forEach { $0.chosen = $0.tint == tint }
        }
        swatches.append(well)
        wells.addSubview(well)
      }
      row("Colour", wells, height: 31)
      look.fontSize = 13
      look.setChoices(["Stack", "Grid"], selected: draft.asGrid ? 1 : 0)
      row("Floating view", look)
      shake.fontSize = 13
      shake.setChoices(ShakeLevel.allCases.map(\.rawValue), selected: ShakeLevel.allCases.firstIndex(of: draft.shake) ?? 2)
      shake.toolTip = "Shake a file while dragging it to start a shelf. Applies to every shelf."
      row("Shake sensitivity", shake)
    }
    for b in [confirm, cancel, delete] { b.fontSize = 13; b.padding = 14 }
    confirm.keyEquivalent = "\r"
    delete.textColor = .study(0xFF9589)
    let foot = height - 22 - 32
    confirm.frame = NSRect(x: 390 - 22 - confirm.naturalWidth, y: foot, width: confirm.naturalWidth, height: 32)
    cancel.frame = NSRect(x: confirm.frame.minX - 8 - cancel.naturalWidth, y: foot, width: cancel.naturalWidth, height: 32)
    delete.frame = NSRect(x: 22, y: foot, width: delete.naturalWidth, height: 32)
    delete.isHidden = kind != .edit || !canDelete
    Study.place(warning, x: 20, midY: foot - 14, width: 350)
    for v in [confirm, cancel, delete, warning] as [NSView] { base.addSubview(v) }
    panel.initialFirstResponder = kind == .collection ? newGroup : name
  }

  private func run() -> Result? {
    panel.center()
    panel.makeKeyAndOrderFront(nil)
    (kind == .collection ? newGroup : name).selectText(nil)
    NSApp.runModal(for: panel)
    panel.orderOut(nil)
    return result
  }

  private func stop(_ value: Result?) {
    result = value
    NSApp.stopModal()
  }

  private static func clean(_ text: String) -> String { String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60)) }

  func current() -> ShelfDraft {
    var next = draft
    if kind == .collection { next.group = Self.clean(newGroup.stringValue) }
    else {
      next.name = Self.clean(name.stringValue)
      next.group = group.titleOfSelectedItem ?? draft.group
      next.asGrid = look.indexOfSelectedItem == 1
      next.shake = ShakeLevel.allCases[max(0, shake.indexOfSelectedItem)]
    }
    return next
  }

  private func finish() {
    let next = current()
    guard !taken(next) else {
      let blank = next.name.isEmpty || next.group.isEmpty
      Study.set(warning, blank ? "Enter a name." : kind == .collection ? "That collection already exists." : "That collection has a shelf with this name.", 12, 400, .study(0xFF9589))
      NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [.announcement: warning.stringValue])
      panel.makeFirstResponder(kind == .collection ? newGroup : name)
      return
    }
    stop(.save(next))
  }

  /// Deleting a shelf asks once more, in place. Its clips stay in history.
  private var armed = false
  private func remove() {
    guard armed else {
      armed = true
      delete.title = "Delete shelf?"
      delete.frame.size.width = delete.naturalWidth
      Study.set(warning, "Its clips stay in your clipboard history.", 12, 400, .study(0xBBBCC3))
      Spoken.say(delete.title + " " + warning.stringValue, from: panel)
      return
    }
    stop(.delete)
  }

  /// "New collection…" turns the menu into a field.
  private func askGroup() {
    guard group.titleOfSelectedItem == Self.newGroupTitle else { draft.group = group.titleOfSelectedItem ?? draft.group; return }
    let alert = NSAlert()
    alert.messageText = "New collection"
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
    field.placeholderString = "Collection name"
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    alert.window.preventsApplicationTerminationWhenModal = false // as the sheet
    alert.addButton(withTitle: "Add")
    alert.addButton(withTitle: "Cancel")
    let picked = alert.runModal() == .alertFirstButtonReturn ? Self.clean(field.stringValue) : ""
    guard !picked.isEmpty else {
      group.selectItem(at: max(0, group.indexOfItem(withTitle: draft.group)))
      group.needsDisplay = true
      return
    }
    draft.group = picked
    if group.itemTitles.contains(picked) == false { group.insertItem(withTitle: picked, at: group.numberOfItems - 1) }
    group.selectItem(withTitle: picked)
    group.needsDisplay = true
    panel.makeKeyAndOrderFront(nil)
  }
}
