import Darwin
import Foundation

/// Exports saved clipboard items to disk:
/// - Text items go to `0600` owner-only `.txt` files inside a `0700`, Spotlight-excluded,
///   Time-Machine-excluded folder (or any path explicitly picked by the user).
/// - Image items go to `0600` owner-only, original-format files in the user's chosen directory
///   (defaulting to macOS's `com.apple.screencapture` location or `~/Desktop`), whose own
///   permissions, Spotlight indexing and backups Orbit leaves alone.
///
/// Privacy: never logs exported text or filenames derived from clipboard content.
public enum ClipboardExporter {
  public enum ExportError: Error, Equatable {
    case notAnImage
    case invalidDestination
    case writeFailed(Int32)
  }

  /// Subdirectory owned by Orbit when locking down a user-chosen export parent folder
  /// so Orbit never changes permissions, Spotlight indexing, or Time Machine backup on
  /// folders like `~/Documents` or `~/Desktop`.
  public static let secureSubdirectoryName = "Orbit Secure Texts"

  /// Resolves the Orbit-owned secure folder inside `chosenDirectory` without double-nesting
  /// when `chosenDirectory` is already named `Orbit Secure Texts`.
  public static func ownedSecureDirectory(for chosenDirectory: URL) -> URL {
    let standardized = chosenDirectory.standardizedFileURL
    if standardized.lastPathComponent == secureSubdirectoryName {
      return standardized
    }
    return standardized.appendingPathComponent(secureSubdirectoryName, isDirectory: true)
  }

  /// Default private folder for one-click secure `.txt` exports.
  public static func defaultSecureTextDirectory(
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
  ) -> URL {
    homeDirectory
      .appendingPathComponent("Documents", isDirectory: true)
      .appendingPathComponent(secureSubdirectoryName, isDirectory: true)
  }

