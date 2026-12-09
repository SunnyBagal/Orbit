import Darwin
import Foundation

/// Exports saved clipboard items to disk:
/// - Text items go to `0600` owner-only `.txt` files inside a `0700`, Spotlight-excluded,
///   Time-Machine-excluded folder (or any path explicitly picked by the user).
/// - Image items go to original-format files in the user's chosen directory (defaulting to
///   macOS's `com.apple.screencapture` location or `~/Desktop`).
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
  public static func prepareSecureTextDirectory(_ directory: URL) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

    let neverIndex = directory.appendingPathComponent(".metadata_never_index")
    if !fm.fileExists(atPath: neverIndex.path) {
      fm.createFile(atPath: neverIndex.path, contents: Data(), attributes: [.posixPermissions: 0o600])
    } else {
      try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: neverIndex.path)
    }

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
    prefix: String = "Orbit-Clip"
  ) throws -> URL {
    let secureDir = ownedSecureDirectory(for: directory)
    try prepareSecureTextDirectory(secureDir)
    let stem = "\(sanitizePrefix(prefix))-\(filenameTimestamp(for: itemDate))"
    let destination = uniqueFileURL(in: secureDir, stem: stem, extension: "txt")
    return try exportSecureText(text, to: destination)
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
    let stem = "Orbit-\(sanitizePrefix(label))-\(filenameTimestamp(for: now))"
    let destination = uniqueFileURL(in: secureDir, stem: stem, extension: "txt")
    return try exportSecureText(body, to: destination)
  }

  /// Writes an exported image atomically to `destinationURL`.
  @discardableResult
  public static func exportImage(_ image: ExportableImage, to destinationURL: URL) throws -> URL {
    try writeAtomically(image.data, to: destinationURL, permissions: 0o644)
    return destinationURL
  }

  /// Writes an exported image into `directory` with a collision-free timestamped filename.
  @discardableResult
  public static func exportImage(
    _ image: ExportableImage,
    into directory: URL,
    itemDate: Date = Date()
  ) throws -> URL {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let stem = "Orbit Image \(filenameTimestamp(for: itemDate))"
    let destination = uniqueFileURL(in: directory, stem: stem, extension: image.fileExtension)
    return try exportImage(image, to: destination)
  }

  /// Generates a non-colliding file URL (`<stem>.<ext>`, `<stem>-2.<ext>`, ...).
  static func uniqueFileURL(in directory: URL, stem: String, extension ext: String) -> URL {
    let fm = FileManager.default
    var candidate = directory.appendingPathComponent("\(stem).\(ext)")
    var suffix = 2
    while fm.fileExists(atPath: candidate.path) {
      candidate = directory.appendingPathComponent("\(stem)-\(suffix).\(ext)")
      suffix += 1
    }
    return candidate
  }

  private static func filenameTimestamp(for date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd-HHmmss"
    return formatter.string(from: date)
  }

  private static func sanitizePrefix(_ raw: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
    let mapped = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
    let collapsed = String(mapped)
      .split(separator: "-", omittingEmptySubsequences: true)
      .joined(separator: "-")
    return collapsed.isEmpty ? "Orbit" : String(collapsed.prefix(40))
  }

  private static func writeAtomically(_ data: Data, to destinationURL: URL, permissions: mode_t) throws {
    let parent = destinationURL.deletingLastPathComponent()
    guard !parent.path.isEmpty else { throw ExportError.invalidDestination }
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

    let tempURL = parent.appendingPathComponent(".orbit-export-\(UUID().uuidString).tmp")
    let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, permissions)
    guard fd >= 0 else { throw ExportError.writeFailed(errno) }

    var committed = false
    defer {
      if !committed {
        _ = unlink(tempURL.path)
      }
    }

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
      if fchmod(fd, permissions) != 0 {
        throw ExportError.writeFailed(errno)
      }
      if close(fd) != 0 {
        throw ExportError.writeFailed(errno)
      }
    } catch {
      _ = close(fd)
      throw error
    }

    if rename(tempURL.path, destinationURL.path) != 0 {
      throw ExportError.writeFailed(errno)
    }
    committed = true
  }
}
