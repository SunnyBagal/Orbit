import Foundation

/// The one file that lets a browser start the helper. Turning a browser on writes it, turning it off deletes
/// it, and a file that isn't exactly ours is never changed. Show `file` and `contents` before `turnOn`.
struct ChatRegistration {
  enum State: Equatable {
    case noBrowser, off, on
    /// Another copy of the app, another program or a hand edit. The person has to sort it out.
    case notOurs
  }
  enum Failure: Error { case noBrowser, notOurs, unsafeFolder, noHelper }

  let browser: ChatBrowser
  /// The helper inside the app.
  let helper: URL
  private let support: URL

  init(_ browser: ChatBrowser, helper: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
    self.browser = browser
    self.helper = helper
    support = home.appendingPathComponent("Library/Application Support")
  }

  /// The browser's own data folder, and where it looks for helpers. Brave looks in Chrome's folder.
  private var places: (data: String, helpers: String) {
    switch browser {
    case .ardia: ("com.ardia.browser/Chromium", "com.ardia.browser/Chromium/NativeMessagingHosts")
    case .brave: ("BraveSoftware/Brave-Browser", "Google/Chrome/NativeMessagingHosts")
    }
  }

  var file: URL { support.appendingPathComponent(places.helpers).appendingPathComponent(ChatChannel.name + ".json") }

  private struct Manifest: Codable, Equatable {
    let name, description, path, type: String
    let allowed_origins: [String]
  }

  // If these values ever change, a file with the old ones must still count as ours.
  private var manifest: Manifest {
    Manifest(name: ChatChannel.name, description: "Shows which AI chat sites are open", path: helper.path,
             type: "stdio", allowed_origins: [ChatChannel.origin])
  }

  var contents: Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return ((try? encoder.encode(manifest)) ?? Data()) + Data("\n".utf8)
  }

  var state: State {
    var info = stat()
    if lstat(file.path, &info) == 0 { return ownFile() == nil ? .notOurs : .on }
    guard errno == ENOENT || errno == ENOTDIR else { return .notOurs }
    return lstat(support.appendingPathComponent(places.data).path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
      ? .off : .noBrowser
  }

  func turnOn() throws {
    switch state {
    case .on: return
    case .noBrowser: throw Failure.noBrowser
    case .notOurs: throw Failure.notOurs
    case .off: break
    }
    guard helper.path.hasPrefix("/"), access(helper.path, X_OK) == 0 else { throw Failure.noHelper }
    var folder = support
    for part in places.helpers.split(separator: "/") {
      folder.appendPathComponent(String(part))
      guard mkdir(folder.path, 0o700) == 0 || errno == EEXIST, isOwnFolder(folder) else { throw Failure.unsafeFolder }
    }
    // Written whole under another name first. The rename refuses to replace a file that has appeared meanwhile.
    let draft = folder.appendingPathComponent(".\(ChatChannel.name).\(UUID().uuidString)")
    try contents.write(to: draft, options: .withoutOverwriting)
    guard chmod(draft.path, 0o600) == 0, renamex_np(draft.path, file.path, UInt32(RENAME_EXCL)) == 0 else {
      let taken = errno == EEXIST
      unlink(draft.path)
      throw taken ? Failure.notOurs : Failure.unsafeFolder
    }
  }

  /// Deletes the one file. The folder stays, because other programs use it too.
  func turnOff() throws {
    var info = stat()
    if lstat(file.path, &info) != 0, errno == ENOENT || errno == ENOTDIR { return }
    guard let own = ownFile(), lstat(file.path, &info) == 0, info.st_ino == own else { throw Failure.notOurs }
    guard unlink(file.path) == 0 else { throw Failure.unsafeFolder }
  }

  /// The file's number if it is a plain file of this person's that says exactly what we would write.
  private func ownFile() -> ino_t? {
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
          info.st_size == contents.count, (try? handle.read(upToCount: contents.count + 1)) == contents else { return nil }
    return info.st_ino
  }

  private func isOwnFolder(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0 && info.st_uid == getuid()
      && info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o022 == 0
  }
}
