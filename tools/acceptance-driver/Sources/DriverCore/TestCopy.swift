import AcceptanceChecks
import AppKit
import ApplicationServices
import Darwin

/// The only Orbit the driver may touch: a copy with its own bundle ID, data folder and settings,
/// made by `scripts/prepare_test_copy.py`. The real Orbit is always refused, and no option changes that.
public enum TestCopy {
  public static let bundleID = "com.sunnybagal.orbit.testcopy"
  public static let realBundleID = "com.sunnybagal.orbit"
  /// The one source the copy's settings let in (`org.nspasteboard.source`). Every clip the driver
  /// makes names it and no real app has it, so the copy stores nothing else that is copied.
  public static let clipSource = "com.sunnybagal.orbit.testcopy.clips"

  /// Clipboard managers that would record every test clip and push real ones out when full. They are
  /// only looked up among the running apps, by these IDs.
  static let clipboardManagers = ["org.p0deje.Maccy"]

  /// Whether an app of this name keeps a clipboard history: the rule of `MANAGERS` in `scripts/day_guard.py`, which a
  /// test compares. It can't know a manager whose name says nothing.
  static func isManager(_ app: String) -> Bool {
    let name = app.lowercased()
    let known = ["maccy", "flycut", "jumpcut", "raycast", "alfred", "launchbar", "unclutter", "yippy", "keyboard maestro",
                 "keyboard maestro engine", "bettertouchtool", "copied"]
    if known.contains(name) || name.hasPrefix("copy em") || name.hasPrefix("copy 'em") { return true }
    if name.hasPrefix("alfred "), name.count > 7, name.dropFirst(7).allSatisfy(\.isNumber) { return true }
    // Clipy, CopyClip, Paste, Pastebot, but not Eclipse.
    return name.contains("paste") || name.replacingOccurrences(of: "eclip", with: "-").contains("clip")
  }

  /// Where the copy and its data are, as real paths. Fixed, so there is nothing to point elsewhere.
  public struct Place: Equatable, Sendable {
    public let app: String
    public let home: String
    public var executable: String { app + "/Contents/MacOS/Orbit" }
    public var storeFolder: String { home + "/Library/Application Support/Orbit" }
    public var store: String { storeFolder + "/orbit.sqlite" }

    public init(userHome: String) {
      let folder = realPath(userHome) + "/Projects/orbit-work/test-copy"
      app = folder + "/Orbit Test Copy.app"
      home = folder + "/home"
    }

    /// The user's home from the account, not from the environment.
    public static var current: Place { Place(userHome: getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? "/var/empty") }
  }

  /// What the system says about the target process now.
  public struct Facts: Equatable, Sendable {
    public var pid: pid_t
    public var bundleID: String?
    public var bundlePath: String?
    public var executable: String?
    /// Every `orbit.sqlite` the process has open; nil when its files can't be listed.
    public var openStores: Set<String>?
    /// The most names any of those files has on disk. More than one: the file is also somewhere else, perhaps the real store.
    public var storeLinks: Int
    /// Another Orbit is running. The hotkey, clicks and the pointer go to the whole session, so it could take them.
    public var otherOrbit: Bool
    /// One of `clipboardManagers` is running, or an app that `isManager` knows by name.
    public var clipboardManager: Bool
    /// That app's name; nil when it is Maccy, found by its ID.
    public var managerName: String?

    public init(pid: pid_t, bundleID: String?, bundlePath: String?, executable: String?, openStores: Set<String>?, storeLinks: Int, otherOrbit: Bool,
                clipboardManager: Bool, managerName: String? = nil) {
      self.pid = pid
      self.bundleID = bundleID
      self.bundlePath = bundlePath
      self.executable = executable
      self.openStores = openStores
      self.storeLinks = storeLinks
      self.otherOrbit = otherOrbit
      self.clipboardManager = clipboardManager
      self.managerName = managerName
    }
  }

  /// Why nothing may be sent to this process, or nil when it is the test copy.
  public static func refusal(_ facts: Facts, place: Place) -> String? {
    let paths = [facts.bundlePath, facts.executable, place.app].compactMap { $0 }
    if facts.bundleID == realBundleID || paths.contains(where: isInstalled) { return "refused: this is the installed Orbit, not the test copy" }
    if let reason = crowded(facts) { return reason }
    guard facts.pid > 0, facts.bundleID == bundleID else { return "refused: the target does not have the test copy's bundle ID" }
    guard facts.bundlePath == place.app, facts.executable == place.executable else { return "refused: the target does not run from the test copy's folder" }
    guard let stores = facts.openStores else { return "refused: the target's open files could not be read" }
    // First, because macOS may report a file with two names under either one.
    guard facts.storeLinks <= 1 else { return "refused: the test copy's store is linked to another file" }
    guard stores == [place.store] else { return "refused: the target does not have the test copy's own store open" }
    guard facts.storeLinks == 1 else { return "refused: the test copy's store is linked to another file" }
    return nil
  }

