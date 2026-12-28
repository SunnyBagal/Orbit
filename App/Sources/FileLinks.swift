import ClipCore
import Darwin
import Foundation

/// File clips hold links to files, not the files. Before a link is written to the pasteboard,
/// this finds out whether its file still exists.
enum FileLinkStatus: Equatable, Sendable {
  case present
  /// Moved out of reach or deleted.
  case missing
  /// Can't tell: its disk isn't connected, or doesn't answer in time.
  case unavailable
}

/// Checks file links off the main thread, with a deadline, without mounting anything.
struct FileLinkChecker: Sendable {
  /// Only probes pass their own `status`, to stand in for a disk that doesn't answer.
  var status: @Sendable (Data) -> FileLinkStatus = FileLinkChecker.status(of:)
  var deadline: TimeInterval = 1

  /// Calls back on the main thread, once. Each disk is checked on its own thread, so one that
  /// hangs doesn't hide the answers from the others. Links with no answer in time are unavailable.
  @MainActor
  func check(_ links: Set<Data>, completion: @escaping @MainActor ([Data: FileLinkStatus]) -> Void) {
    let answers = Answers()
    let group = DispatchGroup()
    for disk in Dictionary(grouping: links, by: Self.disk(of:)).values {
      DispatchQueue.global(qos: .userInitiated).async(group: group) { [status] in
        for link in disk where !answers.isClosed { answers.set(status(link), for: link) }
      }
    }
    let finish: @MainActor () -> Void = {
      guard let found = answers.close() else { return }
      completion(Dictionary(uniqueKeysWithValues: links.map { ($0, found[$0] ?? .unavailable) }))
    }
    group.notify(queue: .main) { MainActor.assumeIsolated(finish) }
    DispatchQueue.main.asyncAfter(deadline: .now() + deadline) { MainActor.assumeIsolated(finish) }
  }

  private final class Answers: @unchecked Sendable {
    private let lock = NSLock()
    private var found: [Data: FileLinkStatus] = [:]
    private var closed = false
    var isClosed: Bool { lock.withLock { closed } }
    func set(_ status: FileLinkStatus, for link: Data) { lock.withLock { found[link] = status } }
    /// The answers so far, the first time only.
    func close() -> [Data: FileLinkStatus]? {
      lock.withLock {
        guard !closed else { return nil }
        closed = true
        return found
      }
    }
  }

  static func isFileLink(_ data: Data) -> Bool {
    String(decoding: data.prefix(5), as: UTF8.self).lowercased() == "file:"
  }

  /// `/Volumes/<name>` for other disks, else the startup disk. Text only, so it never waits.
  private static func disk(of link: Data) -> String {
    let parts = String(decoding: link, as: UTF8.self).split(separator: "/", omittingEmptySubsequences: true)
    guard let index = parts.firstIndex(of: "Volumes"), index <= 2, parts.indices.contains(index + 1) else { return "/" }
    return String(parts[index + 1])
  }

  /// May wait for the disk: never call it on the main thread. Reading the path follows Finder's
  /// file-reference links, so a file that was moved on the same disk still counts as present.
  static func status(of link: Data) -> FileLinkStatus {
    guard let url = URL(dataRepresentation: link, relativeTo: nil), url.isFileURL else { return .missing }
    let path = url.path
    guard !isAutomountPoint(path) else { return .unavailable }
    var info = stat()
    // The link itself: an alias to something that is gone is still a file the user can paste.
    if lstat(path, &info) == 0 { return .present }
    switch errno {
    case ENOENT, ENOTDIR:
      let parts = path.split(separator: "/")
      if parts.count > 1, parts[0] == "Volumes", lstat("/Volumes/\(parts[1])", &info) != 0 { return .unavailable }
      return .missing
    // It exists, or can't be ruled out, and the receiving app may well be allowed to read it.
    case EACCES, EPERM: return .present
    default: return .unavailable
    }
  }

  /// True if looking at `path` would make macOS mount a network folder. Reads the kernel's list
  /// of mounts, which touches no disk.
  private static func isAutomountPoint(_ path: String) -> Bool {
    var mounts: UnsafeMutablePointer<statfs>?
    let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
    guard count > 0, let mounts else { return false }
    defer { free(mounts) }
    var deepest = (length: 0, isTrigger: false)
    for index in 0..<Int(count) {
      var point = string(mounts[index].f_mntonname)
      // The startup disk's data is mounted aside and appears at the root.
      let data = "/System/Volumes/Data/"
      if point.hasPrefix(data), !path.hasPrefix(data) { point = "/" + point.dropFirst(data.count) }
      guard point == "/" || path == point || path.hasPrefix(point + "/"), point.utf8.count >= deepest.length else { continue }
      deepest = (point.utf8.count, string(mounts[index].f_fstypename) == "autofs")
    }
    return deepest.isTrigger
  }

