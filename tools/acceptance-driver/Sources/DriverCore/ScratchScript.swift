import AcceptanceChecks
import Foundation

extension TargetApp {
  public var bundleID: String { "com.apple." + rawValue }
}

/// All the AppleScript the driver knows: it opens, focuses, sizes up and closes its own scratch windows, always by the
/// window's own ID. There is no way to send another script (`Outbox.run`).
public enum ScratchScript: Equatable, Sendable {
  case launch, activate, windowIDs
  /// TextEdit opens the scratch file.
  case open(file: String)
  /// Safari shows the scratch page.
  case newPage(address: String)
  /// Terminal runs the driver's own byte counter in a new window; answers the window's ID and its terminal.
  case countBytes(driver: String, folder: String, ticket: UUID)
  case exists(window: Int)
  /// What the window shows: a file's path, a page's address or a terminal. Missing when it has more than one tab.
  case shown(window: Int)
  case pageTitle(window: Int)
  /// Without saving.
  case close(window: Int)

  /// The whole script, or nil when `app` has no such thing.
  func source(for app: TargetApp) -> String? {
    guard let commands = commands(for: app) else { return nil }
    return """
      with timeout of 5 seconds
        tell application id "\(app.bundleID)"
          \(commands)
        end tell
      end timeout
      """
  }

  private func commands(for app: TargetApp) -> String? {
    switch (self, app) {
    case (.launch, _): return "launch"
    case (.activate, _): return "activate"
    case (.windowIDs, _): return "get id of every window"
    case (.open(let file), .textEdit): return "open (POSIX file \(Self.quoted(file)))"
    case (.newPage(let address), .safari): return "make new document with properties {URL:\(Self.quoted(address))}"
    case (.countBytes(let driver, let folder, let ticket), .terminal):
      let command = ["exec", Self.shell(driver), "--owner-run", "--terminal-receiver", Self.shell(folder), ticket.uuidString].joined(separator: " ")
      return """
        set scratchTab to do script \(Self.quoted(command))
        set scratchTTY to tty of scratchTab
        repeat with candidate in windows
          if tty of selected tab of candidate is scratchTTY then return {id of candidate, scratchTTY}
        end repeat
        """
    case (.exists(let id), _): return "return exists window id \(id)"
    case (.shown(let id), _):
      let ref = "window id \(id)", oneTab = "if (count of tabs of \(ref)) is not 1 then return missing value\n"
      let query = switch app {
      case .textEdit: "return path of document of \(ref)"
      case .safari: oneTab + "return URL of current tab of \(ref)"
      case .terminal: oneTab + "return tty of selected tab of \(ref)"
      }
      return "if not (exists \(ref)) then return missing value\n" + query
    case (.pageTitle(let id), .safari): return "get name of current tab of window id \(id)"
    case (.close(let id), .textEdit): return "close document of window id \(id) saving no"
    case (.close(let id), _): return "close window id \(id)"
    default: return nil
    }
  }

  private static func quoted(_ value: String) -> String {
    "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
  }

  private static func shell(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
