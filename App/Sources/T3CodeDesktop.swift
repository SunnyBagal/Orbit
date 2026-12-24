import AppKit

/// T3 Code's desktop app, as far as a thread's link goes: which app gets it, and which IDs may be in it.
///
/// Orbit never starts T3 Code. A server can run without the app, and an app started beside it can't use the same
/// threads, or stops that server.
struct T3CodeDesktop: Sendable {
  struct App: Equatable, Sendable {
    let pid: pid_t, bundle: String, place: URL
  }

  static let bundle = "com.t3tools.t3code"

  // What a probe replaces.
  /// The apps that run now with this bundle ID.
  var running: @MainActor @Sendable (_ bundle: String) -> [App] = Self.live
  /// Hands the link to this one app. False when macOS refused.
  var give: @MainActor @Sendable (_ link: URL, _ app: App) async -> Bool = Self.hand
  var front: @MainActor @Sendable (_ app: pid_t, _ again: Bool) async -> Bool = { await ($1 ? AppFront.again : AppFront()).bring($0) }

  /// Only T3 Code itself, whatever other app claims its links.
  @MainActor func app() -> App? { running(Self.bundle).first { $0.bundle == Self.bundle } }

  /// Whether both IDs have a form that T3 Code makes. Its app reads the first one as a page of its own when it isn't
  /// an environment, such as `settings`.
  static func knows(environment: String, thread: String) -> Bool {
    guard environment.wholeMatch(of: uuid) != nil, thread.utf8.count <= 512 else { return false }
    return thread.wholeMatch(of: uuid) != nil || thread.wholeMatch(of: named) != nil
  }

  // Computed, because a Regex isn't Sendable.
  private static var uuid: Regex<Substring> { /[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}/ }
  /// `mcp:` or `thread:`, then parts as JavaScript's `encodeURIComponent` leaves them.
  private static var named: Regex<Substring> { /(?:mcp|thread)(?::(?:[A-Za-z0-9_.!~*'()\-]|%[0-9A-F]{2})+)+/ }

  @MainActor private static func live(_ bundle: String) -> [App] {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundle).compactMap { app in
      guard !app.isTerminated, app.activationPolicy == .regular, let id = app.bundleIdentifier, let place = app.bundleURL else { return nil }
      return App(pid: app.processIdentifier, bundle: id, place: place)
    }
  }

  @MainActor private static func hand(_ link: URL, _ app: App) async -> Bool {
    let how = NSWorkspace.OpenConfiguration()
    how.promptsUserIfNeeded = false
    how.addsToRecentItems = false
    let got = try? await NSWorkspace.shared.open([link], withApplicationAt: app.place, configuration: how)
    return got?.processIdentifier == app.pid
  }
}
