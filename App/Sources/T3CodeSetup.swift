import AppKit

/// T3 Code's switch, and the one place that makes its adapter and closes it.
///
/// `adapter` is there exactly while the switch is on. Whoever lists the agents reads it on each sweep,
/// sets `onChange` to hear when it comes or goes, and `onWake` to be told that a thread waits or no
/// longer does. Nothing here has a timer: Settings asks when it's shown.
@MainActor
final class T3CodeSetup {
  static let shared = T3CodeSetup()
  /// What Settings shows has changed.
  static let didChange = Notification.Name("OrbitT3CodeSetupDidChange")

  enum Action: String {
    case signIn = "Sign In…", signInAgain = "Sign In Again…", check = "Check Again", stop = "Cancel", removeKey = "Try Again"
  }

  struct Note: Equatable {
    let text: String
    var action: Action?
  }

  private enum Leaving { case signingOut, signedOut, stillListed, keyLeft }

  private(set) var adapter: T3CodeAdapter?
  var onChange: (() -> Void)?
  var onWake: (() -> Void)?
  /// Whether Orbit's sweeps ask the adapter. If not, nobody but Settings does.
  var isSwept: () -> Bool = { true }

  private let defaults: UserDefaults
  private let parts: T3CodeAdapter.Parts
  private let open: @MainActor (URL) -> Void
  private var status: T3CodeAdapter.Status? // nil until the first look
  private var signingIn = false, stopped = false
  private var last: T3CodeSignIn.Outcome? // how the last sign-in ended, until the next one
  private var leaving: Leaving?
  private static let onKey = "OrbitShowT3Code", leftKey = "OrbitT3CodeKeyLeft"
  private static let listedKey = "OrbitT3CodeListed" // T3 has Orbit in its access list

