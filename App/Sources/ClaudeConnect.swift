import Foundation

/// Connects Orbit to one Claude Code folder, and takes it out again. The one type a switch needs.
///
/// Ask for the `change`, show its `text`, and `apply` that same change once the person says yes.
/// Nothing is written before that, and nothing if the file has changed since.
@MainActor
final class ClaudeConnect {
  static let shared = ClaudeConnect()
  /// The first folder was connected, or the last one disconnected.
  var onChange: (() -> Void)?
  /// A permission request came or went.
  var onWake: (() -> Void)?

  enum State: Equatable { case off, on, unreadable }

  /// One change to one settings.json, exactly as it will be written.
  struct Change: Equatable {
    let folder: URL
    let connects: Bool
    /// The lines that go and come, each with - or + in front.
    let text: String
    /// False when this file already sends its telemetry elsewhere, so Orbit can't count tokens.
    let counts: Bool
    fileprivate let place: ClaudeTokens.Place?
    fileprivate let before: Data?
    fileprivate let after: Data
  }

  enum Trouble: Error, Equatable {
    case noFolder, unreadable, changed, failed
    /// In plain words, for the person.
    var words: String {
      switch self {
      case .noFolder: "That isn’t a Claude Code folder."
      case .unreadable: "Orbit can’t safely change settings.json there, so it left it alone. Check that it’s valid JSON."
      case .changed: "settings.json has changed since Orbit showed this. Look at the change again."
      case .failed: "Orbit couldn’t write settings.json. Nothing was changed."
      }
    }
  }

  /// What the person says yes to.
  static let explanation = [
    "Orbit adds a small helper to this folder’s settings.json. Claude Code then tells Orbit when a session starts, works, needs you or ends.",
    "Orbit reads each session’s name, project folder, model, context size and plan limits, and what it does now: the name of the file, or the whole shell command. It shows the commands that run and the last three that ended, and whether they worked, never what they printed. When Claude Code asks for permission, Orbit reads the whole command or the file’s path, so you can answer here.",
    "Your prompts, Claude’s replies and the contents of files also pass through the helper. It skips them without reading them.",
    "Sessions that are already open show up at once. Their tokens count only after you quit Claude Code and start it again, for example with claude --continue.",
    "To count tokens, Orbit turns on Claude Code’s own telemetry and has it sent to Orbit on this Mac, not to a server. It also holds your account’s email and IDs, which Orbit skips. If you send Claude Code’s telemetry somewhere from your shell, its logs would come here instead.",
    "All of this stays in memory on this Mac. Orbit never saves commands, names or titles, only how many tokens were used each day, for 30 days.",
    "Your other hooks and your status line keep working. Turning this off removes only what Orbit added.",
  ]

  private let defaults: UserDefaults
  private let helper: String
  private static let key = "OrbitClaudeFolders", tokens = "OrbitClaudeTokens"
  private lazy var next = ClaudeTokens.Place.new() // the same in every change shown, until one is applied

  init(defaults: UserDefaults = .standard, helper: String = Bundle.main.bundlePath + "/Contents/MacOS/agents-helper") {
    self.defaults = defaults
    self.helper = helper
  }

  /// Where Claude Code keeps its settings unless told otherwise.
  static var usual: URL { URL(fileURLWithPath: NSHomeDirectory() + "/.claude", isDirectory: true) }

