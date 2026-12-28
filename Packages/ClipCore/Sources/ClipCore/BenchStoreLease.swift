import Darwin
import Foundation

/// Exclusive ownership of a disposable bench store, shared by the seeder and bench-only app.
public final class BenchStoreLease {
  public enum Failure: String, Error {
    case protectedStore
    case unownedDirectory
    case notReady
    case inUse
    case cannotLock
    case invalidPath
  }

  private struct Seal: Codable {
    var version = 1
    var itemCount: Int?
  }

  private static let lockName = ".orbit-bench.lock"
  private static let sealName = ".orbit-bench.json"
  private static let storeEntries: Set<String> = [
    "orbit.sqlite", "orbit.sqlite-wal", "orbit.sqlite-shm", "orbit.sqlite-journal",
    "blobs", "thumbnails", ".metadata_never_index", SteadyClock.fileName, SteadyClock.aheadFileName, DiskReserve.fileName,
  ]
  private static let allEntries = storeEntries.union([lockName, sealName])
  private static func isStoreEntry(_ name: String) -> Bool {
    storeEntries.contains(name) || name.hasPrefix(ClipStore.removalNote)
  }
  private static func isKnown(_ name: String) -> Bool { allEntries.contains(name) || isStoreEntry(name) }

  public static var ordinaryStore: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Orbit", isDirectory: true)
  }

  public let directory: URL
  public private(set) var seededItemCount = 0
  private let fd: Int32
  private let writable: Bool

  public static func forApp(benchHooks: Bool, directoryOverride: String?) throws -> BenchStoreLease? {
    guard benchHooks else { return nil }
    if let directoryOverride {
      guard !directoryOverride.isEmpty else { throw Failure.invalidPath }
      return try open(at: URL(fileURLWithPath: directoryOverride, isDirectory: true))
    }

    // Shell launches have no override. Renew one isolated store instead of leaving a directory per launch.
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-shell-bench")
    let lease = try seed(at: scratch)
    try lease.markReady(itemCount: 0)
    return lease
  }

  /// Start a new seed or replace the known contents of a store previously made by this helper.
  public static func seed(at url: URL, protecting protectedStore: URL = ordinaryStore) throws -> BenchStoreLease {
    let directory = try isolatedURL(url, protecting: protectedStore)
    let files = FileManager.default
    try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let existing = try files.contentsOfDirectory(atPath: directory.path)
    guard existing.isEmpty || existing.contains(sealName) else { throw Failure.unownedDirectory }

    let lease = try BenchStoreLease(directory: directory, writable: true)
    let entries = try files.contentsOfDirectory(atPath: directory.path)
    if entries.contains(sealName) {
      guard lease.readSeal() != nil, entries.allSatisfy(isKnown) else {
        throw Failure.unownedDirectory
      }
    } else {
      guard entries == [lockName] else { throw Failure.unownedDirectory }
    }

    // A process interrupted during seeding leaves an owned store that can be retried,
    // but the app can only open a store after the ready marker has been published.
    try lease.writeSeal(Seal(itemCount: nil))
    for entry in entries where isStoreEntry(entry) {
      try files.removeItem(at: directory.appendingPathComponent(entry))
    }
    return lease
  }

  public static func open(at url: URL, protecting protectedStore: URL = ordinaryStore) throws -> BenchStoreLease {
    let directory = try isolatedURL(url, protecting: protectedStore)
    let lease = try BenchStoreLease(directory: directory, writable: false)
    guard let count = lease.readSeal()?.itemCount, (0...100_000).contains(count) else { throw Failure.notReady }
    let files = FileManager.default
    let entries = try files.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey]
    )
    for entry in entries {
      guard isKnown(entry.lastPathComponent),
            try entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
        throw Failure.unownedDirectory
      }
    }
    lease.seededItemCount = count
    return lease
  }

  public func markReady(itemCount: Int) throws {
    guard writable, (0...100_000).contains(itemCount) else { throw Failure.notReady }
    try writeSeal(Seal(itemCount: itemCount))
    seededItemCount = itemCount
  }

  private init(directory: URL, writable: Bool) throws {
    self.directory = directory
    self.writable = writable
    let lock = directory.appendingPathComponent(Self.lockName)
    let access = O_RDWR | O_CLOEXEC | O_NOFOLLOW
    let fd = Darwin.open(lock.path, writable ? access | O_CREAT : access, 0o600)
    guard fd >= 0 else { throw writable ? Failure.cannotLock : Failure.notReady }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      let failure: Failure = errno == EWOULDBLOCK ? .inUse : .cannotLock
      Darwin.close(fd)
      throw failure
    }
    self.fd = fd
  }

  deinit {
    // Explicit unlock releases the open-file-description flock immediately even if a sibling
    // thread is mid-posix_spawn and briefly holds an O_CLOEXEC copy of fd before exec.
    _ = flock(fd, LOCK_UN)
    Darwin.close(fd)
  }

  private func readSeal() -> Seal? {
    let url = directory.appendingPathComponent(Self.sealName)
    guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
          values.isRegularFile == true, values.isSymbolicLink != true,
          let size = values.fileSize, (1...1_024).contains(size),
          let seal = try? JSONDecoder().decode(Seal.self, from: Data(contentsOf: url)),
          seal.version == 1 else { return nil }
    return seal
  }

  private func writeSeal(_ seal: Seal) throws {
    try JSONEncoder().encode(seal).write(to: directory.appendingPathComponent(Self.sealName), options: .atomic)
  }

  private static func isolatedURL(_ candidate: URL, protecting protectedStore: URL) throws -> URL {
    let directory = try canonicalURL(candidate)
    let protected = try canonicalURL(protectedStore)
    let left = directory.pathComponents.map { $0.precomposedStringWithCanonicalMapping.lowercased() }
    let right = protected.pathComponents.map { $0.precomposedStringWithCanonicalMapping.lowercased() }
    guard !left.starts(with: right), !right.starts(with: left) else { throw Failure.protectedStore }
    return directory
  }

  /// Resolve existing parents before appending an as-yet nonexistent destination.
  private static func canonicalURL(_ url: URL) throws -> URL {
    var candidate = url.standardizedFileURL
    var suffix: [String] = []
    while true {
      if let resolved = realpath(candidate.path, nil) {
        defer { free(resolved) }
        return suffix.reversed().reduce(URL(fileURLWithPath: String(cString: resolved), isDirectory: true)) {
          $0.appendingPathComponent($1, isDirectory: true)
        }
      }
      guard errno == ENOENT, candidate.path != "/" else { throw Failure.invalidPath }
      suffix.append(candidate.lastPathComponent)
      candidate.deleteLastPathComponent()
    }
  }
}
