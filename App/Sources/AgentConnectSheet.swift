import AppKit

/// On the Agents page: which agents may tell Orbit more, one row for each folder found, and the exact change before it is made.
@MainActor
final class AgentConnectSheet: NSView {
  /// Everything it stands on, so a probe can give it a made-up home.
  struct Home {
    var claude: AgentConnection?
    var codex: CodexConnect?
    var folder = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    var defaults = UserDefaults.standard
    /// The Claude Code folders in the home folder. Looks at names only and opens no file.
    @MainActor var claudeFolders: [URL] {
      guard let claude else { return [] }
      let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
      let usual = claude.usualFolder.path
      let found = names.filter { $0 == ".claude" || $0.hasPrefix(".claude-") || $0.hasPrefix(".claude_") }.sorted()
        .map { folder.appendingPathComponent($0, isDirectory: true) }
        .filter { $0.path != usual && FileManager.default.fileExists(atPath: $0.appendingPathComponent("settings.json").path) }
      let chosen = claude.chosen.filter { folder in folder.path != usual && !found.contains { $0.path == folder.path } }
      return [claude.usualFolder] + found + chosen
    }
  }
  static var home = Home()
  private static let closed = "OrbitAgentConnectOfferClosed"

  /// True when a switch could bring this agent's requests here.
  static func offers(_ provider: String) -> Bool {
    switch provider {
    case "Claude": home.claude != nil
    case "Codex": home.codex.map { !$0.isOn(CodexConnect.usual) } ?? false
    default: false
    }
  }
  /// The line in a session: while no folder is connected, until the person closes it.
  static var suggests: Bool { home.claude.map(\.chosen.isEmpty) == true && !home.defaults.bool(forKey: closed) }
  static func closeSuggestion() { home.defaults.set(true, forKey: closed) }