  /// The folders the person has connected. No other folder is ever read.
  private(set) var folders: [URL] {
    get { (defaults.stringArray(forKey: Self.key) ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) } }
    set { defaults.set(newValue.map(\.path), forKey: Self.key) }
  }

  /// One place for all folders. It's in Orbit's own settings and in the settings.json of each.
  private var place: ClaudeTokens.Place? {
    get {
      guard let words = defaults.string(forKey: Self.tokens)?.split(separator: " "), words.count == 2, let port = UInt16(words[0]) else { return nil }
      return ClaudeTokens.Place(port: port, secret: String(words[1]))
    }
    set { defaults.set(newValue.map { "\($0.port) \($0.secret)" }, forKey: Self.tokens) }
  }

  func adapter(projects: @escaping @Sendable () -> Bool) -> ClaudeAdapter? {
    guard !folders.isEmpty else { return nil }
    let place = place
    return ClaudeAdapter(projects: projects, wake: { [weak self] in Task { @MainActor in self?.onWake?() } }, tokens: {
      place.flatMap { ClaudeTokens($0) }.map { tokens in { tokens.drain(at: $0) } }
    })
  }

  /// What settings.json says now. Reads the file, so ask only for a folder the person chose.
  func state(_ folder: URL) -> State {
    do {
      guard let data = try Self.read(folder) else { return .off }
      return try ClaudeSettings(data).isConnected ? .on : .off
    } catch { return .unreadable }
  }

  /// The exact change, to show first. Writes nothing.
  func change(_ folder: URL, connect: Bool) throws(Trouble) -> Change {
    let before = try Self.read(folder)
    do {
      var settings = try ClaudeSettings(before ?? Data())
      let place = place ?? next
      if connect { try settings.connect(helper, tokens: place) } else { try settings.disconnect() }
      let after = Data(settings.bytes)
      return Change(folder: folder, connects: connect, text: Self.difference(before ?? Data(), after),
                    counts: place != nil && settings.tokens == place, place: place, before: before, after: after)
    } catch { throw .unreadable }
  }

  /// Writes exactly that change, all at once, and keeps the file as it was beside it.
  func apply(_ change: Change) throws(Trouble) {
    guard try Self.read(change.folder) == change.before else { throw .changed }
    // Someone's settings.json may be a link into a folder of their own. The link stays.
    let file = Self.file(change.folder).resolvingSymlinksInPath(), manager = FileManager.default
    if change.before != change.after, !(change.before == nil && !change.connects) {
      let new = file.deletingLastPathComponent().appendingPathComponent(".settings.json.orbit-\(UUID().uuidString)")
      do {
        let mode = try change.before == nil ? 0o600 : manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int ?? 0o600
        if let before = change.before {
          let backup = Self.file(change.folder).appendingPathExtension("before-orbit")
          try before.write(to: backup, options: .atomic)
          try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: backup.path)
        }
        guard manager.createFile(atPath: new.path, contents: change.after, attributes: [.posixPermissions: mode]) else { throw Trouble.failed }
        guard try Self.read(change.folder) == change.before else { throw Trouble.changed }
        guard rename(new.path, file.path) == 0 else { throw Trouble.failed }
      } catch {
        unlink(new.path)
        throw error as? Trouble ?? .failed
      }
    }
    let was = folders, old = place
    if change.connects, change.counts, place == nil { place = change.place }
    let others = was.filter { $0.path != change.folder.path }
    folders = change.connects ? others + [change.folder] : others
    if folders.isEmpty { (place, next) = (nil, ClaudeTokens.Place.new()) }
    if was.isEmpty != folders.isEmpty || place != old { onChange?() }
  }

  private static func file(_ folder: URL) -> URL { folder.appendingPathComponent("settings.json") }

  /// Nil when there is no file yet.
  private static func read(_ folder: URL) throws(Trouble) -> Data? {
    var isFolder: ObjCBool = false
    guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else { throw .noFolder }
    let path = file(folder).path
    var info = stat()
    if lstat(path, &info) != 0 {
      if errno == ENOENT { return nil }
      throw .unreadable
    }
    guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 4 << 20, let data = FileManager.default.contents(atPath: path) else { throw .unreadable }
    return data
  }

  /// Only what goes and what comes, line by line.
  private static func difference(_ before: Data, _ after: Data) -> String {
    let old = String(decoding: before, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let new = String(decoding: after, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let steps = new.difference(from: old)
    var lines: [(Int, String)] = []
    for step in steps {
      switch step {
      case .remove(let i, let line, _): lines.append((i * 2, "- " + line))
      case .insert(let i, let line, _): lines.append((i * 2 + 1, "+ " + line))
      }
    }
    return lines.sorted { $0.0 < $1.0 }.map(\.1).joined(separator: "\n")
  }
}
