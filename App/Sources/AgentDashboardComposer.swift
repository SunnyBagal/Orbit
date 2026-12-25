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
    /// The turn a reply through the session's pane answers.
    let pane: Date?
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
      pane = reply == nil ? hub.replyTurn(id) : nil
      exact = hub.canContact(id) && d?.open == true
      trouble = exact ? nil : hub.sourceTrouble(id)
    }
  }

  let destination: Destination
  private let hub: OrbitWorkspace
  let field = NSTextField()
  let send = StudyButton("", glyph: .send, look: .notchCircle, palette: .night)
  let open = StudyButton("Open app", look: .notchCircle, palette: .night)
  /// Beside Open while the agent asks for permission and nobody connected it.
  let turnOn = StudyButton("Turn on Allow", look: .notchHot, palette: .night)
  private let note = Study.label("", 11, 450, NotchInk.quiet)
  private let box = NSView()
  /// The field as it looks where Orbit has no way to send a reply, with the reason as its tooltip.
  let off = AgentUsageCanvas()
  var review: ((UUID) -> Void)?
  var connect: ((String) -> Void)?
  private var busy = false
  private var queuedReply = false
  /// What became of the last press stays readable for a moment, also when the session has moved on.
  private var telling = false
  private var canReply: Bool { destination.reply != nil || destination.pane != nil }

  // The bridge reserves a nonce while writing. A tick during that write
  // must not discard the draft before a possible failure restores the nonce.
  func matches(_ s: WatchSession) -> Bool {
    let next = Destination(s, hub: hub)
    if next == destination { return true }
    if destination.pane != nil, busy || telling { return next.id == destination.id }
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
    addSubview(off)
    addSubview(box)
    box.wantsLayer = true
    box.layer?.backgroundColor = Self.fill.cgColor
    box.layer?.borderColor = Self.rim.cgColor
    box.layer?.borderWidth = 1
    box.layer?.cornerRadius = 15.5
    box.isHidden = !canReply
    field.isBordered = false
    field.drawsBackground = false
    field.usesSingleLineMode = true
    field.font = .study(12, 450)
    field.textColor = .white
    let place = "Reply to \(s.agent ?? "agent")..."
    field.placeholderAttributedString = NSAttributedString(string: place, attributes: [.font: NSFont.study(12, 450), .foregroundColor: NSColor.study(0xAEAEB6)])
    field.setAccessibilityLabel(place)
    field.delegate = self
    box.addSubview(field)
    send.glyphSide = 11
    send.isEnabled = false
    send.toolTip = "Send reply"
    send.setAccessibilityLabel("Send reply")
    send.run = { [weak self] in self?.performContact(reply: true) }
    box.addSubview(send)
    open.isHidden = s.finished != nil || (destination.detected && destination.opens == nil)
    open.title = destination.exact ? "Open session" : destination.opens ?? "Open app"
    open.lift = 0.18
    open.run = { [weak self] in self?.performContact(reply: false) }
    open.block(destination.trouble)
    open.fontSize = 12
    open.fontWeight = 550
    addSubview(open)
    let provider = s.agent ?? "", asks = s.state == .attention
    turnOn.isHidden = !(asks && hub.agents.details[s.id] == nil && hub.detected[s.id]?.said?.ask == .permission && AgentConnectSheet.offers(provider))
    turnOn.toolTip = "Shows what connecting \(provider) changes, before anything does"
    turnOn.fontSize = 12
    turnOn.fontWeight = 550
    turnOn.run = { [weak self] in self?.connect?(provider) }
    addSubview(turnOn)
    let trouble = destination.trouble
    // A field that waits says for what. Where it never works it stays as quiet as its place.
    let later = trouble ?? (hub.repliesLater(s.id) ? "Reply when its turn is over" : nil)
    let reason = later ?? "Soltro can’t send a reply to this session"
    // Only Claude Code can have a reply. The others get no field that never works, and the button takes its room.
    // One that asks has none either: a text would go into its question.
    off.isHidden = canReply || asks || s.finished != nil || s.agent != ClaudeAdapter.name
    off.toolTip = reason
    off.describe(place, "Unavailable. " + reason)
    off.setAccessibilityRole(.staticText)
    off.paint = { rect in
      UsageInk.box(rect, Self.fill, rect.height / 2)
      let rim = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: rect.height / 2, yRadius: rect.height / 2)
      Self.rim.setStroke()
      rim.stroke()
      NotchInk.text(later ?? place, 11.5, 500, .study(0x8A8A92), x: 14, mid: rect.midY, width: rect.width - 48)
      let send = NSRect(x: rect.width - 26, y: rect.midY - 10.5, width: 21, height: 21)
      UsageInk.box(send, .white.withAlphaComponent(0.06), 10.5)
      Self.arrow(in: send, .study(0x6E6E76))
    }
    note.stringValue = s.finished != nil && !destination.detected ? s.shown : off.isHidden && box.isHidden ? destination.trouble ?? "" : ""
  }

  private static let fill = NSColor.study(0x1F1B2C), rim = NSColor.white.withAlphaComponent(0.13)
  private static func arrow(in rect: NSRect, _ color: NSColor) {
    let path = NSBezierPath()
    path.move(to: NSPoint(x: rect.midX, y: rect.midY + 4))
    path.line(to: NSPoint(x: rect.midX, y: rect.midY - 4))
    path.move(to: NSPoint(x: rect.midX - 3.5, y: rect.midY - 0.5))
    path.line(to: NSPoint(x: rect.midX, y: rect.midY - 4))
    path.line(to: NSPoint(x: rect.midX + 3.5, y: rect.midY - 0.5))
    path.lineWidth = 1.4
    path.lineCapStyle = .round
    path.lineJoinStyle = .round
    color.setStroke()
    path.stroke()
  }
  required init?(coder: NSCoder) { nil }

  func discard() {
    field.abortEditing()
    field.stringValue = ""
    send.isEnabled = false
    send.run = nil
    open.run = nil
    turnOn.run = nil
    removeFromSuperview()
  }

  func controlTextDidChange(_ notification: Notification) { validate() }

  private func validate() {
    let text = field.stringValue
    let pane = destination.pane != nil
    let tooLong = pane ? text.unicodeScalars.count > AgentReply.limit : text.utf8.count > 1024
    send.isEnabled = !busy && !telling && !queuedReply && canReply && !tooLong && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    send.toolTip = tooLong ? pane ? "Reply is longer than 4,000 characters" : "Reply exceeds 1,024 bytes" : "Send reply"
  }

  private func performContact(reply: Bool) {
    guard !busy, window != nil, !isHiddenOrHasHiddenAncestor,
          let current = hub.data.sessions.first(where: { $0.id == destination.id && $0.finished == nil }),
          matches(current) else { return }
    if !reply && !destination.exact { review?(current.id); return }
    if reply, let turn = destination.pane { replyInPane(current.id, turn); return }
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

  /// Once for this press. The text stays in the field unless it surely went in.
  private func replyInPane(_ id: UUID, _ turn: Date) {
    validate()
    guard send.isEnabled else { return }
    let text = field.stringValue
    busy = true
    field.isEditable = false
    send.isEnabled = false
    Task { [weak self, hub] in
      let got = await hub.reply(id, text, turn: turn)
      guard let self, superview != nil else { return }
      if got == .sent { field.stringValue = "" }
      let words = Self.words(got)
      telling = true
      box.isHidden = true
      note.stringValue = words.short
      note.toolTip = words.long
      restore()
      NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [
        .announcement: words.long, .priority: NSAccessibilityPriorityLevel.high.rawValue])
      try? await Task.sleep(for: .seconds(got == .sent ? 2 : 6))
      guard superview != nil else { return }
      telling = false
      box.isHidden = false
      note.stringValue = ""
      note.toolTip = nil
      validate()
    }
  }

  /// What a press did, short for the field's place and whole for its tooltip and VoiceOver.
  static func words(_ reply: AgentReply) -> (short: String, long: String) {
    switch reply {
    case .sent: ("Sent", "Sent")
    case .unknown: ("It may have gone in. Look in its pane.", "Soltro doesn’t know whether the text went in. Look in the session’s pane before you send it again.")
    case .refused(let why):
      switch why {
      case .text: ("Not sent: this text can’t go in", "Not sent. Write plain text of up to 4,000 characters, without a backslash at the end. If it looks right, type its start again: a sign that can’t be seen may stand there.")
      case .agent: ("Only Claude Code can have a reply", "Not sent. For now only Claude Code sessions can have a reply from Soltro.")
      case .command: ("Not sent: Claude Code would run it", "Not sent. Claude Code runs a text that starts with / or !, and exit, quit, :q or :wq alone closes the session. Put a word in front, and it reads it.")
      case .busy: ("Not sent: another one is on its way", "Not sent. Another reply is still on its way.")
      case .gone: ("Not sent: that session is gone", "Not sent. That session isn’t there any more.")
      case .asks: ("Not sent: it asks you something", "Not sent. The session asks something. Answer that first.")
      case .notYourTurn: ("Not sent: it isn’t your turn", "Not sent. The session works, or doesn’t say that its turn is over.")
      case .moved: ("Not sent: it had another turn", "Not sent. The session had another turn since the one you saw.")
      case .unsure: ("Not sent: its helper still works", "Not sent. A helper of this session still works and could wake it.")
      case .silent: ("Not sent: Herdr didn’t answer", "Not sent. Herdr didn’t answer.")
      }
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
    let w = bounds.width, h = bounds.height, button = min(142, w * 0.36)
    if !turnOn.isHidden {
      // As on the card.
      open.frame = NSRect(x: 0, y: 0, width: 129, height: h)
      turnOn.frame = open.isHidden ? bounds : NSRect(x: w - 216, y: 0, width: 216, height: h)
      return
    }
    let room = open.isHidden ? w : w - button - 10, alone = off.isHidden && box.isHidden && note.stringValue.isEmpty
    open.frame = alone ? bounds : NSRect(x: w - button, y: 0, width: button, height: h)
    note.frame = NSRect(x: 4, y: 7, width: room - 4, height: 16)
    off.frame = NSRect(x: 0, y: 0, width: room, height: h)
    box.frame = off.frame
    field.frame = NSRect(x: 12, y: (h - 18) / 2, width: room - 46, height: 18)
    send.frame = NSRect(x: room - 26, y: (h - 21) / 2, width: 21, height: 21)
  }
}
