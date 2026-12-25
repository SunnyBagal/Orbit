import AppKit

/// What connects Claude Code to Orbit, one of its folders at a time. Settings shows the row only once something here can.
@MainActor
protocol AgentConnection: AnyObject {
  /// What the person says yes to, in plain words.
  var words: [String] { get }
  /// Where Claude Code keeps its settings unless told otherwise.
  var usualFolder: URL { get }
  /// The folders the person has connected.
  var connected: [URL] { get }
  /// The same from memory: reads no file.
  var chosen: [URL] { get }
  /// The exact change, to show first. Writes nothing.
  func proposal(_ folder: URL, connects: Bool) throws(AgentConnectTrouble) -> AgentConnectProposal
}

extension AgentConnection { var chosen: [URL] { connected } }

struct AgentConnectTrouble: Error, Equatable { let words: String }

struct AgentConnectProposal {
  let folder: URL
  let connects: Bool
  /// The lines that go and come, each with - or + in front.
  let text: String
  /// Said beside the change, such as what won't work with it.
  var note: String?
  /// Writes exactly this change, or nothing.
  let apply: @MainActor () throws(AgentConnectTrouble) -> Void
}

/// The Connect Claude Code rows of Settings, General, Agents. Nothing is written before the change was on screen.
@MainActor
final class AgentConnect {
  /// Set at launch by the app. Without it the rows stay out.
  static var connection: AgentConnection?

  private let source: AgentConnection
  private let rebuild: () -> Void
  private(set) var asking: AgentConnectProposal?
  private(set) var trouble: String?
  /// Only probes replace this.
  var pickFolder: @MainActor () -> URL? = {
    let panel = NSOpenPanel()
    (panel.canChooseDirectories, panel.canChooseFiles, panel.showsHiddenFiles) = (true, false, true)
    panel.message = "Choose the folder Claude Code keeps its settings in."
    panel.prompt = "Choose"
    return panel.runModal() == .OK ? panel.url : nil
  }

  init(_ source: AgentConnection, rebuild: @escaping () -> Void) {
    (self.source, self.rebuild) = (source, rebuild)
  }

  func ask(_ folder: URL, connects: Bool) {
    trouble = nil
    do throws(AgentConnectTrouble) { asking = try source.proposal(folder, connects: connects) } catch { (asking, trouble) = (nil, error.words) }
    rebuild()
  }
  func cancel() {
    (asking, trouble) = (nil, nil)
    rebuild()
  }
  func confirm() {
    guard let asked = asking else { return }
    asking = nil
    do throws(AgentConnectTrouble) { try asked.apply(); trouble = nil } catch { trouble = error.words }
    rebuild()
  }

  var folders: [String] { source.connected.map(\.path) }
  static func name(_ folder: URL) -> String { (folder.path as NSString).abbreviatingWithTildeInPath }

