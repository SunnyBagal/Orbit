import Foundation

/// The run's own folder for temporary files, new and with a random name. Only it is ever deleted.
public struct ScratchFolder: Sendable {
  public let path: String

  public init?(in parent: String = NSTemporaryDirectory()) {
    var template = Array((parent as NSString).appendingPathComponent("orbit-acceptance.XXXXXXXX").utf8CString)
    guard let made = mkdtemp(&template).map({ String(cString: $0) }), let path = ScratchFile.canonical(made) else { return nil }
    self.path = path
  }

  public func remove() { try? FileManager.default.removeItem(atPath: path) }
}

/// Tells the driver's own scratch file from any other, by its real path on disk.
public enum ScratchFile {
  /// The file behind a window's address (`file:///…`); nil for anything not on this Mac.
  public static func path(for address: String) -> String? {
    guard let url = URL(string: address), url.isFileURL else { return nil }
    let host = url.host(percentEncoded: false) ?? ""
    guard host.isEmpty || host == "localhost" else { return nil }
    return url.path(percentEncoded: false)
  }

  /// Whether `address` is the file at `path`. A file that is gone is never the same.
  public static func same(_ address: String, _ path: String) -> Bool {
    guard let shown = Self.path(for: address) else { return false }
    return samePath(shown, path)
  }

  public static func samePath(_ actual: String, _ expected: String) -> Bool {
    guard let path = canonical(actual) else { return false }
    return path == canonical(expected)
  }

  public static func canonical(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
  }
}
