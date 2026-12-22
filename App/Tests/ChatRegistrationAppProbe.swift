import Foundation

/// Turning a browser on and off, in a made-up home folder. No real browser folder is read or written.
@main enum ChatRegistrationAppProbe {
  @MainActor static var failures = 0

  @MainActor static func check(_ ok: Bool, _ name: String) {
    print(ok ? "ok" : "FAILED", name)
    fflush(stdout)
    if !ok { failures += 1 }
  }

  static func fails(_ failure: ChatRegistration.Failure, _ work: () throws -> Void) -> Bool {
    do { try work(); return false } catch { return error as? ChatRegistration.Failure == failure }
  }

  @MainActor static func main() throws {
    try requireOrbitGuard()
    let files = FileManager.default
    let base = files.temporaryDirectory.appendingPathComponent("homes-\(UUID().uuidString)")
    // This program itself: the probe's sandbox lets nothing else count as runnable.
    guard let helper = Bundle.main.executableURL else { exit(1) }
    try files.createDirectory(at: base, withIntermediateDirectories: true)

    func home(_ name: String, _ folders: String...) throws -> URL {
      let home = base.appendingPathComponent(name)
      for folder in ["", "com.ardia.browser/Chromium", "BraveSoftware/Brave-Browser"] + folders {
        try files.createDirectory(at: home.appendingPathComponent("Library/Application Support/" + folder),
                                  withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      }
      return home
    }
    func everything(_ url: URL) -> Set<String> { Set((files.enumerator(atPath: url.path)?.allObjects as? [String]) ?? []) }

    for (browser, place) in [(ChatBrowser.ardia, "com.ardia.browser/Chromium"), (.brave, "Google/Chrome")] {
      let home = try home(browser.rawValue), one = ChatRegistration(browser, helper: helper, home: home)
      let before = everything(home)
      check(one.state == .off, "\(browser) is off")
      check(one.file.path == home.path + "/Library/Application Support/\(place)/NativeMessagingHosts/com.sunnybagal.orbit.chats.json", "\(browser) file")
      check(everything(home) == before, "\(browser) looking writes nothing")
      let shown = one.contents
      try one.turnOn()
      check(one.state == .on && files.contents(atPath: one.file.path) == shown, "\(browser) writes exactly what was shown")
      let json = try JSONSerialization.jsonObject(with: shown) as? [String: Any]
      check(json?.count == 5 && json?["name"] as? String == "com.sunnybagal.orbit.chats" && json?["type"] as? String == "stdio"
            && json?["path"] as? String == helper.path
            && json?["allowed_origins"] as? [String] == ["chrome-extension://knpoejacbomhehgdoejkffgljdofniak/"], "\(browser) contents")
      var info = stat()
      check(lstat(one.file.path, &info) == 0 && info.st_mode & 0o777 == 0o600, "\(browser) private file")
      check(everything(home).subtracting(before).filter { $0.hasPrefix("Library/Application Support/\(place)/NativeMessagingHosts/") }.count == 1, "\(browser) one file, no draft left")
      try one.turnOn()
      check(one.state == .on, "\(browser) on twice")

      let folder = one.file.deletingLastPathComponent()
      try Data("theirs".utf8).write(to: folder.appendingPathComponent("com.example.other.json"))
      try one.turnOff()
      let left = try files.contentsOfDirectory(atPath: folder.path)
      check(one.state == .off && left == ["com.example.other.json"], "\(browser) removes only ours")
      try one.turnOff()
      check(one.state == .off, "\(browser) off twice")
    }

    // Files that aren't ours stay as they are, whichever button is pressed.
    let shared = try home("foreign"), one = ChatRegistration(.brave, helper: helper, home: shared)
    let moved = ChatRegistration(.brave, helper: base.appendingPathComponent("Other.app/chats-helper"), home: shared)
    let folder = one.file.deletingLastPathComponent()
    try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    for (name, data) in [("another program's", Data("{}".utf8)), ("empty", Data()), ("another copy's", moved.contents), ("edited", one.contents + Data(" ".utf8))] {
      try data.write(to: one.file)
      check(one.state == .notOurs && fails(.notOurs, one.turnOn) && fails(.notOurs, one.turnOff)
            && files.contents(atPath: one.file.path) == data, "leaves an \(name) file")
    }
    let real = base.appendingPathComponent("real.json")
    try one.contents.write(to: real)
    try files.moveItem(at: one.file, to: base.appendingPathComponent("aside.json"))
    symlink(real.path, one.file.path)
    check(one.state == .notOurs && fails(.notOurs, one.turnOn) && fails(.notOurs, one.turnOff) && files.fileExists(atPath: real.path), "leaves a link")
    try files.moveItem(at: one.file, to: base.appendingPathComponent("link.json"))
    mkfifo(one.file.path, 0o600)
    check(one.state == .notOurs && fails(.notOurs, one.turnOff), "leaves a pipe, without hanging")

    // Folders.
    let bare = base.appendingPathComponent("bare")
    try files.createDirectory(at: bare, withIntermediateDirectories: true)
    let none = ChatRegistration(.ardia, helper: helper, home: bare)
    check(none.state == .noBrowser && fails(.noBrowser, none.turnOn) && everything(bare).isEmpty, "no browser, nothing written")
    let elsewhere = base.appendingPathComponent("elsewhere")
    try files.createDirectory(at: elsewhere, withIntermediateDirectories: true)
    let linked = try home("linked"), through = ChatRegistration(.ardia, helper: helper, home: linked)
    symlink(elsewhere.path, through.file.deletingLastPathComponent().path)
    check(fails(.unsafeFolder, through.turnOn) && everything(elsewhere).isEmpty, "not through a linked folder")
    let wide = try home("wide", "com.ardia.browser/Chromium/NativeMessagingHosts"), loose = ChatRegistration(.ardia, helper: helper, home: wide)
    chmod(loose.file.deletingLastPathComponent().path, 0o777)
    check(fails(.unsafeFolder, loose.turnOn) && loose.state == .off, "not in a folder others can write to")
    let missing = ChatRegistration(.ardia, helper: base.appendingPathComponent("no-such-helper"), home: try home("missing"))
    check(fails(.noHelper, missing.turnOn) && missing.state == .off, "not without a helper")

    guard failures == 0 else { print("\(failures) checks failed"); exit(1) }
    print("Chat registration: every check passed.")
  }
}
