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
