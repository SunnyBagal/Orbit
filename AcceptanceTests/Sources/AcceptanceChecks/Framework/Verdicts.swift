/// Orbit's write paths (SPEC: Pasteboard writes).
public enum WritePath: String, Sendable, CaseIterable, Codable {
  case normal, plainText, quickSlot, copyOnly

  /// Whether this path posts ⌘V into the frontmost app.
  public var pastes: Bool { self != .copyOnly }
}

public enum PasteboardShape {
  public static let marker = "com.sunnybagal.orbit.item-id"
  static let plainTypes: Set<String> = ["public.utf8-plain-text", "NSStringPboardType"]
  static let richTypes: Set<String> = ["public.rtf", "public.html", "NeXT Rich Text Format v1.0 pasteboard type",
                                       "Apple HTML pasteboard type"]
  static let imageTypes: Set<String> = ["public.png", "public.tiff", "NeXT TIFF v4.0 pasteboard type"]

  public enum Expected: Sendable, Equatable { case rich, plain, image }

  /// The union of type names on the pasteboard after Orbit's write matches what the path
  /// should write: the marker always; rich text kept, or plain text only, or an image.
  public static func matches(_ types: [String], _ expected: Expected) -> Bool {
    let available = Set(types)
    guard available.contains(marker) else { return false }
    switch expected {
    case .rich: return !available.isDisjoint(with: plainTypes) && available.contains("public.rtf")
    case .plain: return !available.isDisjoint(with: plainTypes) && available.isDisjoint(with: richTypes)
    case .image: return !available.isDisjoint(with: imageTypes)
    }
  }

  /// What a write path should leave for a rich-text fixture, given Orbit's "plain text by
  /// default" setting (⇧ reverses the default; ⌘ copies the stored representations).
  public static func expected(for path: WritePath, plainTextDefault: Bool, image: Bool) -> Expected {
    if image { return .image }
    switch path {
    case .copyOnly: return .rich
    case .plainText: return plainTextDefault ? .rich : .plain
    case .normal, .quickSlot: return plainTextDefault ? .plain : .rich
    }
  }
}

/// Everything the driver observed for one paste or copy, as shape only.
public struct PasteObservation: Sendable, Equatable {
  public var path: WritePath
  /// Characters the target should gain if Orbit pastes (token length, or 1 for an image).
  public var expectedDelta: Int
  /// Characters the target actually gained, or nil if it couldn't be measured.
  public var actualDelta: Int?
  /// ⌘V key-downs Orbit posted while the trial was armed.
  public var orbitPasteKeyDowns: Int
  /// The event guard blocked a ⌘V (wrong target, focus moved, clipboard changed).
  public var vetoed: Bool
  /// The marker is on the pasteboard and names the item the driver expected.
  public var markerMatches: Bool
  /// Pasteboard items that carry the marker (Orbit writes it on the first item only).
  public var markedItems: Int
  public var typesMatch: Bool
  public var targetStayedFrontmost: Bool
  /// An app activation happened during the trial (Orbit, or anything else).
  public var activationsDuringTrial: Int
  public var panelsClosed: Bool
  /// Orbit recognised its own write: the item's lastCopiedAt moved, nothing new was stored.
  public var ownWriteTouched: Bool
  public var itemCountUnchanged: Bool
  public var copiesUnchanged: Bool

  public init(path: WritePath, expectedDelta: Int, actualDelta: Int?, orbitPasteKeyDowns: Int, vetoed: Bool,
              markerMatches: Bool, markedItems: Int, typesMatch: Bool, targetStayedFrontmost: Bool,
              activationsDuringTrial: Int, panelsClosed: Bool, ownWriteTouched: Bool,
              itemCountUnchanged: Bool, copiesUnchanged: Bool) {
    self.path = path
    self.expectedDelta = expectedDelta
    self.actualDelta = actualDelta
    self.orbitPasteKeyDowns = orbitPasteKeyDowns
    self.vetoed = vetoed
    self.markerMatches = markerMatches
    self.markedItems = markedItems
    self.typesMatch = typesMatch
    self.targetStayedFrontmost = targetStayedFrontmost
    self.activationsDuringTrial = activationsDuringTrial
    self.panelsClosed = panelsClosed
    self.ownWriteTouched = ownWriteTouched
    self.itemCountUnchanged = itemCountUnchanged
    self.copiesUnchanged = copiesUnchanged
  }

  /// Fixed phrases for each expectation that failed; empty means the trial passed.
  public var failures: [String] {
    var out: [String] = []
    let pastes = path.pastes
    if vetoed { out.append("event guard blocked a paste") }
    if orbitPasteKeyDowns != (pastes ? 1 : 0) {
      out.append("Orbit posted \(orbitPasteKeyDowns) ⌘V, expected \(pastes ? 1 : 0)")
    }
    let wanted = pastes ? expectedDelta : 0
    if let actualDelta {
      if actualDelta != wanted { out.append("target gained \(actualDelta) characters, expected \(wanted)") }
    } else {
      out.append("target input size unavailable")
    }
    if !markerMatches { out.append("item-id marker missing or names another item") }
    if markedItems != 1 { out.append("\(markedItems) pasteboard items carry the marker, expected 1") }
    if !typesMatch { out.append("pasteboard types do not match the write path") }
    if !targetStayedFrontmost { out.append("target app lost frontmost") }
    if activationsDuringTrial != 0 { out.append("\(activationsDuringTrial) app activations during the trial") }
    if !panelsClosed { out.append("panels still open after the write") }
    if !ownWriteTouched { out.append("own write not recognised (item not touched)") }
    if !itemCountUnchanged { out.append("item count changed (duplicate stored)") }
    if !copiesUnchanged { out.append("copy count changed") }
    return out
  }