  private var connect: AgentConnect?
  private var showsCodex = false
  /// Beside the buttons while some of the text is out of sight: nobody should agree to words they haven't seen.
  let more = Study.label("Scroll to read all of it", 11, 500, NotchInk.orange)
  private let title = Study.label("", 14, 600, .white), scroll = NSScrollView(), body = StudyBox()
  private(set) var buttons: [StudyButton] = []
  private(set) var foot: [StudyButton] = []
  var done: (() -> Void)?
  /// Only probes replace this.
  var pickFolder: (@MainActor () -> URL?)?
  override var isFlipped: Bool { true }

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = UsageInk.card.cgColor
    layer?.borderColor = AgentHeat.rim.cgColor
    layer?.borderWidth = 0.75
    layer?.cornerRadius = 18
    layer?.cornerCurve = .continuous
    isHidden = true
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.scrollerStyle = .overlay
    scroll.documentView = body
    addSubview(title)
    addSubview(scroll)
    addSubview(more)
    setAccessibilityElement(false)
  }
  required init?(coder: NSCoder) { nil }

  /// With an agent's name, straight to its change when there is only one folder it can be.
  func show(_ provider: String? = nil) {
    showsCodex = false
    connect = Self.home.claude.map { AgentConnect($0) { [weak self] in self?.rebuild() } }
    if let pickFolder { connect?.pickFolder = pickFolder }
    isHidden = false
    if provider == "Codex", Self.home.codex != nil { showsCodex = true }
    let folders = Self.home.claudeFolders
    if provider == "Claude", folders.count == 1, let connect { connect.ask(folders[0], connects: true) } else { rebuild() }
    if window != nil, !OrbitMotion.reduceMotion { enterNotch() }
  }
  func hide() {
    guard !isHidden else { return }
    isHidden = true
    connect = nil
    clear()
    done?()
  }

  private func clear() {
    body.subviews.forEach { $0.removeFromSuperview() }
    foot.forEach { $0.removeFromSuperview() }
    buttons = []
    foot = []
  }

  private func button(_ words: String, _ spoken: String, strong: Bool = false, _ run: @escaping () -> Void) -> StudyButton {
    let b = StudyButton(words, look: strong ? .notchHot : .notchCircle, palette: .night, run: run)
    b.fontSize = 12
    b.setAccessibilityLabel(spoken)
    buttons.append(b)
    return b
  }

  private func rebuild() {
    clear()
    let width = bounds.width - 32
    guard width > 0, !isHidden else { return }
    var y: CGFloat = 0
    func text(_ words: String, _ color: NSColor = .study(0xB4B4BB), _ size: CGFloat = 11.5, gap: CGFloat = 8) {
      let label = NSTextField(wrappingLabelWithString: words)
      label.font = .study(size, 450)
      label.textColor = color
      label.isSelectable = false
      label.preferredMaxLayoutWidth = width - 6
      let height = ceil(label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width - 6, height: 10_000)).height ?? 16)
      label.frame = NSRect(x: 0, y: y, width: width - 6, height: height)
      body.addSubview(label)
      y += height + gap
    }
    func row(_ name: String, _ note: String, _ control: StudyButton) {
      let face = AgentUsageCanvas()
      face.describe(name, note)
      face.setAccessibilityRole(.staticText)
      face.frame = NSRect(x: 0, y: y, width: width, height: 38)
      let room = width - control.naturalWidth - 34
      face.paint = { rect in
        UsageInk.box(rect, UsageInk.well, 10)
        NotchInk.text(name, 12.5, 550, .white, x: 12, mid: 13, width: room)
        NotchInk.text(note, 10.5, 450, .study(0xADADB4), x: 12, mid: 27, width: room)
      }
      control.frame = NSRect(x: width - control.naturalWidth - 8, y: y + 6, width: control.naturalWidth, height: 26)
      body.addSubview(face)
      body.addSubview(control)
      y += 43
    }
    if showsCodex, let codex = Self.home.codex {
      let on = codex.isOn(CodexConnect.usual)
      title.stringValue = on ? "Disconnect Codex" : "Connect Codex"
      CodexConnect.explanation.forEach { text($0) }
      foot = [button("Cancel", "Cancel, change nothing") { [weak self] in self?.showsCodex = false; self?.rebuild() },
              button(on ? "Disconnect" : "Connect", (on ? "Disconnect" : "Connect") + " Codex", strong: true) { [weak self] in
                codex.set(CodexConnect.usual, on: !on)
                self?.showsCodex = false
                self?.rebuild()
              }]
    } else if let connect, let asked = connect.asking {
      let name = AgentConnect.name(asked.folder), verb = asked.connects ? "Connect" : "Disconnect"
      title.stringValue = verb + " Claude Code"
      text("Orbit would change \(name)/settings.json exactly like this:", .white)
      let box = AgentConnect.box(asked.text, width: width)
      (box as? NSScrollView)?.backgroundColor = UsageInk.well
      ((box as? NSScrollView)?.documentView as? NSTextView)?.textColor = .study(0xEDEDEF)
      box.frame = NSRect(x: 0, y: y, width: width, height: min(box.frame.height, 118))
      body.addSubview(box)
      y += box.frame.height + 10
      if let note = asked.note { text(note, NotchInk.orange) }
      if asked.connects { Self.home.claude?.words.forEach { text($0) } }
      foot = [button("Cancel", "Cancel, change nothing") { connect.cancel() },
              button(verb, "\(verb) Claude Code, \(name)", strong: true) { connect.confirm() }]
    } else {
      title.stringValue = "Allow and Deny from Orbit"
      if let trouble = connect?.trouble { text(trouble, NotchInk.orange) }
      text("Connect an agent to see its commands and to answer its permission requests from the notch. You see what changes before anything does.")
      if let connect, let claude = Self.home.claude {
        let folders = Self.home.claudeFolders, chosen = claude.chosen.map(\.path)
        for folder in folders {
          let on = chosen.contains(folder.path), name = AgentConnect.name(folder)
          row("Claude Code, " + name, on ? "Connected" : "Not connected",
              button(on ? "Disconnect…" : "Connect…", (on ? "Disconnect" : "Connect") + " Claude Code, \(name), shows the change first", strong: !on) {
                connect.ask(folder, connects: !on)
              })
        }
        if folders.count > 1 { text("Each folder has its own settings. Orbit looked at their names only and can’t tell which one an agent uses.") }
        row("Claude Code in another folder", "When you set CLAUDE_CONFIG_DIR yourself", button("Choose…", "Choose another Claude Code folder") {
          if let folder = connect.pickFolder() { connect.ask(folder, connects: true) }
        })
      }
      if let codex = Self.home.codex {
        let on = codex.isOn(CodexConnect.usual)
        row("Codex, " + AgentConnect.name(CodexConnect.usual), on ? "Connected" : "Not connected",
            button(on ? "Disconnect…" : "Connect…", (on ? "Disconnect" : "Connect") + " Codex, explains it first", strong: !on) { [weak self] in
              self?.showsCodex = true
              self?.rebuild()
            })
      }
      foot = [button("Done", "Done") { [weak self] in self?.hide() }]
    }
    title.setAccessibilityLabel(title.stringValue)
    foot.forEach { addSubview($0) }
    body.frame = NSRect(x: 0, y: 0, width: width, height: y)
    scroll.contentView.scroll(to: .zero)
    needsLayout = true
  }

  private var drawn: CGFloat = 0
  override func layout() {
    super.layout()
    if drawn != bounds.width { drawn = bounds.width; rebuild() }
    title.frame = NSRect(x: 15, y: 13, width: bounds.width - 30, height: 20)
    scroll.frame = NSRect(x: 16, y: 42, width: bounds.width - 32, height: max(0, bounds.height - 42 - 52))
    more.isHidden = body.frame.height - scroll.frame.height < 13 // less than a line is only its margin
    Study.place(more, x: 16, midY: bounds.height - 27, width: 160)
    var x = bounds.width - 15
    for b in foot.reversed() {
      let width = max(110, b.naturalWidth)
      b.frame = NSRect(x: x - width, y: bounds.height - 42, width: width, height: 30)
      x -= width + 8
    }
  }
}