  /// Why nothing may be sent or opened whatever the target is: another app would take part in the run.
  static func crowded(_ facts: Facts) -> String? {
    if facts.otherOrbit { return "refused: another Orbit is running; quit it first" }
    if facts.clipboardManager { return "refused: \(facts.managerName ?? "Maccy") is running and would record the test clips; quit it first" }
    return nil
  }

  /// Why the app at the copy's place may not be opened, or nil. Read from disk just before: the bundle could
  /// have been swapped while the copy was quit.
  static func openRefusal(place: Place, in system: System) -> String? {
    if let reason = crowded(facts(of: 0, in: system)) { return reason }
    let info = place.app + "/Contents/Info.plist"
    guard [place.app, info, place.executable].allSatisfy({ realPath($0) == $0 }),
          let data = FileManager.default.contents(atPath: info),
          let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          plist["CFBundleIdentifier"] as? String == bundleID else { return "refused: the app in the test copy's place is not the test copy" }
    return nil
  }

  /// Why the copy could take in a real clip, or nil when its saved settings let in only the driver's.
  public static func settingsRefusal(_ settings: [String: Any]?) -> String? {
    guard let settings, settings["ignoreAllAppsExceptListed"] as? Bool == true, settings["ignoredApps"] as? [String] == [clipSource] else {
      return "refused: the test copy would store other apps' copies; prepare it again"
    }
    return nil
  }

  /// Checks that can't run on the copy, with the reason they are reported as skipped.
  public static let notCovered = [
    "A001": "half of it is TextEdit's own copy, which can't name the driver as its source, so the test copy ignores it",
  ]

  /// Proof that a process was the test copy, needed to open its store or make an `Outbox`. Only `confirm` gives one.
  public struct Confirmed {
    public let pid: pid_t
    public let place: Place
    fileprivate init(pid: pid_t, place: Place) { (self.pid, self.place) = (pid, place) }
  }

  /// The run's start: throws unless `pid` is the test copy, alone.
  public static func confirm(_ pid: pid_t, place: Place) throws -> Confirmed { try confirm(pid, place: place, in: .live) }

  static func confirm(_ pid: pid_t, place: Place, in system: System) throws -> Confirmed {
    if let reason = refusal(facts(of: pid, in: system), place: place) { throw HarnessError(reason) }
    return Confirmed(pid: pid, place: place)
  }

  // MARK: Reading the facts

  struct OpenFile: Equatable {
    var path: String
    /// Its hard links.
    var links: Int
  }

  /// The Mac the facts are read from. A test makes one up; the driver can only use `live`.
  struct System {
    var bundle: (pid_t) -> (id: String?, path: String?)
    var executable: (pid_t) -> String?
    var openFiles: (pid_t) -> [OpenFile]?
    /// An app with this bundle ID is running.
    var runs: (String) -> Bool
    /// Every process; nil when they can't be listed.
    var processes: () -> [pid_t]?
    /// Whose window a click at a global point would hit now, whatever app it is; nil when nobody can say.
    var windowOwner: @MainActor (CGPoint) -> pid_t? = { _ in nil }
    /// The address of the file a window shows (`AXDocument`); nil when it shows none.
    var document: @MainActor (AXUIElement) -> String? = { _ in nil }

    static var live: System {
      System(bundle: { pid in
        let app = NSRunningApplication(processIdentifier: pid)
        return (app?.bundleIdentifier, app?.bundleURL.map { realPath($0.path) })
      }, executable: TestCopy.executable, openFiles: TestCopy.openFiles, runs: { id in
        NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { !$0.isTerminated }
      }, processes: TestCopy.processes, windowOwner: { TestCopy.windowOwner(at: $0) }, document: TestCopy.document)
    }
  }

  public static func facts(of pid: pid_t) -> Facts { facts(of: pid, in: .live) }

  static func facts(of pid: pid_t, in system: System) -> Facts {
    let bundle = system.bundle(pid)
    let maccy = clipboardManagers.contains(where: system.runs)
    let other = maccy ? nil : otherManager(in: system)
    let stores = system.openFiles(pid)?.filter { ($0.path as NSString).lastPathComponent == "orbit.sqlite" }
    return Facts(pid: pid, bundleID: bundle.id, bundlePath: bundle.path, executable: system.executable(pid),
                 openStores: stores.map { Set($0.map(\.path)) }, storeLinks: stores?.map(\.links).max() ?? 0,
                 otherOrbit: orbitRuns(besides: pid, in: system), clipboardManager: maccy || other != nil,
                 managerName: other)
  }

