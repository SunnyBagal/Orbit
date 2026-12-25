import Darwin

/// Where an edit or a command would really land. A link in a project can lead anywhere, and an agent asks about the
/// name, not about the place. Claude Code and Codex both use this, when the card comes and again when Allow is pressed.
/// Paths are taken apart and compared as bytes, as the system does. To Swift a slash and a sign that joins it are one
/// character, which is no slash.
enum AgentPlace {
  /// What Orbit adds to a card in its own words, and whether Allow may stand there.
  struct Finding: Equatable, Sendable {
    var words: String?
    var isInside = false
    var project: Folder?

    /// This one, unless the project's folder was another one when the request came. Then what stood on the card counted
    /// for that one, and a yes may not go to this.
    func since(_ old: Folder?) -> Finding {
      isInside && project != old ? Finding(words: "The project’s folder is another one since this request came.", project: project) : self
    }
  }

  /// A folder itself, whatever its name leads to now.
  struct Folder: Equatable, Sendable { let disk: dev_t, number: ino_t }

  /// `paths` are what an edit changes, or the one folder a command runs in.
  static func look(_ paths: [String], runs: Bool, project: String?) -> Finding {
    let unsure = Finding(words: runs ? "Soltro can’t tell where this really runs." : "Soltro can’t tell which file this really changes.")
    guard let project, let root = find(project), !paths.isEmpty,
          !paths.contains(where: { $0.contains(where: \.isNewline) }) else { return unsure } // a second line would look like a second file
    var outside: [String] = [], mounted: [String] = [], linked: [String] = []
    for path in paths.map({ $0.utf8.first == slash ? $0 : project + "/" + $0 }) {
      guard let place = find(path) else { return unsure }
      guard let part = below(place.path, root.path) else { outside.append(place.path); continue }
      if place.folder.disk != root.folder.disk { mounted.append(part); continue }
      // Named when the card's own path says something else.
      let isSame = below(path, project).map { part.utf8.elementsEqual($0.utf8) } == true || place.path.utf8.elementsEqual(path.utf8)
      if runs ? !part.isEmpty : !isSame { linked.append(part) }
    }
    let verb = runs ? "Runs in" : "Really changes"
    if !outside.isEmpty { return Finding(words: "\(verb) \(list(outside.map(short))), outside the project.", project: root.folder) }
    if !mounted.isEmpty { return Finding(words: "\(verb) \(list(mounted)), on another disk that is mounted inside the project.", project: root.folder) }
    if linked.isEmpty { return Finding(isInside: true, project: root.folder) }
    return Finding(words: "\(verb) \(list(linked)).", isInside: linked.allSatisfy { $0.isEmpty || AgentText(name: $0).isPlain }, project: root.folder)
  }

  /// The folder a project's name leads to now.
  static func folder(_ project: String?) -> Folder? { project.flatMap(find)?.folder }

  private static let slash = UInt8(ascii: "/")

  /// The part below that folder, empty for the folder itself.
  static func below(_ path: String, _ folder: String) -> String? {
    if path.utf8.elementsEqual(folder.utf8) { return "" }
    let start = folder.utf8.last == slash ? folder : folder + "/"
    return path.utf8.starts(with: start.utf8) ? String(decoding: path.utf8.dropFirst(start.utf8.count), as: UTF8.self) : nil
  }

  private static func list(_ places: [String]) -> String {
    let shown = places.prefix(3).map { $0.isEmpty ? "the project’s folder" : AgentText(name: $0).shown }.joined(separator: ", ")
    return places.count > 3 ? shown + " and \(places.count - 3) more" : shown
  }

  static func short(_ path: String) -> String {
    guard let user = getpwuid(getuid()), let home = user.pointee.pw_dir.map({ String(cString: $0) }), let part = below(path, home) else { return path }
    return part.isEmpty ? "~" : "~/" + part
  }

  // MARK: Links

  /// The path without a single link in it, spelled as the disk has it. What doesn't exist yet stays as it is named.
  /// Nil when that can't be told: a folder without rights, a circle of links, `..` in the path, or a disk that could
  /// keep Orbit waiting. It reads names only and opens nothing. `folder` is the last part on the way that exists.
  private static func find(_ path: String) -> (path: String, folder: Folder)? {
    guard path.utf8.first == slash, !path.utf8.contains(0) else { return nil }
    func parts(_ path: String) -> [String] { path.utf8.split(separator: slash).map { String(decoding: $0, as: UTF8.self) }.filter { $0 != "." }.reversed() }
    let far = farAway()
    var left = parts(path), found = "", rest = "", links = 0
    guard !left.contains("..") else { return nil }
    while let part = left.popLast() {
      if !rest.isEmpty {
        guard part != ".." else { return nil }
        rest += "/" + part
        continue
      }
      if part == ".." { found = String(decoding: found.utf8[..<(found.utf8.lastIndex(of: slash) ?? found.startIndex)], as: UTF8.self); continue }
      let next = found + "/" + part
      guard !far.contains(where: { below(next, $0) != nil }) else { return nil }
      var info = stat()
      if lstat(next, &info) != 0 {
        guard errno == ENOENT else { return nil }
        rest = "/" + part
      } else if info.st_mode & S_IFMT == S_IFLNK {
        links += 1
        var room = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlink(next, &room, Int(PATH_MAX))
        guard links <= 32, count > 0, let target = String(validating: room.prefix(count).map(UInt8.init(bitPattern:)), as: UTF8.self) else { return nil }
        if target.utf8.first == slash { found = "" }
        left += parts(target)
      } else {
        found = next
      }
    }
    guard let whole = realpath(found.isEmpty ? "/" : found, nil) else { return nil }
    defer { free(whole) }
    var info = stat()
    guard lstat(whole, &info) == 0 else { return nil }
    let start = String(cString: whole)
    return (rest.isEmpty ? start : (start == "/" ? "" : start) + rest, Folder(disk: info.st_dev, number: info.st_ino))
  }

  /// The disks that aren't in this Mac. One that has gone would hold whoever asks it for a name.
  private static func farAway() -> [String] {
    let count = getfsstat(nil, 0, MNT_NOWAIT)
    guard count > 0 else { return ["/"] }
    var disks: [statfs] = Array(repeating: .init(), count: Int(count) + 4)
    let size = Int32(disks.count * MemoryLayout<statfs>.stride)
    let got = getfsstat(&disks, size, MNT_NOWAIT)
    guard got > 0 else { return ["/"] }
    return disks.prefix(Int(got)).filter { $0.f_flags & UInt32(MNT_LOCAL) == 0 }.map { disk in
      withUnsafeBytes(of: disk.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
  }
}