/// One line in the middle of a Claude Code session while no folder is connected. Closed once, it stays away.
@MainActor
final class AgentConnectOffer: NSView {
  private let face = AgentUsageCanvas()
  private(set) lazy var yes = StudyButton("Connect…", look: .notchHot, palette: .night) { [weak self] in self?.connect?() }
  private(set) lazy var no = StudyButton("", glyph: .close, look: .notchCircle, palette: .night) { [weak self] in self?.close?() }
  var connect: (() -> Void)?
  var close: (() -> Void)?
  override var isFlipped: Bool { true }

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    isHidden = true
    let words = "Connect Claude Code to see its commands here"
    face.describe(words, "")
    face.setAccessibilityRole(.staticText)
    face.paint = { rect in
      UsageInk.box(rect, UsageInk.well, 11)
      NotchInk.text(words, 11.5, 500, .study(0xDADADF), x: 13, mid: rect.midY, width: rect.width - 140)
    }
    addSubview(face)
    addSubview(yes)
    addSubview(no)
    yes.fontSize = 11.5
    yes.setAccessibilityLabel("Connect Claude Code, shows the change first")
    no.glyphSide = 10
    no.toolTip = "Close and don’t show again"
    no.setAccessibilityLabel("Close and don’t show again")
  }
  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    face.frame = bounds
    no.frame = NSRect(x: bounds.width - 30, y: 6, width: 22, height: 22)
    yes.frame = NSRect(x: no.frame.minX - yes.naturalWidth - 6, y: 5, width: yes.naturalWidth, height: 24)
  }
}