  /// The name of a running app that keeps a clipboard history, macOS's own programs left out. A helper inside the app counts.
  static func otherManager(in system: System) -> String? {
    for path in (system.processes() ?? []).lazy.compactMap(system.executable) where !path.hasPrefix("/System/") {
      for part in path.split(separator: "/").dropLast() where part.hasSuffix(".app") {
        let name = String(part.dropLast(4))
        if isManager(name) { return name }
      }
    }
    return nil
  }

  /// Under /Applications by any spelling: another case, `..`, or the data volume's own path.
  static func isInstalled(_ path: String) -> Bool {
    [path, realPath(path)].contains { candidate in
      var parts = (candidate as NSString).standardizingPath.lowercased().split(separator: "/")
      if parts.starts(with: ["system", "volumes", "data"]) { parts.removeFirst(3) }
      return parts.first == "applications"
    }
  }

  public static func realPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  static func executable(of pid: pid_t) -> String? {
    var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    return length > 0 ? String(decoding: buffer[..<Int(length)], as: UTF8.self) : nil
  }

  /// The files `pid` has open, from the kernel; nil when they can't be listed.
  static func openFiles(of pid: pid_t) -> [OpenFile]? {
    let size = MemoryLayout<proc_fdinfo>.stride
    let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
    guard needed > 0 else { return nil }
    // Room for files opened between the two calls. A full buffer could hide one, so it counts as unread.
    var list = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / size + 64)
    let capacity = Int32(list.count * size)
    let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &list, capacity)
    guard used > 0, used < capacity else { return nil }
    var files: [OpenFile] = []
    for entry in list.prefix(Int(used) / size) where entry.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
      var info = vnode_fdinfowithpath()
      let wanted = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
      // A file closed since the list was read has no path any more.
      guard proc_pidfdinfo(pid, entry.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, wanted) == wanted else { continue }
      let path = withUnsafeBytes(of: &info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
      files.append(OpenFile(path: path, links: Int(info.pvip.vip_vi.vi_stat.vst_nlink)))
    }
    return files
  }

  /// Any other process that is an Orbit, by the kernel's process list or by bundle ID.
  static func orbitRuns(besides pid: pid_t, in system: System) -> Bool {
    if system.runs(realBundleID) { return true }
    guard let pids = system.processes() else { return true }  // unreadable: assume the worst
    return pids.contains { $0 != pid && $0 > 0 && system.executable($0)?.hasSuffix("/Contents/MacOS/Orbit") == true }
  }

  /// AppKit answers for every app's windows by the rules of a real mouse-down: windows that ignore the mouse and
  /// clear parts of a window are passed over (`NSWindow.windowNumber(at:belowWindowWithWindowNumber:)`).
  @MainActor
  static func windowOwner(at point: CGPoint, by look: ScreenLook = ScreenLook()) -> pid_t? {
    guard let height = look.primaryHeight() else { return nil }
    let number = look.frontWindow(flipped(point, primaryHeight: height))
    guard number > 0, let id = CGWindowID(exactly: number), let found = look.info(id), found.count == 1 else { return nil }
    return found[0][kCGWindowOwnerPID as String] as? pid_t
  }

  /// What the look asks of macOS. A test puts its own in their place.
  @MainActor
  struct ScreenLook {
    /// The whole first screen, menu bar and Dock included: points count from its corners.
    var primaryHeight: () -> CGFloat? = { NSScreen.screens.first?.frame.height }
    var frontWindow: (CGPoint) -> Int = { NSWindow.windowNumber(at: $0, belowWindowWithWindowNumber: 0) }
    var info: (CGWindowID) -> [[String: Any]]? = { CGWindowListCopyWindowInfo(.optionIncludingWindow, $0) as? [[String: Any]] }
  }

  @MainActor
  static func document(of window: AXUIElement) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &value) == .success else { return nil }
    return value as? String
  }

  /// Events count from the top left of the first screen, AppKit from its bottom left.
  static func flipped(_ point: CGPoint, primaryHeight: CGFloat) -> CGPoint { CGPoint(x: point.x, y: primaryHeight - point.y) }

  static func processes() -> [pid_t]? {
    var pids = [pid_t](repeating: 0, count: 16_384)
    let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    return count > 0 && count < pids.count ? Array(pids.prefix(Int(count))) : nil
  }
}
