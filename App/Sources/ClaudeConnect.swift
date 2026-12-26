import CryptoKit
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
    /// Other connected folders whose settings.json is this same file. They go with it.
    let also: [URL]
    /// What the person should know besides the text.
    var note: String? {
      if !also.isEmpty {
        let names = also.map { AgentText(name: AgentPlace.short($0.path)).shown }.joined(separator: ", ")
        return "\(names) \(also.count == 1 ? "uses" : "use") this same file, so this disconnects \(also.count == 1 ? "it" : "them") too."
      }
      return connects && !counts ? "This file already sends Claude Code’s telemetry somewhere else, so Soltro won’t show tokens for it." : nil
    }
    fileprivate let place: ClaudeTokens.Place?
    fileprivate let before: Data?
    fileprivate let clean: Data // without Orbit's lines
    fileprivate let after: Data
  }

  enum Trouble: Error, Equatable {
    case noFolder, unreadable, readOnly, changed, failed
    /// In plain words, for the person.
    var words: String {
      switch self {
      case .noFolder: "That isn’t a Claude Code folder."
      case .unreadable: "Soltro can’t safely change settings.json there, so it left it alone. Check that it’s valid JSON."
      case .readOnly: "settings.json is read-only there, so Soltro left it alone. Allow changes to it first, then try again."
      case .changed: "settings.json has changed since Soltro showed this. Look at the change again."
      case .failed: "Soltro couldn’t write settings.json. Nothing was changed."
      }
    }
  }

  /// What the person says yes to.
  static let explanation = [
    "Soltro adds a small helper to this folder’s settings.json. Claude Code then tells Soltro when a session starts, works, needs you or ends.",
    "Soltro reads each session’s name, project folder, model, context size and plan limits, and what it does now: the name of the file, or the whole shell command. It shows the commands that run and the last three that ended, and whether they worked, never what they printed. When Claude Code asks for permission, Soltro reads the whole command or the file’s path, so you can answer here.",
    "Your prompts, Claude’s replies and the contents of files also pass through the helper. It skips them without reading them.",
    "Sessions that are already open show up at once. Their tokens count only after you quit Claude Code and start it again, for example with claude --continue.",
    "To count tokens, Soltro turns on Claude Code’s own telemetry and has it sent to Soltro on this Mac, not to a server. It also holds your account’s email and IDs, which Soltro skips. If you send Claude Code’s telemetry somewhere from your shell, its logs would come here instead. While Soltro isn’t running, another program on this Mac could take its place and receive that telemetry.",
    "All of this stays in memory on this Mac. Soltro never saves commands, names or titles, only how many tokens were used each day, for 30 days.",
    "Your other hooks and your status line keep working. Turning this off gives the file back as it was, with the changes you made since. Soltro keeps a copy of it from before beside it.",
    "Disconnect before you delete Soltro. Your status line runs inside Soltro’s helper, so without Soltro it would be gone until you take Soltro’s lines out of settings.json.",
  ]

  private let defaults: UserDefaults
  private let helper: String
  private static let key = "OrbitClaudeFolders", tokens = "OrbitClaudeTokens", originals = "OrbitClaudeOriginals"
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

  /// For each settings.json with Orbit in it: where the copy from before is, and the hashes of that copy and of what Orbit wrote.
  private struct Kept {
    let copy: String?, was: String, written: String
    init(copy: String?, was: String, written: String) { (self.copy, self.was, self.written) = (copy, was, written) }
    init?(_ words: [String: String]) {
      guard let was = words["was"], let written = words["written"] else { return nil }
      self.init(copy: words["copy"], was: was, written: written)
    }
    var words: [String: String] { ["was": was, "written": written].merging(copy.map { ["copy": $0] } ?? [:]) { a, _ in a } }
    /// The copy, if nobody has touched it.
    var original: Data? { copy.flatMap { FileManager.default.contents(atPath: $0) }.flatMap { ClaudeConnect.hash($0) == was ? $0 : nil } }
  }
  private var kept: [String: [String: String]] {
    get { defaults.dictionary(forKey: Self.originals) as? [String: [String: String]] ?? [:] }
    set { defaults.set(newValue.isEmpty ? nil : newValue, forKey: Self.originals) }
  }
  private nonisolated static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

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
    let before = try Self.read(folder), file = Self.real(folder)
    if before != nil, access(Self.file(folder).path, W_OK) != 0 { throw .readOnly }
    do {
      var settings = try ClaudeSettings(before ?? Data()), clean = before ?? Data()
      let place = place ?? next, kept = file.flatMap { self.kept[$0] }.flatMap(Kept.init), original = kept?.original
      if let original, kept?.written == Self.hash(clean) {
        clean = original // nobody has changed the file since
      } else if settings.isConnected || settings.tokens != nil {
        try settings.disconnect(original.map { try ClaudeSettings($0) })
        clean = Data(settings.bytes)
      }
      settings = try ClaudeSettings(clean)
      if connect { try settings.connect(helper, tokens: place) }
      let after = connect ? Data(settings.bytes) : clean
      let also = connect || file == nil ? [] : folders.filter { $0.path != folder.path && Self.real($0) == file }
      return Change(folder: folder, connects: connect, text: Self.difference(before ?? Data(), after),
                    counts: settings.tokens == place, also: also, place: place, before: before, clean: clean, after: after)
    } catch { throw .unreadable }
  }

  /// Writes exactly that change, all at once. Connect keeps the file as it was beside it.
  func apply(_ change: Change) throws(Trouble) {
    guard try Self.read(change.folder) == change.before else { throw .changed }
    // Someone's settings.json may be a link into a folder of their own. The link stays.
    let file = Self.file(change.folder).resolvingSymlinksInPath(), manager = FileManager.default
    if change.before != nil, access(file.path, W_OK) != 0 { throw .readOnly }
    if change.before != change.after, !(change.before == nil && !change.connects) {
      let new = file.deletingLastPathComponent().appendingPathComponent(".settings.json.orbit-\(UUID().uuidString)")
      do {
        let mode = try change.before == nil ? 0o600 : manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int ?? 0o600
        let copy = change.connects && change.before != nil ? try Self.keep(change.clean, beside: Self.file(change.folder)) : nil
        // With the telemetry secret in it, the file is for the person's own account only. Else it stays as open as it was.
        let rights = change.connects && change.counts ? mode & 0o700 : mode
        guard manager.createFile(atPath: new.path, contents: change.after, attributes: [.posixPermissions: rights]) else { throw Trouble.failed }
        guard try Self.read(change.folder) == change.before else { throw Trouble.changed }
        guard rename(new.path, file.path) == 0 else { throw Trouble.failed }
        if let real = Self.real(change.folder) {
          kept[real] = change.connects ? Kept(copy: copy, was: Self.hash(change.clean), written: Self.hash(change.after)).words : nil
        }
      } catch {
        unlink(new.path)
        throw error as? Trouble ?? .failed
      }
    }
    let was = folders, old = place
    if change.connects, change.counts, place == nil { place = change.place }
    let gone = [change.folder.path] + change.also.map(\.path), others = was.filter { !gone.contains($0.path) }
    folders = change.connects ? others + [change.folder] : others
    if folders.isEmpty { (place, next) = (nil, ClaudeTokens.Place.new()) }
    if was.isEmpty != folders.isEmpty || place != old { onChange?() }
  }

  /// A copy with a name of its own, which only the person's account can open: it can hold keys. A file that is already there stays as it is, whoever made it.
  private static func keep(_ data: Data, beside file: URL) throws -> String {
    for i in 1..<100 {
      let path = file.path + ".before-orbit" + (i == 1 ? "" : "-\(i)")
      let new = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
      if new < 0 {
        guard errno == EEXIST else { throw Trouble.failed }
        var info = stat()
        if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, Int(info.st_size) == data.count, FileManager.default.contents(atPath: path) == data { return path }
        continue
      }
      let handle = FileHandle(fileDescriptor: new, closeOnDealloc: true)
      try handle.write(contentsOf: data)
      return path
    }
    throw Trouble.failed
  }

  /// The file itself, behind any links. Nil when there is none.
  private static func real(_ folder: URL) -> String? {
    guard let path = realpath(file(folder).path, nil) else { return nil }
    defer { free(path) }
    return String(cString: path)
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
    let old = String(decoding: before, as: UTF8.self).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    let new = String(decoding: after, as: UTF8.self).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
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
