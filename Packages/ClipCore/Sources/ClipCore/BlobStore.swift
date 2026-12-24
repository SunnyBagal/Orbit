import CryptoKit
import Darwin
import Foundation

/// Private, content-addressed representations and their derived previews.
struct BlobStore: Sendable {
  static let inlineLimit = 4_096

  struct Staged: Sendable {
    let hash: String
    let temporary: URL?
  }

  /// The files' total size, kept as Orbit adds and removes them, so that only the first request
  /// lists the folders. Anything that can't be followed exactly forgets it.
  private final class Total: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int?
    private var changes = 0

    /// `scan` runs unlocked; its answer is kept only if no file came or went meanwhile.
    func value(scan: () -> Int) -> Int {
      let (known, seen) = lock.withLock { (bytes, changes) }
      if let known { return known }
      let total = scan()
      lock.withLock { if changes == seen { bytes = total } }
      return total
    }

    func add(_ size: Int) { lock.withLock { changes += 1; bytes? += size } }
    func forget() { lock.withLock { changes += 1; bytes = nil } }
  }

  private let payloads: URL
  private let thumbnails: URL
  private let total = Total()

  init(directory: URL) throws {
    payloads = directory.appendingPathComponent("blobs", isDirectory: true)
    thumbnails = directory.appendingPathComponent("thumbnails", isDirectory: true)
    for folder in [payloads, thumbnails] {
      try FileManager.default.createDirectory(
        at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
      )
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    }
  }

  static func isHash(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  func payloadURL(_ hash: String) -> URL { payloads.appendingPathComponent(hash) }
  func thumbnailURL(_ hash: String) -> URL { thumbnails.appendingPathComponent(hash) }

  func stage(_ data: Data) throws -> Staged {
    let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    let temporary = exists(payloadURL(hash)) ? nil : try writeTemporary(data, in: payloads)
    return Staged(hash: hash, temporary: temporary)
  }

  /// Publish under SQLite's writer lock, before committing any database references.
  func publish(_ staged: Staged, data: Data) throws {
    let url = payloadURL(staged.hash)
    guard !exists(url) else { return }
    // The last reference may have been deleted between staging and acquiring the writer lock.
    let temporary = try staged.temporary ?? writeTemporary(data, in: payloads)
    defer { try? FileManager.default.removeItem(at: temporary) }
    try renameFile(temporary, to: url)
    total.add(data.count)
  }

  func discard(_ staged: Staged) {
    if let temporary = staged.temporary { try? FileManager.default.removeItem(at: temporary) }
  }

  func read(_ hash: String) throws -> Data {
    guard Self.isHash(hash) else { throw CocoaError(.fileReadCorruptFile) }
    return try Data(contentsOf: payloadURL(hash), options: .mappedIfSafe)
  }

  func storeThumbnail(_ data: Data, for hash: String) throws {
    let url = thumbnailURL(hash)
    guard !exists(url) else { return }
    let temporary = try writeTemporary(data, in: thumbnails)
    defer { try? FileManager.default.removeItem(at: temporary) }
    try renameFile(temporary, to: url)
    total.add(data.count)
  }

  func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

  func remove(_ hash: String) throws {
    guard Self.isHash(hash) else { return }
    for url in [payloadURL(hash), thumbnailURL(hash)] {
      var file = stat()
      guard lstat(url.path, &file) == 0 else { continue }
      do { try FileManager.default.removeItem(at: url) } catch { total.forget(); throw error }
      total.add(-Int(file.st_size))
    }
  }

  /// Counts on-disk payloads and thumbnail bytes, holding at most one batch of names.
  /// Meant to run outside the database queue: `areReferenced` gets payload hashes in
  /// batches and returns one flag per hash. A file removed during the scan is skipped.
  func usage(
    batchSize: Int = 256, areReferenced: ([String]) throws -> [Bool]
  ) throws -> (bytes: Int, count: Int, orphans: Int) {
    var bytes = 0
    var count = 0
    var orphans = 0
    var batch: [String] = []
    func checkBatch() throws {
      guard !batch.isEmpty else { return }
      orphans += try areReferenced(batch).lazy.filter { !$0 }.count
      batch.removeAll(keepingCapacity: true)
    }
    try forEachPublishedFile(skippingRemoved: true) { file, isPayload, size in
      bytes += size
      guard isPayload else { return }
      count += 1
      batch.append(file.lastPathComponent)
      if batch.count >= batchSize { try checkBatch() }
    }
    try checkBatch()
    return (bytes, count, orphans)
  }

  /// Fast POSIX total byte count of published payload and thumbnail files without allocating
  /// Foundation `URL` or attribute dictionaries per file. Matches `usage(...).bytes`.
  func totalBytes() -> Int { total.value(scan: scanTotalBytes) }
  /// Makes the next `totalBytes` list the folders again.
  func forgetTotalBytes() { total.forget() }

  private func scanTotalBytes() -> Int {
    var total = 0
    for folder in [payloads, thumbnails] {
      guard let dir = opendir(folder.path) else { continue }
      defer { closedir(dir) }
      let fd = dirfd(dir)
      while let entry = readdir(dir) {
        let nameLen = Int(entry.pointee.d_namlen)
        guard nameLen == 64 else { continue }
        let isHex = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
          ptr.withMemoryRebound(to: UInt8.self, capacity: 64) { bytes in
            for i in 0..<64 {
              let b = bytes[i]
              if !((b >= 48 && b <= 57) || (b >= 97 && b <= 102)) { return false }
            }
            return true
          }
        }
        guard isHex else { continue }
        var st = stat()
        let ok = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
          ptr.withMemoryRebound(to: CChar.self, capacity: 65) { cstr in
            fstatat(fd, cstr, &st, AT_SYMLINK_NOFOLLOW) == 0
          }
        }
        guard ok, (st.st_mode & S_IFMT) == S_IFREG else { continue }
        total += Int(st.st_size)
      }
    }
    return total
  }

  /// Remove published payloads and previews whose hash has no database reference.
  /// Pending files are staged outside the writer lock and belong to their ingest.
  func sweepOrphans(isReferenced: (String) throws -> Bool) throws -> Int {
    var removed = 0
    defer { if removed > 0 { total.forget() } }
    try forEachPublishedFile { file, _, _ in
      guard try !isReferenced(file.lastPathComponent) else { return }
      try FileManager.default.removeItem(at: file)
      removed += 1
    }
    return removed
  }

  /// `skippingRemoved`: for scans outside the writer lock, where a concurrent delete can
  /// unlink a listed file before its attributes are read.
  private func forEachPublishedFile(skippingRemoved: Bool = false, _ visit: (URL, Bool, Int) throws -> Void) throws {
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
    for directory in [payloads, thumbnails] {
      guard let entries = FileManager.default.enumerator(
        at: directory, includingPropertiesForKeys: Array(keys),
        options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
      ) else { continue }
      for case let file as URL in entries where Self.isHash(file.lastPathComponent) {
        let values: URLResourceValues
        do {
          values = try file.resourceValues(forKeys: keys)
        } catch where skippingRemoved && !exists(file) {
          continue
        }
        guard values.isRegularFile == true else { continue }
        try visit(file, directory == payloads, values.fileSize ?? 0)
      }
    }
  }

  /// mkstemp opens the destination with mode 0600 before the first byte is written.
  private func writeTemporary(_ data: Data, in directory: URL) throws -> URL {
    var template = Array(directory.appendingPathComponent(".pending-XXXXXX").path.utf8CString)
    let descriptor = mkstemp(&template)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let temporary = template.withUnsafeBufferPointer {
      URL(fileURLWithFileSystemRepresentation: $0.baseAddress!, isDirectory: false, relativeTo: nil)
    }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    do {
      try file.write(contentsOf: data)
      try file.synchronize()
      try file.close()
      return temporary
    } catch {
      try? file.close()
      try? FileManager.default.removeItem(at: temporary)
      throw error
    }
  }

  private func renameFile(_ temporary: URL, to final: URL) throws {
    guard rename(temporary.path, final.path) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
  }
}