  init(defaults: UserDefaults = .standard, parts: T3CodeAdapter.Parts = .init(),
       open: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }) {
    self.defaults = defaults
    self.parts = parts
    self.open = open
    if isOn { make() } else if defaults.bool(forKey: Self.leftKey) { leaving = .keyLeft }
  }

  var isOn: Bool {
    get { defaults.bool(forKey: Self.onKey) }
    set {
      guard newValue != isOn else { return }
      defaults.set(newValue, forKey: Self.onKey)
      if newValue {
        // While the last sign-out runs, it would take the new sign-in with it. It turns this on when done.
        if leaving != .signingOut { make(); refresh() }
      } else if let old = adapter {
        adapter = nil
        onChange?()
        leave(old)
      }
      tell()
    }
  }

  private func make() {
    (status, last, leaving, signingIn) = (nil, nil, nil, false)
    adapter = fresh()
    onChange?()
  }

  private func fresh() -> T3CodeAdapter {
    T3CodeAdapter(parts) { [weak self] in Task { @MainActor in self?.onWake?() } }
  }

  /// Agents were switched off, which closed the adapter for good. The next one is ready for when they're on again.
  func renew() {
    guard adapter != nil else { return }
    signingIn = false
    adapter = fresh()
    tell()
  }

  /// Closed first, so a sign-in that ends just now can't leave a key behind.
  private func leave(_ old: T3CodeAdapter) {
    leaving = .signingOut
    defaults.set(true, forKey: Self.leftKey) // in case Orbit quits before it's done
    Task {
      await old.close()
      let gone = await old.signOut(), listed = await !old.gaveBack && defaults.bool(forKey: Self.listedKey)
      if !listed || gone { defaults.removeObject(forKey: Self.listedKey) }
      if gone { defaults.removeObject(forKey: Self.leftKey) }
      leaving = !gone ? .keyLeft : listed ? .stillListed : .signedOut
      if isOn { make(); refresh() }
      tell()
    }
  }

  /// One look at T3, when Settings comes up or Orbit comes to the front.
  func refresh() {
    guard let adapter, !signingIn else { return }
    Task {
      let now = await look(adapter)
      // Agents were switched off meanwhile, so that answer came from a closed one.
      guard adapter === self.adapter else { return refresh() }
      guard now != status else { return }
      show(now)
      tell()
    }
  }

  /// The connection stays only for a sweep.
  private func look(_ adapter: T3CodeAdapter) async -> T3CodeAdapter.Status {
    let now = await adapter.check()
    if !isSwept() { await adapter.hangUp() }
    return now
  }

  private func show(_ now: T3CodeAdapter.Status) {
    status = now
    if now == .connected { defaults.set(true, forKey: Self.listedKey) }
    if now == .signInAgain { defaults.removeObject(forKey: Self.listedKey) } // T3 ended it, or its 30 days did
  }

  func act(_ action: Action) {
    switch action {
    case .signIn, .signInAgain: signIn()
    case .check: last = nil; refresh(); tell()
    case .stop: stopped = true; if let adapter { Task { await adapter.stopSignIn() } }
    case .removeKey: if !isOn, leaving == .keyLeft { leave(T3CodeAdapter(parts) {}); tell() }
    }
  }

  private func signIn() {
    guard let adapter, !signingIn else { return }
    (signingIn, stopped, last) = (true, false, nil)
    tell()
    let open = open
    Task {
      let end = await adapter.signIn { await open($0) }
      guard adapter === self.adapter else { return }
      signingIn = false
      if end == .done { defaults.set(true, forKey: Self.listedKey) }
      last = stopped || end == .done || end == .notRunning ? nil : end
      let now = await look(adapter)
      guard adapter === self.adapter else { return }
      show(now)
      tell()
    }
  }

  private func tell() { NotificationCenter.default.post(name: Self.didChange, object: self) }

  // MARK: Words

  static let explanation = [
    "Soltro asks T3 Code for Read only access. That access could read all your T3 Code conversations. Soltro uses only whether a thread is working, waiting or done, when it started, and its agent and model.",
    "The key stays in this Mac’s keychain. Soltro isn’t made by T3.",
  ]

  /// Nil when there is nothing to say.
  var note: Note? {
    guard isOn, leaving != .signingOut else {
      switch leaving {
      case nil: return nil
      case .signingOut: return .init(text: "Signing out…")
      case .signedOut: return .init(text: "Off. No key is left in this Mac’s keychain.")
      case .stillListed: return .init(text: Self.listed)
      case .keyLeft:
        return .init(text: "Soltro couldn’t remove its key from this Mac’s keychain. Try again, or delete “Orbit: T3 Code” in Keychain Access.", action: .removeKey)
      }
    }
    if signingIn { return .init(text: "Finish in your browser. Pick Read only there.", action: .stop) }
    switch last {
    case .denied: return .init(text: "You said no in T3 Code. Soltro has no access.", action: .signIn)
    case .tooMuch: return .init(text: "That was more than Read only, so Soltro gave it back. Pick Read only.", action: .signIn)
    case .tooMuchLeft: return .init(text: Self.left, action: .signIn)
    case .timedOut: return .init(text: "The sign-in took too long.", action: .signIn)
    case .needsUpdate: return Self.old
    case .failed: return .init(text: "The sign-in didn’t work. Try again.", action: .signIn)
    case nil, .done, .notRunning: break
    }
    switch status {
    case nil: return .init(text: "Looking for T3 Code…")
    case .notRunning: return .init(text: "T3 Code isn’t running on this Mac. Start it, then check again.", action: .check)
    case .unreachable: return .init(text: "Soltro can’t reach T3 Code, or can’t tell that it’s really T3 Code. Check again in a moment.", action: .check)
    case .connected: return .init(text: "Signed in, Read only.")
    case .remote: return .init(text: "This T3 Code is on another computer or a network address. Soltro doesn’t support that.", action: .check)
    case .needsUpdate: return Self.old
    case .signIn: return .init(text: "Not signed in.", action: .signIn)
    case .signInAgain: return .init(text: "Your sign-in has ended.", action: .signInAgain)
    }
  }

  /// Those that need the most room.
  static let longest = [Note(text: left, action: .signInAgain), Note(text: listed)]
  private static let listed = "Off. No key is left in this Mac’s keychain, but T3 Code couldn’t be told. It lists Soltro for up to 30 days. You can remove it there, under Settings, Sharing & access."
  private static let left = "That was more than Read only. Soltro didn’t keep it, but T3 Code still lists it. Remove Soltro there, under Settings, Sharing & access."
  private static let old = Note(text: "This T3 Code is too old. Update it to 0.1.12 or later, then check again.", action: .check)
}