  /// Resolves macOS's configured screenshot folder (`com.apple.screencapture location`),
  /// falling back to `~/Desktop` if unset or unavailable.
  public static func defaultImageDirectory(
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
    screencaptureLocation: String? = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location")
  ) -> URL {
    if let raw = screencaptureLocation?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
      let expanded: String
      if raw == "~" {
        expanded = homeDirectory.path
      } else if raw.hasPrefix("~/") {
        expanded = homeDirectory.appendingPathComponent(String(raw.dropFirst(2))).path
      } else {
        expanded = raw
      }
      var isDirectory: ObjCBool = false
      if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory), isDirectory.boolValue {
        return URL(fileURLWithPath: expanded, isDirectory: true)
      }
    }
    return homeDirectory.appendingPathComponent("Desktop", isDirectory: true)
  }

  /// Ensures `directory` exists with owner-only `0700` permissions, a `.metadata_never_index`
  /// marker (`0600`) to opt out of Spotlight indexing, and Time Machine backup exclusion.
  ///
  /// The folder itself must be a real directory owned by the current user: a symlink or a
  /// folder owned by someone else is refused, so Orbit never re-permissions or writes
  /// clipboard text through a link it doesn't own. Permissions and the marker are set
  /// through a no-follow descriptor, so the checked folder is the one that gets changed.
  public static func prepareSecureTextDirectory(_ directory: URL) throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard dirFD >= 0 else {
      throw errno == ELOOP || errno == ENOTDIR ? ExportError.invalidDestination : ExportError.writeFailed(errno)
    }
    defer { _ = close(dirFD) }
    var info = stat()
    guard fstat(dirFD, &info) == 0 else { throw ExportError.writeFailed(errno) }
    guard info.st_uid == getuid() else { throw ExportError.invalidDestination }
    guard fchmod(dirFD, 0o700) == 0 else { throw ExportError.writeFailed(errno) }

    let markerFD = openat(dirFD, ".metadata_never_index", O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard markerFD >= 0 else { throw ExportError.writeFailed(errno) }
    let markerChmod = fchmod(markerFD, 0o600)
    _ = close(markerFD)
    guard markerChmod == 0 else { throw ExportError.writeFailed(errno) }

    var mutableDir = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try mutableDir.setResourceValues(values)
  }

  /// Writes `text` atomically to `destinationURL` with strict `0600` owner-only permissions.
  @discardableResult
  public static func exportSecureText(_ text: String, to destinationURL: URL) throws -> URL {
    let data = Data(text.utf8)
    try writeAtomically(data, to: destinationURL, permissions: 0o600)
    return destinationURL
  }

  /// Writes `text` into an Orbit-owned secure folder inside `directory` using a
  /// collision-free timestamped `.txt` filename. Never modifies permissions, Spotlight
  /// indexing, or Time Machine settings on a parent folder chosen by the user.
  @discardableResult
  public static func exportSecureText(
    _ text: String,
    into directory: URL,
    itemDate: Date = Date(),
    prefix: String = "Soltro-Clip"
  ) throws -> URL {
    let secureDir = ownedSecureDirectory(for: directory)
    try prepareSecureTextDirectory(secureDir)
    let stem = "\(sanitizePrefix(prefix))-\(filenameTimestamp(for: itemDate))"
    return try writeNewFile(Data(text.utf8), in: secureDir, stem: stem, extension: "txt", permissions: 0o600)
  }

  /// Bulk-exports a list of items into one `0600` owner-only `.txt` document inside
  /// an Orbit-owned secure folder within `directory`.
  @discardableResult
  public static func exportSecureTextBundle(
    _ entries: [(summary: ItemSummary, text: String)],
    into directory: URL,
    label: String,
    now: Date = Date()
  ) throws -> URL {
    let secureDir = ownedSecureDirectory(for: directory)
    try prepareSecureTextDirectory(secureDir)
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]

    var sections: [String] = []
    sections.reserveCapacity(entries.count)
    for entry in entries {
      let timestamp = formatter.string(from: entry.summary.lastCopiedAt)
      let app = entry.summary.sourceApp ?? "Unknown"
      sections.append("[\(timestamp)] (\(app))\n\(entry.text)")
    }
    let body = sections.joined(separator: "\n\n---\n\n") + (sections.isEmpty ? "" : "\n")
    let stem = "Soltro-\(sanitizePrefix(label))-\(filenameTimestamp(for: now))"
    return try writeNewFile(Data(body.utf8), in: secureDir, stem: stem, extension: "txt", permissions: 0o600)
  }

  /// Writes an exported image atomically to `destinationURL` with `0600` owner-only permissions.
  @discardableResult
  public static func exportImage(_ image: ExportableImage, to destinationURL: URL) throws -> URL {
    try writeAtomically(image.data, to: destinationURL, permissions: 0o600)
    return destinationURL
  }

  /// The name of a dragged picture's file: "Orbit", date and time, and nothing of the clip.
  public static func dragFileName(for type: String, copied: Date) -> String {
    "Soltro \(filenameTimestamp(for: copied)).\(ClipStore.fileExtension(forImageType: type))"
  }

  /// Writes a dragged picture where the app it was dropped on wants it, `0600`. There is no temporary file
  /// beside it, which a kill would leave behind, and a file that is already there stays as it is.
  public static func writeDropped(_ image: ExportableImage, to url: URL) throws {
    try createFile(image.data, at: url, permissions: 0o600)
  }

  /// Writes a `0600` owner-only image into `directory` with a collision-free timestamped filename.
  @discardableResult
  public static func exportImage(
    _ image: ExportableImage,
    into directory: URL,
    itemDate: Date = Date()
  ) throws -> URL {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let stem = "Soltro Image \(filenameTimestamp(for: itemDate))"
    return try writeNewFile(image.data, in: directory, stem: stem, extension: image.fileExtension, permissions: 0o600)
  }

  /// Candidate names for an auto-named export: `<stem>.<ext>`, `<stem>-2.<ext>`, ...
  static func candidateFileURL(in directory: URL, stem: String, extension ext: String, attempt: Int) -> URL {
    directory.appendingPathComponent(attempt <= 1 ? "\(stem).\(ext)" : "\(stem)-\(attempt).\(ext)")
  }

  private static let maxNameAttempts = 10_000

  // `en_US_POSIX` fixed-format formatter; DateFormatter is thread-safe on macOS 10.9+.
  private static let timestampFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd-HHmmss"
    return formatter
  }()

  private static func filenameTimestamp(for date: Date) -> String {
    timestampFormatter.string(from: date)
  }

  private static func sanitizePrefix(_ raw: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
    // Letter by letter: the joiners inside a Persian or Hindi letter belong to it.
    let mapped = raw.map { $0.unicodeScalars.first.map(allowed.contains) == true ? $0 : "-" }
    let collapsed = String(mapped)
      .split(separator: "-", omittingEmptySubsequences: true)
      .joined(separator: "-")
    return collapsed.isEmpty ? "Soltro" : String(collapsed.prefix(40))
  }

  /// Writes `data` to a fresh, auto-named file in `directory` and never replaces an existing
  /// file: the rename is exclusive (`RENAME_EXCL`), so a file that appears between choosing a
  /// name and publishing it makes Orbit pick the next name instead of overwriting it. A disk that
  /// can't rename like that (exFAT, some servers) gets the data written straight into a file that
  /// Orbit creates with `O_EXCL`, which can't replace anything either.
  private static func writeNewFile(
    _ data: Data, in directory: URL, stem: String, extension ext: String, permissions: mode_t
  ) throws -> URL {
    let unfinished = try writeTemporaryFile(data, in: directory, permissions: permissions), tempURL = unfinished.file
    defer { unfinished.end() }
    var committed = false
    defer { if !committed { _ = unlink(tempURL.path) } }
    var renames = true
    for attempt in 1...maxNameAttempts {
      let candidate = candidateFileURL(in: directory, stem: stem, extension: ext, attempt: attempt)
      if renames {
        if renamex_np(tempURL.path, candidate.path, UInt32(RENAME_EXCL)) == 0 {
          committed = true
          return candidate
        }
        if errno == EEXIST { continue }
        guard errno == ENOTSUP else { throw ExportError.writeFailed(errno) }
        renames = false
        _ = unlink(tempURL.path) // makes room on a nearly full disk
      }
      do {
        try createFile(data, at: candidate, permissions: permissions)
        return candidate
      } catch ExportError.writeFailed(EEXIST) { continue }
    }
    throw ExportError.writeFailed(EEXIST)
  }

  /// Writes `data` atomically to a path the user picked in a save panel (which already
  /// confirmed any replacement), so here an existing file is replaced.
  private static func writeAtomically(_ data: Data, to destinationURL: URL, permissions: mode_t) throws {
    let parent = destinationURL.deletingLastPathComponent()
    guard !parent.path.isEmpty else { throw ExportError.invalidDestination }
    let unfinished = try writeTemporaryFile(data, in: parent, permissions: permissions), tempURL = unfinished.file
    defer { unfinished.end() }
    var committed = false
    defer { if !committed { _ = unlink(tempURL.path) } }
    if rename(tempURL.path, destinationURL.path) != 0 {
      throw ExportError.writeFailed(errno)
    }
    committed = true
  }

  private static func writeTemporaryFile(_ data: Data, in directory: URL, permissions: mode_t) throws -> UnfinishedExport {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let unfinished = UnfinishedExport(.export, in: directory)
    do { try createFile(data, at: unfinished.file, permissions: permissions) } catch { unfinished.end(); throw error }
    return unfinished
  }

  /// Creates a file with `O_EXCL` (never follows or reuses an existing path), writes all of `data`, and
  /// sets `permissions` before anything can read it. A file that fails halfway is removed.
  private static func createFile(_ data: Data, at url: URL, permissions: mode_t) throws {
    let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, permissions)
    guard fd >= 0 else { throw ExportError.writeFailed(errno) }
    var closed = false
    do {
      try data.withUnsafeBytes { rawBuffer in
        guard let base = rawBuffer.baseAddress else { return }
        var remaining = rawBuffer.count
        var offset = 0
        while remaining > 0 {
          let written = write(fd, base.advanced(by: offset), remaining)
          if written < 0 {
            if errno == EINTR { continue }
            throw ExportError.writeFailed(errno)
          }
          offset += written
          remaining -= written
        }
      }
      if fchmod(fd, permissions) != 0 { throw ExportError.writeFailed(errno) }
      // close() releases the descriptor even when it reports an error: never close it twice.
      closed = true
      if close(fd) != 0 { throw ExportError.writeFailed(errno) }
    } catch {
      if !closed { _ = close(fd) }
      _ = unlink(url.path)
      throw error
    }
  }
}
