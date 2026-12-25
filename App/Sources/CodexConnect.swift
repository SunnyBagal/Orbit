import AppKit

/// Lets Orbit listen to Codex's own server, for each Codex folder the person switches on. The one type a switch needs.
/// It's off until then, and changes nothing in Codex: no setting, no hook, no file.
@MainActor
final class CodexConnect {
  static let shared = CodexConnect()
  /// A folder was switched on or off.
  var onChange: (() -> Void)?
  /// A permission request came or went.
  var onWake: (() -> Void)?

  /// What the person says yes to.
  static let explanation = [
    "Soltro listens to the server that Codex runs on this Mac. It changes nothing in Codex and never starts, stops or updates that server.",
    "Soltro reads each session’s name, project folder, model, tokens, context size and plan limits, and what it does now, such as the name of a file. It keeps the whole text of the commands Codex runs: up to eight at work and the last three that ended. When Codex asks for permission, Soltro reads the whole command or the files’ paths, so you can answer here.",
    "Codex also sends its replies, the output of commands and the changes in files. Soltro refuses those it can, and skips the rest without reading them.",
    "All of this stays in memory on this Mac. Soltro never saves commands, names or titles, only how many tokens were used each day, for 30 days.",
    "Always in Soltro adds the rule that Codex suggests to this Codex folder. It then counts in every project that uses the folder, and those commands run outside Codex’s sandbox.",
    "The answers are only for work inside the session’s project. A command or an edit that lands elsewhere, also through a link, can only be opened.",
    "Only a session on Codex’s shared server can be read and answered here. One started with --no-daemon isn’t on it: start it without --no-daemon if you want to answer it from Soltro. In Herdr, Codex’s commands then run outside Herdr, which asks for --no-daemon for that reason.",
  ]

  private let defaults: UserDefaults
  private static let key = "OrbitCodexFolders"
  private weak var adapter: CodexAdapter?
  private var observers: [(NotificationCenter, any NSObjectProtocol)] = []

  init(defaults: UserDefaults = .standard) { self.defaults = defaults }

  /// Where Codex keeps its things unless told otherwise.
  static var usual: URL { URL(fileURLWithPath: NSHomeDirectory() + "/.codex", isDirectory: true) }

  /// The folders the person switched on. Orbit looks for a server in no other.
  var folders: [URL] { (defaults.stringArray(forKey: Self.key) ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) } }

  func isOn(_ folder: URL) -> Bool { folders.contains { $0.path == folder.path } }

  /// False when that isn't a folder.
  @discardableResult
  func set(_ folder: URL, on: Bool) -> Bool {
    var isFolder: ObjCBool = false
    guard !on || (FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder) && isFolder.boolValue) else { return false }
    guard isOn(folder) != on else { return true }
    let others = folders.map(\.path).filter { $0 != folder.path }
    defaults.set(on ? others + [folder.path] : others, forKey: Self.key)
    onChange?()
    return true
  }

  /// How things stand with one folder, in plain words. Nil while it's off.
  func words(_ folder: URL) async -> String? {
    guard isOn(folder), let status = await adapter?.status(folder.path) else { return nil }
    return switch status {
    case .notRunning: "Codex’s server isn’t running. It starts with the next Codex session."
    case .unreachable: "Soltro can’t reach Codex’s server. It keeps trying."
    case .connected: "Connected."
    case .untested: "Connected. This version of Codex hasn’t been tested with Soltro, so you can’t answer requests here."
    }
  }

  func adapter(projects: @escaping @Sendable () -> Bool) -> CodexAdapter? {
    observers.forEach { $0.0.removeObserver($0.1) }
    observers = []
    guard !folders.isEmpty else { return nil }
    let new = CodexAdapter(folders.map(\.path), projects: projects) { [weak self] in Task { @MainActor in self?.onWake?() } }
    adapter = new
    // The moments that also pause the clipboard check, so none of them is a wake of its own.
    let workspace = NSWorkspace.shared.notificationCenter, distributed: NotificationCenter = DistributedNotificationCenter.default()
    let pauses = [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification].map { (workspace, $0) }
      + [(distributed, Notification.Name("com.apple.screenIsLocked"))]
    observers = pauses.map { center, name in
      (center, center.addObserver(forName: name, object: nil, queue: .main) { [weak new] _ in Task { await new?.rest() } })
    }
    return new
  }
}