  public var passed: Bool { failures.isEmpty }
}

/// Counts trials for one acceptance ID and turns them into a result.
public struct Tally: Sendable {
  public private(set) var attempted = 0
  public private(set) var passed = 0
  /// The first few distinct failure phrases, in order seen.
  public private(set) var firstFailures: [String] = []

  public init() {}

  public mutating func record(_ failures: [String]) {
    attempted += 1
    if failures.isEmpty { passed += 1; return }
    for failure in failures where !firstFailures.contains(failure) && firstFailures.count < 4 {
      firstFailures.append(failure)
    }
  }

  public mutating func record(_ observation: PasteObservation) { record(observation.failures) }

  /// Adds another tally's trials (per-app or per-path tallies into the ID's total).
  public mutating func merge(_ other: Tally) {
    attempted += other.attempted
    passed += other.passed
    for failure in other.firstFailures where !firstFailures.contains(failure) && firstFailures.count < 4 {
      firstFailures.append(failure)
    }
  }

  /// `pass` only when every planned trial ran and passed, and the plan met the required
  /// count. A shortened run (fewer trials than required) is `skipped`, never `pass`.
  public func result(id: String, planned: Int, required: Int, label: String,
                     details: [String: Measure] = [:], durationMs: Int = 0) -> CheckResult {
    var details = details
    details["attempted"] = .int(attempted)
    details["passed"] = .int(passed)
    details["planned"] = .int(planned)
    let score = "\(passed)/\(planned) \(label)"
    if attempted < planned || passed < attempted {
      let why = firstFailures.isEmpty ? "run stopped early" : firstFailures.joined(separator: "; ")
      return CheckResult(id: id, status: .fail, reason: "\(score): \(why)", details: details, durationMs: durationMs)
    }
    if planned < required {
      return CheckResult(id: id, status: .skipped,
                         reason: "\(score), but \(required) are required: shortened run", details: details,
                         durationMs: durationMs)
    }
    return CheckResult(id: id, status: .pass, reason: score, details: details, durationMs: durationMs)
  }
}

public enum Latency {
  /// Nearest-rank percentile of `samples` (milliseconds). Nil when empty.
  public static func percentile(_ samples: [Double], _ p: Double) -> Double? {
    guard !samples.isEmpty, (0...100).contains(p) else { return nil }
    let sorted = samples.sorted()
    let rank = max(1, Int((p / 100 * Double(sorted.count)).rounded(.up)))
    return sorted[min(rank, sorted.count) - 1]
  }

  /// A001/B9: every copy must be visible within `limitMs`. A copy never seen counts as a miss.
  public static func result(id: String, samples: [Double], misses: Int, planned: Int, limitMs: Double,
                            durationMs: Int = 0, extra: [String: Measure] = [:]) -> CheckResult {
    var details = extra
    details["planned"] = .int(planned)
    details["seen"] = .int(samples.count)
    details["missed"] = .int(misses)
    details["limitMs"] = .number(limitMs)
    if let p50 = percentile(samples, 50) { details["p50Ms"] = .number(p50) }
    if let p95 = percentile(samples, 95) { details["p95Ms"] = .number(p95) }
    if let worst = samples.max() { details["maxMs"] = .number(worst) }
    let late = samples.filter { $0 > limitMs }.count
    if samples.count + misses < planned {
      return CheckResult(id: id, status: .fail, reason: "\(samples.count + misses)/\(planned) copies ran: run stopped early",
                         details: details, durationMs: durationMs)
    }
    if misses > 0 || late > 0 {
      return CheckResult(id: id, status: .fail,
                         reason: "\(late + misses)/\(planned) copies not visible within \(Int(limitMs)) ms",
                         details: details, durationMs: durationMs)
    }
    let worst = Int((samples.max() ?? 0).rounded())
    return CheckResult(id: id, status: .pass, reason: "\(planned)/\(planned) copies visible within \(Int(limitMs)) ms (max \(worst) ms)",
                       details: details, durationMs: durationMs)
  }
}

/// A step the harness couldn't take. `reason` is a fixed phrase written by the driver,
/// never text read from the pasteboard or another app.
public struct HarnessError: Error, Sendable, Equatable {
  public let reason: String
  public init(_ reason: String) { self.reason = reason }

  /// The reason of any error a harness throws, or a generic phrase.
  public static func reason(_ error: any Error) -> String { (error as? HarnessError)?.reason ?? "driver error" }
}

extension Tally {
  /// Runs `trials` trials, recording each. A trial that can't run counts as failed with its
  /// reason. Stops after three such errors in a row (something is broken, not flaky), or when
  /// `stop` says the run was interrupted; the trials not run then fail the ID.
  public mutating func run(_ trials: Int, stop: () -> Bool, _ body: (Int) throws -> PasteObservation) {
    var errorsInARow = 0
    for trial in 0..<trials where !stop() && errorsInARow < 3 {
      do {
        record(try body(trial))
        errorsInARow = 0
      } catch {
        record(["trial could not run: " + HarnessError.reason(error)])
        errorsInARow += 1
      }
    }
  }
}
