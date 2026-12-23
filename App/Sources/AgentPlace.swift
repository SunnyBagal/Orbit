import Darwin

/// Where an edit or a command would really land. A link in a project can lead anywhere, and an agent asks about the
/// name, not about the place. Claude Code and Codex both use this, when the card comes and again when Allow is pressed.
enum AgentPlace {
  /// What Orbit adds to a card in its own words, and whether Allow may stand there.
  struct Finding: Equatable, Sendable {
    var words: String?
    var isInside = false
  }

  /// `paths` are what an edit changes, or the one folder a command runs in.
  static func look(_ paths: [String], runs: Bool, project: String?) -> Finding {
    let unsure = Finding(words: runs ? "Orbit can’t tell where this really runs." : "Orbit can’t tell which file this really changes.")
    guard let project, let root = real(project), !paths.isEmpty,
          !paths.contains(where: { $0.contains(where: \.isNewline) }) else { return unsure } // a second line would look like a second file
    var outside: [String] = [], linked: [String] = []
    for path in paths.map({ $0.hasPrefix("/") ? $0 : project + "/" + $0 }) {
      guard let place = real(path) else { return unsure }
      guard let part = below(place, root) else { outside.append(place); continue }
      // Named when the card's own path says something else.
      if runs ? !part.isEmpty : part != below(path, project) && place != path { linked.append(part.isEmpty ? "the project’s folder" : part) }
    }
    if !outside.isEmpty { return Finding(words: "\(runs ? "Runs in" : "Really changes") \(list(outside.map(short))), outside the project.") }
    if linked.isEmpty { return Finding(isInside: true) }
    return Finding(words: "\(runs ? "Runs in" : "Really changes") \(list(linked)).", isInside: linked.allSatisfy { AgentText($0).isPlain })
  }

  /// The part below that folder, empty for the folder itself.
  private static func below(_ path: String, _ folder: String) -> String? {
    if path == folder { return "" }
    let start = folder.hasSuffix("/") ? folder : folder + "/"
    return path.hasPrefix(start) ? String(path.dropFirst(start.count)) : nil
  }

  private static func list(_ places: [String]) -> String {
    let shown = places.prefix(3).map { AgentText($0).shown }.joined(separator: ", ")
    return places.count > 3 ? shown + " and \(places.count - 3) more" : shown
  }

  private static func short(_ path: String) -> String {
    guard let user = getpwuid(getuid()), let home = user.pointee.pw_dir.map({ String(cString: $0) }), let part = below(path, home) else { return path }
    return part.isEmpty ? "~" : "~/" + part
  }

  // MARK: Links

  /// The path without a single link in it, spelled as the disk has it. What doesn't exist yet stays as it is named.
  /// Nil when that can't be told: a folder without rights, a circle of links, `..` in the path, or a disk that could
  /// keep Orbit waiting. It reads names only and opens nothing.
  static func real(_ path: String) -> String? {
    guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
    func parts(_ path: String) -> [Substring] { path.split(separator: "/").filter { $0 != "." }.reversed() }
    let far = farAway()
    var left = parts(path), found = "", rest = "", links = 0
    guard !left.contains("..") else { return nil }
    while let part = left.popLast() {
      if !rest.isEmpty {
        guard part != ".." else { return nil }
        rest += "/" + part
        continue
      }
      if part == ".." { found = String(found[..<(found.lastIndex(of: "/") ?? found.startIndex)]); continue }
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
        if target.hasPrefix("/") { found = "" }
        left += parts(target)
      } else {
        found = next
      }
    }
    guard let whole = realpath(found.isEmpty ? "/" : found, nil) else { return nil }
    defer { free(whole) }
    let start = String(cString: whole)
    return rest.isEmpty ? start : (start == "/" ? "" : start) + rest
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
