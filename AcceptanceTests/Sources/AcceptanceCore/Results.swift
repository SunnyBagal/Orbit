import Foundation

public enum Status: String, Codable, Sendable {
  case pass, fail, skipped
}

/// A measured value. Results hold shape only (counts, timings, booleans), so a measure
/// cannot carry text: clipboard or app content has no way into a result file.
public enum Measure: Codable, Sendable, Equatable {
  case int(Int)
  case number(Double)
  case flag(Bool)

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .int(let value): try container.encode(value)
    case .number(let value): try container.encode((value * 1000).rounded() / 1000)
    case .flag(let value): try container.encode(value)
    }
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let value = try? container.decode(Bool.self) { self = .flag(value) }
    else if let value = try? container.decode(Int.self) { self = .int(value) }
    else { self = .number(try container.decode(Double.self)) }
  }
}

/// One acceptance ID's outcome. `reason` is always text written by the driver itself
/// (a fixed phrase plus numbers), never anything read from the pasteboard or another app.
public struct CheckResult: Codable, Sendable, Equatable {
  public let id: String
  public let status: Status
  public let reason: String
  public let details: [String: Measure]
  public let durationMs: Int

  public init(id: String, status: Status, reason: String, details: [String: Measure] = [:], durationMs: Int = 0) {
    self.id = id
    self.status = status
    self.reason = reason
    self.details = details
    self.durationMs = durationMs
  }

  public static func skipped(_ id: String, _ reason: String) -> CheckResult {
    CheckResult(id: id, status: .skipped, reason: reason)
  }
}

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