  private static func string<T>(_ tuple: T) -> String {
    withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
  }
}

/// What is left of a write plan once the links to files that aren't there are taken out.
struct FileLinkFilter {
  /// Nil when nothing worth writing is left.
  let plan: WritePlan?
  /// What to tell the user; nil when they lose nothing they would notice.
  let notice: PasteNotice?

  /// Types that may hold a `file:` link. The legacy list of paths has no single link to check.
  private static let linkTypes = [PasteboardTypes.fileURL, "public.url"]
  private static let legacyPathList = "NSFilenamesPboardType"
  private static let markers: Set<String> = [PasteboardTypes.orbitItemID, PasteboardTypes.source]

  static func links(in plan: WritePlan) -> Set<Data> {
    Set(plan.items.flatMap { item in linkTypes.compactMap { link(item, $0) } })
  }

  private static func link(_ item: [String: WritePlan.Value], _ type: String) -> Data? {
    guard case .data(let data)? = item[type], FileLinkChecker.isFileLink(data) else { return nil }
    return data
  }

  init(_ plan: WritePlan, statuses: [Data: FileLinkStatus], mode: WriteMode, pastes: Bool) {
    func isGone(_ link: Data) -> Bool { statuses[link].map { $0 != .present } ?? false }
    guard statuses.values.contains(where: { $0 != .present }) else {
      self.plan = plan
      notice = nil
      return
    }
    var items: [[String: WritePlan.Value]] = []
    for var item in plan.items {
      for type in Self.linkTypes { if let link = Self.link(item, type), isGone(link) { item[type] = nil } }
      item[Self.legacyPathList] = nil
      if !Set(item.keys).isSubset(of: Self.markers) { items.append(item) }
    }
    // The plan marks its first item as Orbit's own; that item may be gone.
    for marker in Self.markers where !items.isEmpty { items[0][marker] = plan.items[0][marker] }

    // The files the user sees in the clip: one per file URL.
    let fileLinks = plan.items.compactMap { Self.link($0, PasteboardTypes.fileURL) }
    let files = fileLinks.isEmpty ? Array(statuses.keys) : fileLinks
    let gone = files.filter(isGone)
    let types = Set(items.flatMap(\.keys))
    let hasLinks = items.contains { item in Self.linkTypes.contains { Self.link(item, $0) != nil } }
    let hasRichContent = !types.isDisjoint(with: [
      PasteboardTypes.png, PasteboardTypes.jpeg, PasteboardTypes.heic, PasteboardTypes.gif, PasteboardTypes.tiff,
      PasteboardTypes.rtf, PasteboardTypes.html,
    ])
    // An image or formatted text that came with a link is the clip itself, so it is still written,
    // and losing the link needs no notice. Plain text beside a file is only its name: it is
    // written when the user asked for plain text.
    let keepsText = mode == .plainText && types.contains(PasteboardTypes.plainText)
    let unavailable = gone.contains { statuses[$0] == .unavailable }
    if hasLinks || hasRichContent || keepsText {
      self.plan = WritePlan(items: items, itemID: plan.itemID)
      notice = hasRichContent && !hasLinks ? nil
        : .someFiles(gone: gone.count, of: files.count, unavailable: unavailable, textOnly: !hasLinks, pasted: pastes)
    } else {
      self.plan = nil
      notice = .noFiles(files.count, unavailable: unavailable)
    }
  }
}

/// A short message about a paste or copy: what happened, then what it means.
struct PasteNotice: Equatable {
  var title: String
  var detail: String

  /// Writing now would lose what the person copied last.
  static let notSavedYet = PasteNotice(title: "Not yet. Try again.", detail: "Soltro hasn’t saved your last copy.")

  static let tooMuchFormatting = PasteNotice(title: "Too much formatted text.", detail: "Paste it with its formatting instead.")

  static func noFiles(_ count: Int, unavailable: Bool) -> PasteNotice {
    let subject = count == 1 ? "File" : "\(count) files"
    if unavailable {
      return PasteNotice(title: "\(subject) not available.", detail: "Check that \(count == 1 ? "its" : "their") disk is connected.")
    }
    return PasteNotice(title: "\(subject) not found.", detail: count == 1 ? "It was moved or deleted." : "They were moved or deleted.")
  }

  static func someFiles(gone: Int, of count: Int, unavailable: Bool, textOnly: Bool, pasted: Bool) -> PasteNotice {
    let subject = count == 1 ? "File" : gone == count ? "\(count) files" : "\(gone) of \(count) files"
    return PasteNotice(title: "\(subject) not \(unavailable ? "available" : "found").",
                       detail: "\(pasted ? "Pasted" : "Copied") \(textOnly ? "only the text." : "the rest.")")
  }
}
