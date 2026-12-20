import AcceptanceChecks
import Foundation

/// Facts about the run itself, written next to the per-ID results.
public struct RunInfo: Codable, Sendable, Equatable {
  public var driverRevision: String
  public var orbitVersion: String
  public var startedAt: String
  public var screens: Int
  public var hasNotchScreen: Bool
  public var trialsPerApp: Int
  public var clickTrials: Int

  public init(driverRevision: String, orbitVersion: String, startedAt: String, screens: Int,
              hasNotchScreen: Bool, trialsPerApp: Int, clickTrials: Int) {
    self.driverRevision = driverRevision
    self.orbitVersion = orbitVersion
    self.startedAt = startedAt
    self.screens = screens
    self.hasNotchScreen = hasNotchScreen
    self.trialsPerApp = trialsPerApp
    self.clickTrials = clickTrials
  }
}

/// Keep collecting results after a write error, but never report an incomplete run as passing.
public struct ResultDelivery {
  private var ran = false
  private var failed = false

  public init() {}

  public mutating func record(_ result: CheckResult, write: (CheckResult) throws -> Void) throws {
    if result.status != .skipped { ran = true }
    if result.status == .fail { failed = true }
    do { try write(result) }
    catch { failed = true; throw error }
  }

  public var passed: Bool { ran && !failed }
}

public enum ResultWriter {
  static func encoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return encoder
  }

  public static func encode(_ result: CheckResult) throws -> Data {
    try encoder().encode(result) + Data("\n".utf8)
  }

  /// Writes `<id>.json` into `directory` (created 0700 if missing), owner-only (0600).
  public static func write(_ result: CheckResult, to directory: URL) throws {
    try ensure(directory)
    let url = directory.appendingPathComponent("\(result.id).json")
    try encode(result).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  public static func write(_ info: RunInfo, to directory: URL) throws {
    try ensure(directory)
    let url = directory.appendingPathComponent("run.json")
    try (encoder().encode(info) + Data("\n".utf8)).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  private static func ensure(_ directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
  }

  /// One line per ID for the terminal: `A004  pass  <reason>`.
  public static func summaryLine(_ result: CheckResult) -> String {
    let status = result.status.rawValue.padding(toLength: 7, withPad: " ", startingAt: 0)
    return "\(result.id)  \(status) \(result.reason)"
  }
}
