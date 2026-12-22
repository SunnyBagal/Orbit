import AppKit

/// A draft belongs to one watch and one advertised turn. Replacing the controls
/// also retires any mouse-down still tracking the previous destination.
@MainActor
final class AgentDashboardComposer: NSView, NSTextFieldDelegate {
  struct Destination: Equatable {
    let id: UUID
    let session: UUID?
    let turn: Int?
    let reply: UUID?
    let exact: Bool
    let state: WatchSession.State
    let detected: Bool
    /// What shows a detected session. Nil when its app is unknown.
    let opens: String?
    /// Why Open app can't work.
    let trouble: String?

    @MainActor init(_ s: WatchSession, hub: OrbitWorkspace) {
      let d = hub.agents.details[s.id]
      id = s.id
      session = d?.session
      turn = d?.turnStarted
      state = s.state
      detected = hub.detected[s.id] != nil
      opens = hub.openTitle(s.id)
      reply = hub.replyID(id)
      exact = hub.canContact(id) && d?.open == true
      trouble = exact ? nil : hub.sourceTrouble(id)
    }
  }

  let destination: Destination
  private let hub: OrbitWorkspace
  let field = NSTextField()
  let send = StudyButton("", glyph: .up, look: .notchCircle, palette: .night)
  let open = StudyButton("Open app", look: .notch, palette: .night)
  private let note = Study.label("", 11, 450, NotchInk.quiet)
  private let box = NSView()
  var review: ((UUID) -> Void)?
  private var busy = false
  private var queuedReply = false

  // The bridge reserves a nonce while writing. A tick during that write
  // must not discard the draft before a possible failure restores the nonce.
  func matches(_ s: WatchSession) -> Bool {
    let next = Destination(s, hub: hub)
    if next == destination { return true }
    return (busy || queuedReply) && destination.reply != nil && next.reply == nil &&
      hub.canContact(s.id) && hub.agents.details[s.id]?.reply == destination.reply &&
      next.id == destination.id && next.session == destination.session && next.turn == destination.turn &&
      next.state == destination.state && next.exact == destination.exact
  }
  override var isFlipped: Bool { true }

  init(_ s: WatchSession, destination: Destination, hub: OrbitWorkspace) {
    self.hub = hub
    self.destination = destination
    super.init(frame: .zero)
    addSubview(note)
    addSubview(box)
    box.wantsLayer = true
    box.layer?.backgroundColor = NSColor.study(0x313134).cgColor
    box.layer?.cornerRadius = 15
    box.isHidden = destination.reply == nil
    field.isBordered = false
    field.drawsBackground = false
    field.usesSingleLineMode = true
    field.font = .study(12, 450)
    field.textColor = .white
    field.placeholderString = "Reply to \(s.agent ?? "agent")"
    field.setAccessibilityLabel(field.placeholderString ?? "Reply")
    field.delegate = self
    box.addSubview(field)
    send.isEnabled = false
    send.toolTip = "Send reply"
    send.setAccessibilityLabel("Send reply")
    send.run = { [weak self] in self?.performContact(reply: true) }
    box.addSubview(send)
    open.isHidden = s.finished != nil || (destination.detected && destination.opens == nil)
    open.title = destination.exact ? "Open session" : destination.opens ?? "Open app"
    open.run = { [weak self] in self?.performContact(reply: false) }
    open.block(destination.trouble)
    addSubview(open)
    note.stringValue = destination.detected ? "" : s.finished != nil ? s.shown : destination.trouble ??
      (s.state == .attention ? "Review in the source app" : destination.reply == nil ? "Replies unavailable" : "")
  }
  required init?(coder: NSCoder) { nil }

  func discard() {
    field.abortEditing()
    field.stringValue = ""
    send.isEnabled = false
    send.run = nil
    open.run = nil
    removeFromSuperview()
  }

  func controlTextDidChange(_ notification: Notification) { validate() }

  private func validate() {
    let text = field.stringValue
    let tooLong = text.utf8.count > 1024
    send.isEnabled = !busy && !queuedReply && destination.reply != nil && !tooLong && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    send.toolTip = tooLong ? "Reply exceeds 1,024 bytes" : "Send reply"
  }

  private func performContact(reply: Bool) {
    guard !busy, window != nil, !isHiddenOrHasHiddenAncestor,
          let current = hub.data.sessions.first(where: { $0.id == destination.id && $0.finished == nil }),
          matches(current) else { return }
    if !reply && !destination.exact { review?(current.id); return }
    guard hub.canContact(current.id) else { return }
    validate()
    guard !reply || send.isEnabled else { return }
    let text = reply ? field.stringValue : nil
    busy = true
    open.isEnabled = false
    field.isEditable = false
    send.isEnabled = false
    Task { [weak self] in
      guard let self, window != nil, !isHiddenOrHasHiddenAncestor,
            let s = hub.data.sessions.first(where: { $0.id == current.id }),
            matches(s) else { self?.restore(); return }
      let queued = await hub.contact(current.id, text: text, nonce: reply ? destination.reply : nil)
      guard superview != nil else { return }
      if queued && reply {
        queuedReply = true
        field.stringValue = ""
        box.isHidden = true
        note.stringValue = "Reply queued"
      } else {
        if queued { open.confirm("Queued") }
        else {
          open.title = "Not queued"
          open.toolTip = "Couldn’t reach the session. Try again."
          try? await Task.sleep(for: .seconds(1))
          open.title = destination.exact ? "Open session" : "Open app"
          open.toolTip = nil
        }
      }
      restore()
    }
  }

  private func restore() {
    busy = false
    open.isEnabled = destination.trouble == nil
    field.isEditable = true
    validate()
  }

  override func layout() {
    super.layout()
    let w = bounds.width
    open.frame = NSRect(x: w - 128, y: 0, width: 128, height: 30)
    note.frame = NSRect(x: 4, y: 7, width: w - 142, height: 16)
    box.frame = NSRect(x: 0, y: 0, width: w - 138, height: 30)
    field.frame = NSRect(x: 10, y: 6, width: box.frame.width - 44, height: 18)
    send.frame = NSRect(x: box.frame.width - 27, y: 3, width: 24, height: 24)
  }
}