  /// `line` makes a row with its control at the right, `text` a row of small words.
  func rows(width: CGFloat, line: (String, NSView) -> NSView, text: (String) -> NSView) -> [NSView] {
    func button(_ title: String, _ spoken: String, strong: Bool = true, _ run: @escaping () -> Void) -> OrbitPillButton {
      let b = OrbitPillButton(title: title, fontSize: 12, weight: strong ? .semibold : .medium,
        textColor: strong ? LibraryPalette.accent : LibraryPalette.subtleText,
        fill: strong ? LibraryPalette.accentFill : LibraryPalette.cardElevated,
        hoverFill: strong ? LibraryPalette.accentFillHover : LibraryPalette.hoverFill)
      b.accessibilityName = spoken
      b.onPress = run
      b.frame.size = NSSize(width: ceil(b.fittingWidth), height: 26)
      return b
    }
    var rows: [NSView] = []
    if let asked = asking {
      let name = Self.name(asked.folder), verb = asked.connects ? "Connect" : "Disconnect"
      rows.append(text("\(verb) Claude Code: Soltro would change \(name)/settings.json like this."))
      rows.append(Self.box(asked.text, width: width))
      if let note = asked.note { rows.append(text(note)) }
      if asked.connects { rows += source.words.map(text) }
      let yes = button(verb, "\(verb) Claude Code, \(name)") { [weak self] in self?.confirm() }
      let no = button("Cancel", "Cancel, change nothing", strong: false) { [weak self] in self?.cancel() }
      let pair = NSView(frame: NSRect(x: 0, y: 0, width: yes.frame.width + 8 + no.frame.width, height: 26))
      yes.frame.origin.x = no.frame.width + 8
      pair.addSubview(no)
      pair.addSubview(yes)
      rows.append(line("", pair))
    } else {
      let folders = source.connected
      for folder in folders {
        rows.append(line("Claude Code, \(Self.name(folder))", button("Disconnect…", "Disconnect Claude Code, \(Self.name(folder))", strong: false) { [weak self] in
          self?.ask(folder, connects: false)
        }))
      }
      if !folders.contains(where: { $0.path == source.usualFolder.path }) {
        rows.append(line("Connect Claude Code", button("Connect…", "Connect Claude Code, shows the change first") { [weak self] in
          guard let self else { return }
          ask(source.usualFolder, connects: true)
        }))
      }
      rows.append(line("Claude Code in another folder", button("Choose…", "Choose another Claude Code folder", strong: false) { [weak self] in
        guard let self, let folder = pickFolder() else { return }
        ask(folder, connects: true)
      }))
      if folders.isEmpty { rows.append(text("Shows what Claude Code is doing and lets you answer its permission requests. You see the exact change to its settings first.")) }
    }
    if let trouble { rows.append(text(trouble)) }
    return rows
  }

  /// The change itself, all of it. The arrow and page keys scroll it.
  static func box(_ change: String, width: CGFloat) -> NSView {
    let scroll = AgentRequestCard.Command(), view = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 0))
    view.isEditable = false
    view.isSelectable = false
    view.drawsBackground = false
    view.font = .code(11, .regular)
    view.textColor = LibraryPalette.primaryText
    view.textContainerInset = NSSize(width: 8, height: 8)
    view.string = change.isEmpty ? "Nothing to change." : change.visible
    view.setAccessibilityLabel("The exact change to settings.json")
    if let container = view.textContainer, let manager = view.layoutManager {
      manager.ensureLayout(for: container)
      view.frame.size.height = ceil(manager.usedRect(for: container).height) + 16
    }
    scroll.frame = NSRect(x: 0, y: 0, width: width, height: min(180, view.frame.height))
    scroll.drawsBackground = true
    scroll.backgroundColor = LibraryPalette.inputFill
    scroll.wantsLayer = true
    scroll.layer?.cornerRadius = LibraryTokens.radii.control
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.scrollerStyle = .overlay
    scroll.focusRingType = .exterior
    scroll.documentView = view
    return scroll
  }
}

extension ClaudeConnect: AgentConnection {
  var words: [String] { Self.explanation }
  var usualFolder: URL { Self.usual }
  var chosen: [URL] { folders }
  /// What settings.json says wins over what Orbit remembers. An unreadable one stays listed, so Disconnect can say why.
  var connected: [URL] {
    let known = folders.filter { state($0) != .off }
    return known.contains { $0.path == Self.usual.path } || state(Self.usual) != .on ? known : [Self.usual] + known
  }
  func proposal(_ folder: URL, connects: Bool) throws(AgentConnectTrouble) -> AgentConnectProposal {
    do throws(Trouble) {
      let change = try change(folder, connect: connects)
      return AgentConnectProposal(folder: folder, connects: connects, text: change.text, note: change.note) { () throws(AgentConnectTrouble) in
        do throws(Trouble) { try self.apply(change) } catch { throw AgentConnectTrouble(words: error.words) }
      }
    } catch { throw AgentConnectTrouble(words: error.words) }
  }
}
